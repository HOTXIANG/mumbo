package api

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http/httptest"
	"path/filepath"
	"runtime"
	"sync"
	"testing"
	"time"

	lkproto "github.com/livekit/protocol/livekit"

	"github.com/mumbo-org/mumbo/server/internal/acl"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/presence"
)

type fakeReaperClock struct {
	mu     sync.Mutex
	now    time.Time
	timers []*fakeReaperTimer
}

type fakeReaperTimer struct {
	clock   *fakeReaperClock
	due     time.Time
	fn      func()
	stopped bool
	fired   bool
}

func newFakeReaperClock(start time.Time) *fakeReaperClock {
	return &fakeReaperClock{now: start}
}

func (c *fakeReaperClock) AfterFunc(d time.Duration, f func()) ReaperTimer {
	c.mu.Lock()
	defer c.mu.Unlock()
	t := &fakeReaperTimer{
		clock: c,
		due:   c.now.Add(d),
		fn:    f,
	}
	c.timers = append(c.timers, t)
	return t
}

func (t *fakeReaperTimer) Stop() bool {
	t.clock.mu.Lock()
	defer t.clock.mu.Unlock()
	if t.stopped || t.fired {
		return false
	}
	t.stopped = true
	return true
}

func (c *fakeReaperClock) Advance(d time.Duration) {
	c.mu.Lock()
	c.now = c.now.Add(d)
	target := c.now
	var ready []*fakeReaperTimer
	for _, t := range c.timers {
		if !t.stopped && !t.fired && !t.due.After(target) {
			t.fired = true
			ready = append(ready, t)
		}
	}
	c.mu.Unlock()

	for _, t := range ready {
		t.fn()
	}
}

type spyReaperRoomManager struct {
	mu          sync.Mutex
	deleted     []string
	deleteErr   error
	rooms       []livekit.RoomSnapshot
	partByRoom  map[string][]livekit.ParticipantSnapshot
	listRoomErr error
}

func (s *spyReaperRoomManager) EnsureRoom(context.Context, string, int) error { return nil }
func (s *spyReaperRoomManager) DeleteRoom(_ context.Context, roomName string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.deleted = append(s.deleted, roomName)
	return s.deleteErr
}
func (s *spyReaperRoomManager) ListRooms(context.Context) ([]livekit.RoomSnapshot, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.listRoomErr != nil {
		return nil, s.listRoomErr
	}
	out := make([]livekit.RoomSnapshot, len(s.rooms))
	copy(out, s.rooms)
	return out, nil
}
func (s *spyReaperRoomManager) ListParticipants(_ context.Context, roomName string) ([]livekit.ParticipantSnapshot, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	src := s.partByRoom[roomName]
	out := make([]livekit.ParticipantSnapshot, len(src))
	copy(out, src)
	return out, nil
}
func (s *spyReaperRoomManager) RemoveParticipant(context.Context, string, string) error { return nil }
func (s *spyReaperRoomManager) MutePublishedTrack(context.Context, string, string, string, bool) error {
	return nil
}
func (s *spyReaperRoomManager) UpdateParticipant(context.Context, livekit.UpdateParticipantRequest) (*livekit.ParticipantSnapshot, error) {
	return nil, nil
}
func (s *spyReaperRoomManager) MoveParticipant(context.Context, string, string, string) error {
	return nil
}
func (s *spyReaperRoomManager) PerformRpc(context.Context, string, string, string, string, uint32) (string, error) {
	return "", nil
}
func (s *spyReaperRoomManager) UpdateRoomMetadata(context.Context, string, string) (*livekit.RoomSnapshot, error) {
	return nil, nil
}
func (s *spyReaperRoomManager) UpdateSubscriptions(context.Context, string, string, []string, bool) error {
	return nil
}
func (s *spyReaperRoomManager) SendData(context.Context, string, []byte, lkproto.DataPacket_Kind, string, []string) error {
	return nil
}

func (s *spyReaperRoomManager) deletedRooms() []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := make([]string, len(s.deleted))
	copy(out, s.deleted)
	return out
}

func TestTempChannelReaperCreateJoinLeaveCancelRejoinAndFinalReap(t *testing.T) {
	dataPath := filepath.Join(t.TempDir(), "channels.json")
	pers, err := channel.NewJSONFilePersistence(dataPath)
	if err != nil {
		t.Fatalf("NewJSONFilePersistence: %v", err)
	}
	store, err := channel.NewPersistentStore(pers)
	if err != nil {
		t.Fatalf("NewPersistentStore: %v", err)
	}
	tracker := presence.NewTracker()
	rooms := &spyReaperRoomManager{deleteErr: errors.New("livekit best-effort failure")}
	aclStore := acl.NewMemoryStore()
	eventLog := events.NewLog(64)
	clock := newFakeReaperClock(time.Date(2026, 12, 24, 22, 0, 0, 0, time.UTC))

	reaper := NewTempChannelReaper(TempChannelReaperOptions{
		Channels:    store,
		Presence:    tracker,
		Rooms:       rooms,
		ACL:         aclStore,
		EventLog:    eventLog,
		GracePeriod: 30 * time.Second,
		Clock:       clock,
	})
	ctx, cancel := context.WithCancel(context.Background())
	reaper.Start(ctx)
	defer func() {
		cancel()
		reaper.Stop()
	}()

	resolve := func(roomName string) string {
		if ch, ok := store.GetByRoomName(roomName); ok {
			return ch.ID
		}
		return ""
	}

	// Create temporary channel -> armed immediately.
	tempCh, err := store.Create(channel.CreateRequest{Name: "Temp Squad", Temporary: true})
	if err != nil {
		t.Fatalf("create temp channel: %v", err)
	}
	if _, err := aclStore.Put(ctx, acl.PutInput{ChannelID: tempCh.ID, InheritParentACL: true}); err != nil {
		t.Fatalf("put acl: %v", err)
	}
	if reaper.PendingCount() != 1 {
		t.Fatalf("expected 1 pending timer after create, got %d", reaper.PendingCount())
	}

	// Participant joins before expiry -> timer canceled.
	clock.Advance(15 * time.Second)
	tracker.HandleWebhookEvent(presence.WebhookEvent{
		Event:       "participant_joined",
		Room:        presence.WebhookRoom{Name: tempCh.RoomName()},
		Participant: presence.WebhookParticipant{Identity: "alice", Name: "Alice"},
	}, resolve)
	if reaper.PendingCount() != 0 {
		t.Fatalf("expected timer canceled on join, got %d", reaper.PendingCount())
	}
	clock.Advance(60 * time.Second)
	if _, err := store.Get(tempCh.ID); err != nil {
		t.Fatalf("occupied temp channel must not be reaped: %v", err)
	}

	// Participant leaves -> fresh 30s debounce timer armed.
	tracker.HandleWebhookEvent(presence.WebhookEvent{
		Event:       "participant_left",
		Room:        presence.WebhookRoom{Name: tempCh.RoomName()},
		Participant: presence.WebhookParticipant{Identity: "alice"},
	}, resolve)
	if reaper.PendingCount() != 1 {
		t.Fatalf("expected 1 pending timer after leave, got %d", reaper.PendingCount())
	}

	// Rejoin before expiry cancels timer.
	clock.Advance(20 * time.Second)
	tracker.HandleWebhookEvent(presence.WebhookEvent{
		Event:       "participant_joined",
		Room:        presence.WebhookRoom{Name: tempCh.RoomName()},
		Participant: presence.WebhookParticipant{Identity: "bob", Name: "Bob"},
	}, resolve)
	if reaper.PendingCount() != 0 {
		t.Fatalf("expected timer canceled on rejoin, got %d", reaper.PendingCount())
	}
	clock.Advance(15 * time.Second)
	if _, err := store.Get(tempCh.ID); err != nil {
		t.Fatalf("channel must survive after rejoin canceled prior timer: %v", err)
	}

	// Final leave -> wait just under grace period (must still exist) -> expire (reaped).
	tracker.HandleWebhookEvent(presence.WebhookEvent{
		Event:       "participant_left",
		Room:        presence.WebhookRoom{Name: tempCh.RoomName()},
		Participant: presence.WebhookParticipant{Identity: "bob"},
	}, resolve)
	clock.Advance(29 * time.Second)
	if _, err := store.Get(tempCh.ID); err != nil {
		t.Fatalf("temp channel reaped before grace period elapsed: %v", err)
	}

	clock.Advance(1 * time.Second)
	if _, err := store.Get(tempCh.ID); !errors.Is(err, channel.ErrNotFound) {
		t.Fatalf("expected temp channel deleted after grace period, got %v", err)
	}
	if deletedRooms := rooms.deletedRooms(); len(deletedRooms) != 1 || deletedRooms[0] != tempCh.RoomName() {
		t.Fatalf("expected DeleteRoom called for %q, got %v", tempCh.RoomName(), deletedRooms)
	}

	// Persistence updated on disk.
	reloaded, err := channel.NewPersistentStore(pers)
	if err != nil {
		t.Fatalf("reload store: %v", err)
	}
	if _, err := reloaded.Get(tempCh.ID); !errors.Is(err, channel.ErrNotFound) {
		t.Fatalf("expected reaped channel absent from disk store, got %v", err)
	}

	if _, found, err := aclStore.Get(ctx, tempCh.ID); err != nil || found {
		t.Fatalf("expected ACL entry removed for reaped channel, got found=%v err=%v", found, err)
	}

	// Diagnostic event logged.
	evs := eventLog.List("channel_deleted", 10)
	foundDeleted := false
	for _, ev := range evs {
		if ev.Type == "channel_deleted" && ev.Data["channel_id"] == tempCh.ID {
			foundDeleted = true
			if ev.Data["source"] != "reaper" {
				t.Fatalf("expected source=reaper in event log, got %+v", ev.Data)
			}
		}
	}
	if !foundDeleted {
		t.Fatalf("expected channel_deleted event recorded for %q, got %+v", tempCh.ID, evs)
	}
}

func TestTempChannelReaperProtectsRootPermanentAndParents(t *testing.T) {
	store := channel.NewStore()
	tracker := presence.NewTracker()
	rooms := &spyReaperRoomManager{}
	clock := newFakeReaperClock(time.Date(2026, 12, 24, 22, 0, 0, 0, time.UTC))

	// Pre-populate channels before reaper starts to verify startup Sweep().
	permCh, err := store.Create(channel.CreateRequest{Name: "Lobby", Temporary: false})
	if err != nil {
		t.Fatalf("create permanent: %v", err)
	}
	tempParent, err := store.Create(channel.CreateRequest{Name: "TempParent", Temporary: true})
	if err != nil {
		t.Fatalf("create tempParent: %v", err)
	}
	tempChild, err := store.Create(channel.CreateRequest{ParentID: tempParent.ID, Name: "TempChild", Temporary: true})
	if err != nil {
		t.Fatalf("create tempChild: %v", err)
	}
	tempToggle, err := store.Create(channel.CreateRequest{Name: "TempToggle", Temporary: true})
	if err != nil {
		t.Fatalf("create tempToggle: %v", err)
	}

	reaper := NewTempChannelReaper(TempChannelReaperOptions{
		Channels:    store,
		Presence:    tracker,
		Rooms:       rooms,
		GracePeriod: 10 * time.Second,
		Clock:       clock,
	})
	ctx, cancel := context.WithCancel(context.Background())
	reaper.Start(ctx)
	defer func() {
		cancel()
		reaper.Stop()
	}()

	// Only tempChild and tempToggle should be armed (not root, permCh, or tempParent).
	if reaper.PendingCount() != 2 {
		t.Fatalf("expected 2 armed temporary leaves on startup sweep, got %d", reaper.PendingCount())
	}

	// Converting tempToggle to permanent cancels its timer.
	isTemp := false
	if _, err := store.Update(tempToggle.ID, channel.UpdateRequest{Temporary: &isTemp}); err != nil {
		t.Fatalf("update tempToggle to permanent: %v", err)
	}
	if reaper.PendingCount() != 1 {
		t.Fatalf("expected 1 armed timer after making tempToggle permanent, got %d", reaper.PendingCount())
	}

	// Advance past grace period -> tempChild reaped, which arms tempParent.
	clock.Advance(10 * time.Second)
	if _, err := store.Get(tempChild.ID); !errors.Is(err, channel.ErrNotFound) {
		t.Fatalf("expected tempChild reaped, got %v", err)
	}
	if _, err := store.Get(channel.RootChannelID); err != nil {
		t.Fatalf("root channel must never be reaped: %v", err)
	}
	if _, err := store.Get(permCh.ID); err != nil {
		t.Fatalf("permanent channel must never be reaped: %v", err)
	}
	if _, err := store.Get(tempToggle.ID); err != nil {
		t.Fatalf("converted permanent channel must never be reaped: %v", err)
	}
	if _, err := store.Get(tempParent.ID); err != nil {
		t.Fatalf("tempParent must wait its own grace period after child deletion: %v", err)
	}
	if reaper.PendingCount() != 1 {
		t.Fatalf("expected tempParent armed after child reap, got %d", reaper.PendingCount())
	}

	// Advance another grace period -> now empty leaf tempParent is reaped.
	clock.Advance(10 * time.Second)
	if _, err := store.Get(tempParent.ID); !errors.Is(err, channel.ErrNotFound) {
		t.Fatalf("expected tempParent reaped after becoming empty leaf, got %v", err)
	}
}

func TestTempChannelReaperBroadcastsSingleSSEDeletedEvent(t *testing.T) {
	store := channel.NewStore()
	tracker := presence.NewTracker()
	rooms := &spyReaperRoomManager{}
	eventLog := events.NewLog(64)
	clock := newFakeReaperClock(time.Date(2026, 12, 24, 22, 0, 0, 0, time.UTC))

	minter, err := livekit.NewMinter("devkey", "secret", time.Hour)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	cfg := config.Config{
		ListenAddr:       "127.0.0.1:0",
		LiveKitURL:       "ws://127.0.0.1:7880",
		LiveKitAPIKey:    "devkey",
		LiveKitAPISecret: "secret",
		ServerName:       "Mumbo Test",
		ServerVersion:    "0.1.0",
		ProtocolVersion:  "1",
		TokenTTL:         time.Hour,
		ShutdownTimeout:  time.Second,
	}
	handler := NewHandlerWithOptions(cfg, store, minter, minter, nil,
		WithRoomManager(rooms),
		WithPresenceTracker(tracker),
		WithEventLog(eventLog),
	)
	ts := httptest.NewServer(handler)
	defer ts.Close()

	reaper := NewTempChannelReaper(TempChannelReaperOptions{
		Channels:    store,
		Presence:    tracker,
		Rooms:       rooms,
		EventLog:    eventLog,
		GracePeriod: 5 * time.Second,
		Clock:       clock,
	})
	ctx, cancel := context.WithCancel(context.Background())
	reaper.Start(ctx)
	defer func() {
		cancel()
		reaper.Stop()
	}()

	sseCtx, cancelSSE := context.WithCancel(context.Background())
	defer cancelSSE()
	frames, _, sseDone, resp := startSSEReader(sseCtx, t, ts.URL+"/api/v1/events", "")
	defer func() {
		cancelSSE()
		_ = resp.Body.Close()
		<-sseDone
	}()

	tempCh, err := store.Create(channel.CreateRequest{Name: "SSE Temp", Temporary: true})
	if err != nil {
		t.Fatalf("create temp channel: %v", err)
	}
	waitForSSEFrame(t, frames, func(f parsedSSEFrame) bool {
		return f.event == PublicEventChannelCreated
	}, "channel_created for temp channel")

	clock.Advance(5 * time.Second)
	delFrame := waitForSSEFrame(t, frames, func(f parsedSSEFrame) bool {
		return f.event == PublicEventChannelDeleted
	}, "channel_deleted from reaper")

	var ev PublicEvent
	if err := json.Unmarshal([]byte(delFrame.data), &ev); err != nil {
		t.Fatalf("unmarshal SSE payload: %v", err)
	}
	if ev.Type != PublicEventChannelDeleted || ev.ChannelID != tempCh.ID || ev.RoomName != tempCh.RoomName() {
		t.Fatalf("unexpected channel_deleted SSE payload: %+v", ev)
	}

	// Ensure no duplicate channel_deleted frame is emitted.
	select {
	case extra := <-frames:
		if extra.event == PublicEventChannelDeleted {
			t.Fatalf("unexpected duplicate channel_deleted SSE event: %+v", extra)
		}
	case <-time.After(100 * time.Millisecond):
	}
}

func TestTempChannelReaperGracefulShutdownAndConcurrency(t *testing.T) {
	store := channel.NewStore()
	tracker := presence.NewTracker()
	rooms := &spyReaperRoomManager{}
	clock := newFakeReaperClock(time.Date(2026, 12, 24, 22, 0, 0, 0, time.UTC))

	baseGoroutines := runtime.NumGoroutine()
	reaper := NewTempChannelReaper(TempChannelReaperOptions{
		Channels:    store,
		Presence:    tracker,
		Rooms:       rooms,
		GracePeriod: 30 * time.Second,
		Clock:       clock,
	})
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		defer close(done)
		reaper.Run(ctx)
	}()

	// Wait until Run registers listeners.
	for i := 0; i < 50; i++ {
		ch, err := store.Create(channel.CreateRequest{Name: fmt.Sprintf("Tmp%d", i), Temporary: true})
		if err != nil {
			t.Fatalf("create temp %d: %v", i, err)
		}
		if i == 0 {
			time.Sleep(20 * time.Millisecond)
			reaper.Sweep()
		}
		_ = ch
	}

	// Concurrent join/leave churn while timers exist.
	resolve := func(roomName string) string {
		if ch, ok := store.GetByRoomName(roomName); ok {
			return ch.ID
		}
		return ""
	}
	var wg sync.WaitGroup
	channels := store.List()
	for i := 0; i < 4; i++ {
		wg.Add(1)
		go func(worker int) {
			defer wg.Done()
			for j := 0; j < 20; j++ {
				ch := channels[(worker+j)%len(channels)]
				id := fmt.Sprintf("u-%d-%d", worker, j)
				tracker.HandleWebhookEvent(presence.WebhookEvent{
					Event:       "participant_joined",
					Room:        presence.WebhookRoom{Name: ch.RoomName()},
					Participant: presence.WebhookParticipant{Identity: id},
				}, resolve)
				tracker.HandleWebhookEvent(presence.WebhookEvent{
					Event:       "participant_left",
					Room:        presence.WebhookRoom{Name: ch.RoomName()},
					Participant: presence.WebhookParticipant{Identity: id},
				}, resolve)
			}
		}(i)
	}
	wg.Wait()

	cancel()
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("reaper.Run did not exit cleanly after context cancellation")
	}

	if reaper.PendingCount() != 0 {
		t.Fatalf("expected all pending timers canceled on shutdown, got %d", reaper.PendingCount())
	}

	// Advancing clock after shutdown must not delete any channel.
	countBefore := store.Count()
	clock.Advance(2 * time.Minute)
	if store.Count() != countBefore {
		t.Fatalf("expected no reaps after shutdown, before=%d after=%d", countBefore, store.Count())
	}

	// Ensure no leaked reaper goroutines.
	deadline := time.Now().Add(time.Second)
	for time.Now().Before(deadline) {
		if runtime.NumGoroutine() <= baseGoroutines+1 {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatalf("goroutine leak detected: base=%d current=%d", baseGoroutines, runtime.NumGoroutine())
}
