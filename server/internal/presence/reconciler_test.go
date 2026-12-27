package presence

import (
	"context"
	"errors"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	lkproto "github.com/livekit/protocol/livekit"
	"github.com/twitchtv/twirp"

	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
)

type stubRoomManager struct {
	mu           sync.Mutex
	rooms        []livekit.RoomSnapshot
	participants map[string][]livekit.ParticipantSnapshot
	listRoomsErr error
	listPartErr  map[string]error
	listRoomsFn  func(ctx context.Context) ([]livekit.RoomSnapshot, error)
	listPartHits map[string]int
}

func (s *stubRoomManager) EnsureRoom(context.Context, string, int) error { return nil }
func (s *stubRoomManager) DeleteRoom(context.Context, string) error      { return nil }
func (s *stubRoomManager) RemoveParticipant(context.Context, string, string) error {
	return nil
}
func (s *stubRoomManager) MutePublishedTrack(context.Context, string, string, string, bool) error {
	return nil
}
func (s *stubRoomManager) UpdateParticipant(context.Context, livekit.UpdateParticipantRequest) (*livekit.ParticipantSnapshot, error) {
	return nil, nil
}
func (s *stubRoomManager) MoveParticipant(context.Context, string, string, string) error { return nil }
func (s *stubRoomManager) PerformRpc(context.Context, string, string, string, string, uint32) (string, error) {
	return "", nil
}
func (s *stubRoomManager) UpdateRoomMetadata(context.Context, string, string) (*livekit.RoomSnapshot, error) {
	return nil, nil
}
func (s *stubRoomManager) UpdateSubscriptions(context.Context, string, string, []string, bool) error {
	return nil
}
func (s *stubRoomManager) SendData(context.Context, string, []byte, lkproto.DataPacket_Kind, string, []string) error {
	return nil
}

func (s *stubRoomManager) ListRooms(ctx context.Context) ([]livekit.RoomSnapshot, error) {
	if s.listRoomsFn != nil {
		return s.listRoomsFn(ctx)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.listRoomsErr != nil {
		return nil, s.listRoomsErr
	}
	out := make([]livekit.RoomSnapshot, len(s.rooms))
	copy(out, s.rooms)
	return out, nil
}

func (s *stubRoomManager) ListParticipants(_ context.Context, roomName string) ([]livekit.ParticipantSnapshot, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.listPartHits == nil {
		s.listPartHits = make(map[string]int)
	}
	s.listPartHits[roomName]++
	if err, ok := s.listPartErr[roomName]; ok {
		return nil, err
	}
	src := s.participants[roomName]
	out := make([]livekit.ParticipantSnapshot, len(src))
	copy(out, src)
	return out, nil
}

type recordingMetrics struct {
	mu            sync.Mutex
	runs          map[string]int
	ghostsRemoved int
	missingAdded  int
	durations     int
}

func newRecordingMetrics() *recordingMetrics {
	return &recordingMetrics{runs: make(map[string]int)}
}

func (m *recordingMetrics) RecordPresenceReconcile(result string, ghostsRemoved, missingAdded int, _ time.Duration) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.runs[result]++
	m.ghostsRemoved += ghostsRemoved
	m.missingAdded += missingAdded
	if result != "skipped" {
		m.durations++
	}
}

func TestReconcilerGhostSweepAndGraceWindow(t *testing.T) {
	now := time.Date(2026, 12, 24, 18, 0, 0, 0, time.UTC)
	tr := NewTracker()
	tr.SetClock(func() time.Time { return now })
	tr.SetGraceWindow(DefaultReconcileGraceWindow)

	var evs []ChangeEvent
	tr.AddChangeListener(func(ev ChangeEvent) {
		if ev.Action == "reconciled" {
			evs = append(evs, ev)
		}
	})

	// alice joins via webhook (participant_left will be lost).
	tr.HandleWebhookEvent(WebhookEvent{
		Event:       "participant_joined",
		Room:        WebhookRoom{Name: "mumbo-root"},
		Participant: WebhookParticipant{Identity: "alice", Name: "Alice", JoinedAt: now},
	}, resolveSample)

	// bob joins in mumbo-alpha (room will disappear completely from ListRooms later).
	tr.HandleWebhookEvent(WebhookEvent{
		Event:       "participant_joined",
		Room:        WebhookRoom{Name: "mumbo-alpha"},
		Participant: WebhookParticipant{Identity: "bob", Name: "Bob", JoinedAt: now},
	}, resolveSample)

	// Lagging SFU returns empty snapshots within the 5s grace window -> neither user swept.
	now = now.Add(3 * time.Second)
	mgr := &stubRoomManager{
		rooms:        []livekit.RoomSnapshot{{Name: "mumbo-root", NumParticipants: 0}},
		participants: map[string][]livekit.ParticipantSnapshot{"mumbo-root": {}},
	}
	summary := tr.ReconcileAll(context.Background(), mgr, resolveSample)
	if summary.Removed != 0 || summary.Added != 0 || summary.Updated != 0 || summary.Errors != 0 {
		t.Fatalf("expected no removals within grace window, got %+v", summary)
	}
	if tr.RoomParticipantCount("mumbo-root") != 1 || tr.RoomParticipantCount("mumbo-alpha") != 1 {
		t.Fatalf("expected both participants retained during grace window")
	}
	if len(evs) != 0 {
		t.Fatalf("expected zero reconciled events during no-diff pass, got %+v", evs)
	}

	// Advance past the 5s grace window -> both ghosts swept, freeing capacity.
	now = now.Add(3 * time.Second)
	summary = tr.ReconcileAll(context.Background(), mgr, resolveSample)
	if summary.Removed != 2 || summary.Errors != 0 {
		t.Fatalf("expected 2 ghosts removed, got %+v", summary)
	}
	if tr.RoomParticipantCount("mumbo-root") != 0 || tr.RoomParticipantCount("mumbo-alpha") != 0 {
		t.Fatalf("expected rooms empty after sweep")
	}
	if len(evs) != 2 {
		t.Fatalf("expected 2 per-room reconciled events, got %+v", evs)
	}
	if evs[0].RoomName != "mumbo-alpha" || evs[0].ChannelID != "alpha" || evs[1].RoomName != "mumbo-root" || evs[1].ChannelID != "root" {
		t.Fatalf("unexpected affected room events: %+v", evs)
	}

	// Subsequent identical pass emits zero events.
	evs = nil
	summary = tr.ReconcileAll(context.Background(), mgr, resolveSample)
	if summary.Changed() || summary.Errors != 0 {
		t.Fatalf("expected no-op pass, got %+v", summary)
	}
	if len(evs) != 0 {
		t.Fatalf("expected zero events on identical pass, got %+v", evs)
	}
}

func TestReconcilerAddsMissingAndPreservesModerationState(t *testing.T) {
	now := time.Date(2026, 12, 24, 18, 0, 0, 0, time.UTC)
	tr := NewTracker()
	tr.SetClock(func() time.Time { return now })

	// Pre-existing moderation state survives missed participant_joined webhook.
	tr.SetModerationState("mumbo-root", "carol", ModerationState{
		Muted:                true,
		Deafened:             true,
		WasMutedBeforeDeafen: true,
	})

	// Existing participant with stale display_name and mute state.
	tr.HandleWebhookEvent(WebhookEvent{
		Event:       "participant_joined",
		Room:        WebhookRoom{Name: "mumbo-root"},
		Participant: WebhookParticipant{Identity: "dave", Name: "Old Dave", JoinedAt: now},
	}, resolveSample)

	mgr := &stubRoomManager{
		rooms: []livekit.RoomSnapshot{
			{Name: "mumbo-root", NumParticipants: 2},
			{Name: "foreign-app-room", NumParticipants: 5},
		},
		participants: map[string][]livekit.ParticipantSnapshot{
			"mumbo-root": {
				{Identity: "carol", Name: "Carol", IsMuted: false, JoinedAt: now},
				{Identity: "dave", Name: "New Dave", IsMuted: true, JoinedAt: now},
			},
			"foreign-app-room": {
				{Identity: "outsider", Name: "Outsider"},
			},
		},
	}

	summary := tr.ReconcileAll(context.Background(), mgr, resolveSample)
	if summary.Added != 1 || summary.Updated != 1 || summary.Removed != 0 || summary.Errors != 0 {
		t.Fatalf("unexpected summary: %+v", summary)
	}
	if summary.RoomsChecked != 1 {
		t.Fatalf("expected 1 channel-tree room checked, got %d", summary.RoomsChecked)
	}
	if _, hitForeign := mgr.listPartHits["foreign-app-room"]; hitForeign {
		t.Fatal("expected non-channel room to be skipped")
	}

	st, ok := tr.GetModerationState("mumbo-root", "carol")
	if !ok || !st.Muted || !st.Deafened || !st.WasMutedBeforeDeafen {
		t.Fatalf("expected ModerationState preserved, got %+v (ok=%v)", st, ok)
	}

	list := tr.ListParticipants()
	if len(list) != 2 {
		t.Fatalf("expected 2 participants, got %+v", list)
	}
	// Sorted by display_name: Carol, New Dave.
	if list[0].Identity != "carol" || !list[0].IsMuted {
		t.Fatalf("expected moderated participant carol to remain IsMuted=true, got %+v", list[0])
	}
	if list[1].Identity != "dave" || list[1].DisplayName != "New Dave" || !list[1].IsMuted {
		t.Fatalf("expected dave projection updated, got %+v", list[1])
	}
}

func TestReconcilerHandlesUncreatedRoomsAndPartialErrors(t *testing.T) {
	now := time.Date(2026, 12, 24, 18, 0, 0, 0, time.UTC)
	tr := NewTracker()
	tr.SetClock(func() time.Time { return now })
	tr.SetGraceWindow(DefaultReconcileGraceWindow)

	tr.HandleWebhookEvent(WebhookEvent{
		Event:       "participant_joined",
		Room:        WebhookRoom{Name: "mumbo-root"},
		Participant: WebhookParticipant{Identity: "keep-me", Name: "Keep", JoinedAt: now},
	}, resolveSample)
	tr.HandleWebhookEvent(WebhookEvent{
		Event:       "participant_joined",
		Room:        WebhookRoom{Name: "mumbo-alpha"},
		Participant: WebhookParticipant{Identity: "ghost-in-uncreated", Name: "Ghost", JoinedAt: now},
	}, resolveSample)

	// Advance past grace window.
	now = now.Add(10 * time.Second)
	mgr := &stubRoomManager{
		rooms: []livekit.RoomSnapshot{
			{Name: "mumbo-root"},
			{Name: "mumbo-alpha"},
		},
		listPartErr: map[string]error{
			"mumbo-root":  errors.New("transient sfu failure"),
			"mumbo-alpha": twirp.NewError(twirp.Unavailable, "no response from servers"),
		},
	}

	metrics := newRecordingMetrics()
	rec := NewReconciler(ReconcilerOptions{
		Tracker:        tr,
		Rooms:          mgr,
		ResolveChannel: resolveSample,
		Metrics:        metrics,
	})
	summary, skipped := rec.RunOnce(context.Background())
	if skipped {
		t.Fatal("expected run not to be skipped")
	}
	if summary.Errors != 1 {
		t.Fatalf("expected only real error counted (uncreated room ignored), got %+v", summary)
	}
	if summary.Removed != 1 {
		t.Fatalf("expected ghost in uncreated room swept, got %+v", summary)
	}
	if !tr.HasParticipant("mumbo-root", "keep-me") {
		t.Fatal("expected participant in errored room to remain untouched")
	}
	if tr.HasParticipant("mumbo-alpha", "ghost-in-uncreated") {
		t.Fatal("expected ghost in uncreated room to be removed")
	}

	// ListRooms failure leaves state and freshness untouched.
	tr2 := NewTracker()
	tr2.SetClock(func() time.Time { return now })
	tr2.HandleWebhookEvent(WebhookEvent{
		Event:       "participant_joined",
		Room:        WebhookRoom{Name: "mumbo-root"},
		Participant: WebhookParticipant{Identity: "alive", Name: "Alive", JoinedAt: now},
	}, resolveSample)
	mgrDown := &stubRoomManager{listRoomsErr: errors.New("sfu unreachable")}
	s2 := tr2.ReconcileAll(context.Background(), mgrDown, resolveSample)
	if s2.Errors != 1 || !tr2.HasParticipant("mumbo-root", "alive") {
		t.Fatalf("expected ListRooms error to preserve state, got %+v", s2)
	}
	if tr2.Freshness().Source != events.PresenceSourceWebhook {
		t.Fatalf("expected freshness source unchanged after ListRooms failure, got %+v", tr2.Freshness())
	}

	// Uncreated room errors (ErrRoomNotFound / twirp.NotFound) produce result="ok".
	mgrNotFound := &stubRoomManager{
		rooms: []livekit.RoomSnapshot{{Name: "mumbo-alpha"}},
		listPartErr: map[string]error{
			"mumbo-alpha": livekit.ErrRoomNotFound,
		},
	}
	metrics2 := newRecordingMetrics()
	rec2 := NewReconciler(ReconcilerOptions{
		Tracker:        NewTracker(),
		Rooms:          mgrNotFound,
		ResolveChannel: resolveSample,
		Metrics:        metrics2,
	})
	s3, _ := rec2.RunOnce(context.Background())
	if s3.Errors != 0 || metrics2.runs["ok"] != 1 || metrics2.runs["error"] != 0 {
		t.Fatalf("expected ErrRoomNotFound treated as ok, got summary=%+v metrics=%+v", s3, metrics2.runs)
	}
}

func TestReconcilerSingleflightAndLifecycle(t *testing.T) {
	entered := make(chan struct{})
	release := make(chan struct{})
	var runs atomic.Int32

	mgr := &stubRoomManager{
		listRoomsFn: func(ctx context.Context) ([]livekit.RoomSnapshot, error) {
			if runs.Add(1) == 1 {
				close(entered)
				select {
				case <-release:
				case <-ctx.Done():
					return nil, ctx.Err()
				}
			}
			return nil, nil
		},
	}
	metrics := newRecordingMetrics()
	rec := NewReconciler(ReconcilerOptions{
		Tracker:        NewTracker(),
		Rooms:          mgr,
		ResolveChannel: resolveSample,
		Interval:       15 * time.Millisecond,
		Timeout:        time.Second,
		Metrics:        metrics,
	})

	firstDone := make(chan struct{})
	go func() {
		defer close(firstDone)
		rec.RunOnce(context.Background())
	}()
	<-entered

	// Concurrent RunOnce must skip immediately and increment skipped metric.
	_, skipped := rec.RunOnce(context.Background())
	if !skipped {
		t.Fatal("expected concurrent RunOnce to be skipped")
	}
	close(release)
	<-firstDone

	metrics.mu.Lock()
	if metrics.runs["skipped"] != 1 || metrics.runs["ok"] != 1 || metrics.durations != 1 {
		t.Fatalf("unexpected metrics after singleflight: runs=%+v durations=%d", metrics.runs, metrics.durations)
	}
	metrics.mu.Unlock()

	// Nil room manager is safely skipped.
	nilRec := NewReconciler(ReconcilerOptions{Tracker: NewTracker(), Rooms: nil, Interval: 10 * time.Millisecond})
	if s, sk := nilRec.RunOnce(context.Background()); sk || s.Errors != 0 {
		t.Fatalf("expected nil RoomManager RunOnce to be safe no-op, got %+v skipped=%v", s, sk)
	}
	nilRec.Run(context.Background())

	// Periodic Run exits cleanly on context cancellation.
	var ticks atomic.Int32
	tickMgr := &stubRoomManager{
		listRoomsFn: func(context.Context) ([]livekit.RoomSnapshot, error) {
			ticks.Add(1)
			return nil, nil
		},
	}
	tickRec := NewReconciler(ReconcilerOptions{
		Tracker:        NewTracker(),
		Rooms:          tickMgr,
		ResolveChannel: resolveSample,
		Interval:       10 * time.Millisecond,
		Timeout:        time.Second,
	})
	ctx, cancel := context.WithCancel(context.Background())
	loopDone := make(chan struct{})
	go func() {
		defer close(loopDone)
		tickRec.Run(ctx)
	}()
	deadline := time.After(time.Second)
	for ticks.Load() < 2 {
		select {
		case <-deadline:
			cancel()
			t.Fatalf("timed out waiting for periodic reconciler ticks (got %d)", ticks.Load())
		default:
			time.Sleep(5 * time.Millisecond)
		}
	}
	cancel()
	select {
	case <-loopDone:
	case <-time.After(time.Second):
		t.Fatal("reconciler Run did not exit cleanly after context cancellation")
	}

	// Interval == 0 runs initial pass once and exits immediately.
	var onceCount atomic.Int32
	onceRec := NewReconciler(ReconcilerOptions{
		Tracker: NewTracker(),
		Rooms: &stubRoomManager{
			listRoomsFn: func(context.Context) ([]livekit.RoomSnapshot, error) {
				onceCount.Add(1)
				return nil, nil
			},
		},
		ResolveChannel: resolveSample,
		Interval:       0,
	})
	onceRec.Run(context.Background())
	if onceCount.Load() != 1 {
		t.Fatalf("expected exactly 1 startup pass when Interval=0, got %d", onceCount.Load())
	}
}

func TestReconcilerMovePreservesGraceWindowAndRoomDiffOnly(t *testing.T) {
	now := time.Date(2026, 12, 24, 18, 0, 0, 0, time.UTC)
	tr := NewTracker()
	tr.SetClock(func() time.Time { return now })

	tr.HandleWebhookEvent(WebhookEvent{
		Event:       "participant_joined",
		Room:        WebhookRoom{Name: "mumbo-root"},
		Participant: WebhookParticipant{Identity: "alice", Name: "Alice", JoinedAt: now},
	}, resolveSample)

	// Move alice to mumbo-alpha within grace window; lagging empty snapshot must not sweep her.
	now = now.Add(time.Second)
	tr.MoveParticipant("mumbo-root", "alice", "mumbo-alpha", "alpha")
	summary := tr.ReconcileRoom("mumbo-alpha", nil, resolveSample)
	if summary.Removed != 0 || !tr.HasParticipant("mumbo-alpha", "alice") {
		t.Fatalf("expected moved participant protected by grace window, got %+v", summary)
	}

	// Past grace window, empty snapshot sweeps her.
	now = now.Add(10 * time.Second)
	summary = tr.ReconcileRoom("mumbo-alpha", nil, resolveSample)
	if summary.Removed != 1 || tr.HasParticipant("mumbo-alpha", "alice") {
		t.Fatalf("expected moved participant swept after grace window, got %+v", summary)
	}
}

func TestReconcileRoomEmptyNameFallbackAndDirectChangeEvent(t *testing.T) {
	now := time.Date(2026, 12, 24, 18, 0, 0, 0, time.UTC)
	tr := NewTracker()
	tr.SetClock(func() time.Time { return now })
	tr.SetGraceWindow(0)

	tr.HandleWebhookEvent(WebhookEvent{
		Event:       "participant_joined",
		Room:        WebhookRoom{Name: "mumbo-root"},
		Participant: WebhookParticipant{Identity: "u1", Name: "Alice", JoinedAt: now},
	}, resolveSample)

	// SFU snapshot omits Name -> preserves existing DisplayName with no spurious update event.
	var events []ChangeEvent
	tr.AddChangeListener(func(ev ChangeEvent) { events = append(events, ev) })

	summary := tr.ReconcileRoom("mumbo-root", []livekit.ParticipantSnapshot{
		{Identity: "u1", Name: "", IsMuted: false, JoinedAt: now},
	}, resolveSample)
	if summary.Changed() || len(events) != 0 {
		t.Fatalf("expected no change when SFU omits display name, got summary=%+v events=%+v", summary, events)
	}
}

func TestComputeReconcileTimeout(t *testing.T) {
	if got := ComputeReconcileTimeout(0); got != DefaultReconcileTimeout {
		t.Fatalf("interval 0: want %v, got %v", DefaultReconcileTimeout, got)
	}
	if got := ComputeReconcileTimeout(30 * time.Second); got != DefaultReconcileTimeout {
		t.Fatalf("interval 30s: want %v, got %v", DefaultReconcileTimeout, got)
	}
	if got := ComputeReconcileTimeout(3 * time.Second); got != 3*time.Second {
		t.Fatalf("interval 3s: want 3s, got %v", got)
	}
}

func TestReconcilerOnReconciledHook(t *testing.T) {
	tr := NewTracker()
	rooms := &stubRoomManager{}
	var swept atomic.Int32

	rec := NewReconciler(ReconcilerOptions{
		Tracker:        tr,
		Rooms:          rooms,
		ResolveChannel: resolveSample,
		OnReconciled: func(context.Context) {
			swept.Add(1)
		},
	})

	summary, skipped := rec.RunOnce(context.Background())
	if skipped || summary.Errors != 0 {
		t.Fatalf("expected clean pass, got summary=%+v skipped=%v", summary, skipped)
	}
	if swept.Load() != 1 {
		t.Fatalf("expected OnReconciled called once on success, got %d", swept.Load())
	}

	// Fail closed: skip OnReconciled when LiveKit reconciliation returns errors.
	rooms.mu.Lock()
	rooms.listRoomsErr = errors.New("sfu unreachable")
	rooms.mu.Unlock()
	summary, skipped = rec.RunOnce(context.Background())
	if skipped || summary.Errors == 0 {
		t.Fatalf("expected error pass, got summary=%+v skipped=%v", summary, skipped)
	}
	if swept.Load() != 1 {
		t.Fatalf("expected OnReconciled skipped on error pass, got %d", swept.Load())
	}
}
