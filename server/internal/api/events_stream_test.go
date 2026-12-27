package api

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/audit"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/message"
	"github.com/mumbo-org/mumbo/server/internal/presence"
	"github.com/mumbo-org/mumbo/server/internal/profile"
)

type parsedSSEFrame struct {
	id    string
	event string
	data  string
}

func startSSEReader(ctx context.Context, t *testing.T, url string, lastEventID string) (<-chan parsedSSEFrame, <-chan string, <-chan struct{}, *http.Response) {
	t.Helper()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		t.Fatalf("NewRequestWithContext: %v", err)
	}
	req.Header.Set("Accept", "text/event-stream")
	if lastEventID != "" {
		req.Header.Set("Last-Event-ID", lastEventID)
	}

	resp, err := (&http.Client{}).Do(req)
	if err != nil {
		t.Fatalf("SSE GET %s: %v", url, err)
	}
	if resp.StatusCode != http.StatusOK {
		body, _ := io.ReadAll(resp.Body)
		_ = resp.Body.Close()
		t.Fatalf("SSE status: want 200, got %d (%s)", resp.StatusCode, string(body))
	}
	if ct := resp.Header.Get("Content-Type"); !strings.HasPrefix(ct, "text/event-stream") {
		_ = resp.Body.Close()
		t.Fatalf("unexpected Content-Type: %q", ct)
	}

	frames := make(chan parsedSSEFrame, 128)
	comments := make(chan string, 128)
	done := make(chan struct{})

	go func() {
		defer close(done)
		scanner := bufio.NewScanner(resp.Body)
		var cur parsedSSEFrame
		var dataLines []string
		flush := func() {
			if cur.id == "" && cur.event == "" && len(dataLines) == 0 {
				return
			}
			cur.data = strings.Join(dataLines, "\n")
			select {
			case frames <- cur:
			default:
			}
			cur = parsedSSEFrame{}
			dataLines = nil
		}
		for scanner.Scan() {
			line := scanner.Text()
			if line == "" {
				flush()
				continue
			}
			if strings.HasPrefix(line, ":") {
				select {
				case comments <- line:
				default:
				}
				continue
			}
			if val, ok := strings.CutPrefix(line, "id:"); ok {
				cur.id = strings.TrimSpace(val)
			} else if val, ok := strings.CutPrefix(line, "event:"); ok {
				cur.event = strings.TrimSpace(val)
			} else if val, ok := strings.CutPrefix(line, "data:"); ok {
				dataLines = append(dataLines, strings.TrimPrefix(val, " "))
			}
		}
		flush()
	}()

	return frames, comments, done, resp
}

func waitForSSEFrame(t *testing.T, frames <-chan parsedSSEFrame, predicate func(parsedSSEFrame) bool, desc string) parsedSSEFrame {
	t.Helper()
	deadline := time.After(3 * time.Second)
	for {
		select {
		case frame := <-frames:
			if predicate(frame) {
				return frame
			}
		case <-deadline:
			t.Fatalf("timed out waiting for SSE frame: %s", desc)
		}
	}
}

func waitForSSEComment(t *testing.T, comments <-chan string, substr string) string {
	t.Helper()
	deadline := time.After(3 * time.Second)
	for {
		select {
		case c := <-comments:
			if strings.Contains(c, substr) {
				return c
			}
		case <-deadline:
			t.Fatalf("timed out waiting for SSE comment containing %q", substr)
		}
	}
}

func TestEventsSSE_MultiSubscriberChannelAndPresenceMutationsAndHeartbeat(t *testing.T) {
	cfg := config.Config{
		ListenAddr:       ":0",
		LiveKitURL:       "ws://localhost:7880",
		LiveKitAPIKey:    testAPIKey,
		LiveKitAPISecret: testAPISecret,
		ServerName:       "Mumbo SSE Test",
		ServerVersion:    "0.1.0",
		ProtocolVersion:  "1",
		TokenTTL:         time.Hour,
	}
	store := channel.NewStore()
	tracker := presence.NewTracker()
	hub := NewPublicEventHub(64)
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}

	ownerOpts, ownerAuth := newChannelOwnerOptions(t)
	handler := withChannelOwner(NewHandlerWithOptions(cfg, store, minter, minter, nil, append(ownerOpts,
		WithPresenceTracker(tracker),
		WithPublicEventHub(hub),
		WithSSEHeartbeat(50*time.Millisecond),
	)...), ownerAuth)

	// Invalid Last-Event-ID rejected before upgrade.
	badReq := httptest.NewRequest(http.MethodGet, "/api/v1/events", nil)
	badReq.Header.Set("Last-Event-ID", "not-a-number")
	badRec := httptest.NewRecorder()
	handler.ServeHTTP(badRec, badReq)
	if badRec.Code != http.StatusBadRequest {
		t.Fatalf("invalid Last-Event-ID: want 400, got %d", badRec.Code)
	}

	ts := httptest.NewUnstartedServer(handler)
	ts.Config.WriteTimeout = 80 * time.Millisecond
	ts.Start()
	defer ts.Close()

	ctx1, cancel1 := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel1()
	ctx2, cancel2 := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel2()

	frames1, comments1, done1, resp1 := startSSEReader(ctx1, t, ts.URL+"/api/v1/events", "")
	defer resp1.Body.Close()
	frames2, _, done2, resp2 := startSSEReader(ctx2, t, ts.URL+"/api/v1/events", "")
	defer resp2.Body.Close()

	waitForSSEComment(t, comments1, ": connected")
	if got := hub.SubscriberCount(); got != 2 {
		t.Fatalf("SubscriberCount: want 2, got %d", got)
	}

	// Survive past aggressive WriteTimeout (80ms) and receive keepalive comment.
	time.Sleep(150 * time.Millisecond)
	waitForSSEComment(t, comments1, ": keepalive")

	// Minting a token must NEVER emit a public SSE event (no raw JWT leak).
	tokenBody, _ := json.Marshal(map[string]any{"identity": "alice", "display_name": "Alice"})
	tokResp, err := http.Post(ts.URL+"/api/v1/channels/root/token", "application/json", bytes.NewReader(tokenBody))
	if err != nil {
		t.Fatalf("POST token: %v", err)
	}
	_ = tokResp.Body.Close()
	if tokResp.StatusCode != http.StatusOK {
		t.Fatalf("POST token status: want 200, got %d", tokResp.StatusCode)
	}

	// 1. Create channel via HTTP -> both subscribers receive channel_created.
	createBody, _ := json.Marshal(map[string]any{"parent_id": "root", "name": "Lounge", "description": "Chill"})
	resp, err := http.Post(ts.URL+"/api/v1/channels", "application/json", bytes.NewReader(createBody))
	if err != nil {
		t.Fatalf("POST /api/v1/channels: %v", err)
	}
	var created channel.Channel
	if err := json.NewDecoder(resp.Body).Decode(&created); err != nil {
		_ = resp.Body.Close()
		t.Fatalf("decode created channel: %v", err)
	}
	_ = resp.Body.Close()
	if resp.StatusCode != http.StatusCreated {
		t.Fatalf("create status: want 201, got %d", resp.StatusCode)
	}

	f1Create := waitForSSEFrame(t, frames1, func(f parsedSSEFrame) bool { return f.event == "channel_created" }, "sub1 channel_created")
	f2Create := waitForSSEFrame(t, frames2, func(f parsedSSEFrame) bool { return f.event == "channel_created" }, "sub2 channel_created")
	if strings.Contains(f1Create.data, "token") || strings.Contains(f1Create.data, "eyJ") {
		t.Fatalf("unexpected token/JWT leakage in SSE frame: %s", f1Create.data)
	}
	var evCreated PublicEvent
	if err := json.Unmarshal([]byte(f1Create.data), &evCreated); err != nil {
		t.Fatalf("unmarshal channel_created: %v", err)
	}
	if evCreated.Channel == nil || evCreated.Channel.ID != created.ID || evCreated.Channel.Name != "Lounge" {
		t.Fatalf("unexpected channel_created payload: %+v", evCreated)
	}
	if f1Create.id != f2Create.id {
		t.Fatalf("subscribers received mismatched event IDs: %s vs %s", f1Create.id, f2Create.id)
	}

	// 2. Update channel -> channel_updated emitted; no-op update emits nothing.
	newDesc := "Updated chill"
	updated, err := store.Update(created.ID, channel.UpdateRequest{Description: &newDesc})
	if err != nil {
		t.Fatalf("store.Update: %v", err)
	}
	f1Update := waitForSSEFrame(t, frames1, func(f parsedSSEFrame) bool { return f.event == "channel_updated" }, "sub1 channel_updated")
	var evUpdated PublicEvent
	if err := json.Unmarshal([]byte(f1Update.data), &evUpdated); err != nil {
		t.Fatalf("unmarshal channel_updated: %v", err)
	}
	if evUpdated.Channel == nil || evUpdated.Channel.Description != updated.Description {
		t.Fatalf("unexpected channel_updated payload: %+v", evUpdated)
	}

	// 3. Presence join -> presence_updated with Alice; leave -> participants: [] (not null).
	tracker.HandleWebhookEvent(presence.WebhookEvent{
		Event:       "participant_joined",
		Room:        presence.WebhookRoom{Name: created.RoomName()},
		Participant: presence.WebhookParticipant{Identity: "alice", Name: "Alice"},
	}, func(rn string) string {
		if ch, ok := store.GetByRoomName(rn); ok {
			return ch.ID
		}
		return ""
	})
	f1Join := waitForSSEFrame(t, frames1, func(f parsedSSEFrame) bool { return f.event == "presence_updated" }, "sub1 presence join")
	var evJoin PublicEvent
	if err := json.Unmarshal([]byte(f1Join.data), &evJoin); err != nil {
		t.Fatalf("unmarshal presence join: %v", err)
	}
	if evJoin.Participants == nil || len(*evJoin.Participants) != 1 || (*evJoin.Participants)[0].Identity != "alice" {
		t.Fatalf("unexpected presence join payload: %s", f1Join.data)
	}

	// Moderation mute/deafen/unmute updates participant flags and emits presence_updated.
	tracker.SetModerationState(created.RoomName(), "alice", presence.ModerationState{Muted: true})
	f1Mute := waitForSSEFrame(t, frames1, func(f parsedSSEFrame) bool {
		return f.event == "presence_updated" && strings.Contains(f.data, `"action":"participant_muted"`)
	}, "sub1 presence muted")
	if !strings.Contains(f1Mute.data, `"is_muted":true`) || !strings.Contains(f1Mute.data, `"server_muted":true`) || !strings.Contains(f1Mute.data, `"server_deafened":false`) {
		t.Fatalf("expected is_muted=true, server_muted=true, server_deafened=false in mute event: %s", f1Mute.data)
	}
	tracker.SetModerationState(created.RoomName(), "alice", presence.ModerationState{Muted: true, Deafened: true, WasMutedBeforeDeafen: true})
	f1Deafen := waitForSSEFrame(t, frames1, func(f parsedSSEFrame) bool {
		return f.event == "presence_updated" && strings.Contains(f.data, `"action":"participant_deafened"`)
	}, "sub1 presence deafened")
	if !strings.Contains(f1Deafen.data, `"server_deafened":true`) || !strings.Contains(f1Deafen.data, `"server_muted":true`) {
		t.Fatalf("expected server_deafened=true, server_muted=true in deafen event: %s", f1Deafen.data)
	}

	// Move participant emits presence_updated.
	tracker.MoveParticipant(created.RoomName(), "alice", "mumbo-root", "root")
	f1Move := waitForSSEFrame(t, frames1, func(f parsedSSEFrame) bool {
		return f.event == "presence_updated" && strings.Contains(f.data, `"action":"participant_moved"`)
	}, "sub1 presence moved")
	if !strings.Contains(f1Move.data, `"channel_id":"root"`) {
		t.Fatalf("expected channel_id=root in move event: %s", f1Move.data)
	}

	// Identical Reconcile must not emit noise.
	tracker.Reconcile(
		[]livekit.RoomSnapshot{{Name: "mumbo-root", NumParticipants: 1}},
		map[string][]livekit.ParticipantSnapshot{
			"mumbo-root": {{Identity: "alice", Name: "Alice", IsMuted: true, JoinedAt: (*evJoin.Participants)[0].JoinedAt}},
		},
		func(rn string) string { return "root" },
	)

	// Remove last participant -> participants must be [] (empty JSON array, never null).
	tracker.RemoveParticipant("mumbo-root", "alice")
	f1Leave := waitForSSEFrame(t, frames1, func(f parsedSSEFrame) bool {
		return f.event == "presence_updated" && strings.Contains(f.data, `"participants":[]`)
	}, "sub1 presence empty []")
	if !strings.Contains(f1Leave.data, `"participants":[]`) {
		t.Fatalf("expected participants:[] on empty presence: %s", f1Leave.data)
	}

	// 4. Delete channel via HTTP -> both subscribers receive channel_deleted.
	delReq, _ := http.NewRequest(http.MethodDelete, ts.URL+"/api/v1/channels/"+created.ID, nil)
	delResp, err := http.DefaultClient.Do(delReq)
	if err != nil {
		t.Fatalf("DELETE channel: %v", err)
	}
	_ = delResp.Body.Close()
	if delResp.StatusCode != http.StatusNoContent {
		t.Fatalf("delete status: want 204, got %d", delResp.StatusCode)
	}
	waitForSSEFrame(t, frames1, func(f parsedSSEFrame) bool {
		return f.event == "channel_deleted" && strings.Contains(f.data, created.ID)
	}, "sub1 channel_deleted")
	waitForSSEFrame(t, frames2, func(f parsedSSEFrame) bool {
		return f.event == "channel_deleted" && strings.Contains(f.data, created.ID)
	}, "sub2 channel_deleted")

	// Clean disconnect releases both subscribers.
	cancel1()
	cancel2()
	_ = resp1.Body.Close()
	_ = resp2.Body.Close()
	select {
	case <-done1:
	case <-time.After(time.Second):
		t.Fatal("sub1 reader did not exit cleanly")
	}
	select {
	case <-done2:
	case <-time.After(time.Second):
		t.Fatal("sub2 reader did not exit cleanly")
	}

	deadline := time.Now().Add(time.Second)
	for time.Now().Before(deadline) {
		if hub.SubscriberCount() == 0 {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if got := hub.SubscriberCount(); got != 0 {
		t.Fatalf("expected 0 active subscribers after disconnect, got %d", got)
	}
}

func TestEventsSSE_ReplayGapFilterAndSlowConsumerNonBlocking(t *testing.T) {
	cfg := config.Config{
		ListenAddr:       ":0",
		LiveKitURL:       "ws://localhost:7880",
		LiveKitAPIKey:    testAPIKey,
		LiveKitAPISecret: testAPISecret,
		ServerName:       "Mumbo SSE Replay Test",
		ServerVersion:    "0.1.0",
		ProtocolVersion:  "1",
		TokenTTL:         time.Hour,
	}
	store := channel.NewStore()
	tracker := presence.NewTracker()
	hub := NewPublicEventHub(3)
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	handler := NewHandlerWithOptions(cfg, store, minter, minter, nil,
		WithPresenceTracker(tracker),
		WithPublicEventHub(hub),
		WithSSEHeartbeat(50*time.Millisecond),
	)
	ts := httptest.NewServer(handler)
	defer ts.Close()

	// Record 5 events into a capacity-3 ring buffer so Last-Event-ID: 1 hits replay_gap.
	for i := range 5 {
		_, err := store.Create(channel.CreateRequest{Name: fmt.Sprintf("Room %d", i)})
		if err != nil {
			t.Fatalf("store.Create %d: %v", i, err)
		}
	}

	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	frames, _, done, resp := startSSEReader(ctx, t, ts.URL+"/api/v1/events?types=channel_created", "1")
	defer resp.Body.Close()

	gapFrame := waitForSSEFrame(t, frames, func(f parsedSSEFrame) bool { return f.event == "lag" }, "replay_gap lag event")
	if !strings.Contains(gapFrame.data, `"reason":"replay_gap"`) {
		t.Fatalf("expected replay_gap reason, got %s", gapFrame.data)
	}
	waitForSSEFrame(t, frames, func(f parsedSSEFrame) bool { return f.event == "channel_created" && strings.Contains(f.data, "Room 4") }, "retained Room 4")
	cancel()
	_ = resp.Body.Close()
	<-done

	// Slow consumer test: buffer of 2 must never stall 50 rapid Publish calls.
	_, _, sub := hub.subscribeWithReplay(0, 2, nil)
	defer sub.close()

	publishDone := make(chan struct{})
	go func() {
		defer close(publishDone)
		for i := range 50 {
			hub.Publish(PublicEvent{
				Type:      PublicEventChannelDeleted,
				ChannelID: fmt.Sprintf("ch-%d", i),
			})
		}
	}()
	select {
	case <-publishDone:
	case <-time.After(time.Second):
		t.Fatal("Publish blocked on slow subscriber")
	}
	if dropped := sub.takeDropped(); dropped == 0 {
		t.Fatal("expected slow subscriber to record dropped events")
	}

	// Disallowed event types are silently ignored by Publish.
	before := hub.nextID
	hub.Publish(PublicEvent{Type: "token_minted", ChannelID: "root"})
	if hub.nextID != before {
		t.Fatal("disallowed event type must not be published on public hub")
	}
}

func TestEventsSSE_ConcurrentStressRaceFree(t *testing.T) {
	store := channel.NewStore()
	tracker := presence.NewTracker()
	hub := NewPublicEventHub(32)
	unsubStore := store.AddChangeListener(hub.PublishChannelChange)
	defer unsubStore()
	unsubTracker := tracker.AddChangeListener(hub.PublishPresenceChange)
	defer unsubTracker()

	var wg sync.WaitGroup
	// Concurrent subscribers joining, reading briefly, and disconnecting.
	for range 6 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for range 10 {
				_, _, sub := hub.subscribeWithReplay(0, 4, nil)
				select {
				case <-sub.events:
				case <-time.After(2 * time.Millisecond):
				}
				sub.close()
			}
		}()
	}
	// Concurrent channel & presence mutations.
	wg.Add(2)
	go func() {
		defer wg.Done()
		for i := range 20 {
			ch, err := store.Create(channel.CreateRequest{Name: fmt.Sprintf("Stress %d", i)})
			if err != nil {
				t.Errorf("create: %v", err)
				continue
			}
			_ = store.Delete(ch.ID)
		}
	}()
	go func() {
		defer wg.Done()
		for i := range 20 {
			id := fmt.Sprintf("u-%d", i)
			tracker.ApplyWebhookEvent("participant_joined", "mumbo-root", id, id)
			tracker.ApplyWebhookEvent("participant_left", "mumbo-root", id, id)
		}
	}()
	wg.Wait()

	if got := hub.SubscriberCount(); got != 0 {
		t.Fatalf("expected 0 subscribers after stress test, got %d", got)
	}
}

func TestEventsSSE_ReconcilerDiffOnlyPerChannelAndCapacityRecovery(t *testing.T) {
	cfg := config.Config{
		ListenAddr:       ":0",
		LiveKitURL:       "ws://localhost:7880",
		LiveKitAPIKey:    testAPIKey,
		LiveKitAPISecret: testAPISecret,
		ServerName:       "Mumbo Reconcile SSE Test",
		ServerVersion:    "0.1.0",
		ProtocolVersion:  "1",
		TokenTTL:         time.Hour,
	}
	store := channel.NewStore()
	limitedCh, err := store.Create(channel.CreateRequest{
		ParentID: channel.RootChannelID,
		Name:     "SingleSlot",
		MaxUsers: 1,
	})
	if err != nil {
		t.Fatalf("create limited channel: %v", err)
	}
	now := time.Date(2026, 12, 24, 18, 0, 0, 0, time.UTC)
	tracker := presence.NewTracker()
	tracker.SetClock(func() time.Time { return now })
	hub := NewPublicEventHub(64)
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	handler := NewHandlerWithOptions(cfg, store, minter, minter, nil,
		WithPresenceTracker(tracker),
		WithPublicEventHub(hub),
		WithSSEHeartbeat(50*time.Millisecond),
	)
	ts := httptest.NewServer(handler)
	defer ts.Close()

	// Seed a ghost participant whose participant_left webhook was lost.
	resolve := func(rn string) string {
		if ch, ok := store.GetByRoomName(rn); ok {
			return ch.ID
		}
		return ""
	}
	tracker.HandleWebhookEvent(presence.WebhookEvent{
		Event:       "participant_joined",
		Room:        presence.WebhookRoom{Name: limitedCh.RoomName()},
		Participant: presence.WebhookParticipant{Identity: "ghost", Name: "Ghost", JoinedAt: now},
	}, resolve)

	// New user joining hits 409 channel_full while ghost occupies the single slot.
	tokBody, _ := json.Marshal(map[string]any{"identity": "bob", "display_name": "Bob"})
	resp, err := http.Post(ts.URL+"/api/v1/channels/"+limitedCh.ID+"/token", "application/json", bytes.NewReader(tokBody))
	if err != nil {
		t.Fatalf("POST token before sweep: %v", err)
	}
	_ = resp.Body.Close()
	if resp.StatusCode != http.StatusConflict {
		t.Fatalf("expected 409 channel_full before sweep, got %d", resp.StatusCode)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	frames, comments, done, sseResp := startSSEReader(ctx, t, ts.URL+"/api/v1/events?types=presence_updated", "")
	defer sseResp.Body.Close()
	waitForSSEComment(t, comments, ": connected")

	// Advance past grace window and sweep ghost -> only affected channel emits presence_updated.
	now = now.Add(10 * time.Second)
	summary := tracker.ReconcileRoom(limitedCh.RoomName(), nil, resolve)
	if summary.Removed != 1 {
		t.Fatalf("expected 1 ghost removed, got %+v", summary)
	}

	evFrame := waitForSSEFrame(t, frames, func(f parsedSSEFrame) bool {
		return f.event == "presence_updated"
	}, "reconciled presence_updated")
	var ev PublicEvent
	if err := json.Unmarshal([]byte(evFrame.data), &ev); err != nil {
		t.Fatalf("unmarshal presence_updated: %v", err)
	}
	if ev.Action != "reconciled" || ev.ChannelID != limitedCh.ID || ev.RoomName != limitedCh.RoomName() {
		t.Fatalf("unexpected reconciled SSE event: %+v", ev)
	}
	if ev.Participants == nil || len(*ev.Participants) != 0 {
		t.Fatalf("expected empty participants slice after sweep: %s", evFrame.data)
	}

	// Token mint now succeeds because capacity is released.
	resp, err = http.Post(ts.URL+"/api/v1/channels/"+limitedCh.ID+"/token", "application/json", bytes.NewReader(tokBody))
	if err != nil {
		t.Fatalf("POST token after sweep: %v", err)
	}
	_ = resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 OK after ghost sweep, got %d", resp.StatusCode)
	}

	// No-diff reconcile round emits zero additional presence_updated SSE frames.
	noDiff := tracker.ReconcileRoom(limitedCh.RoomName(), nil, resolve)
	if noDiff.Changed() {
		t.Fatalf("expected no diff, got %+v", noDiff)
	}
	select {
	case extra := <-frames:
		t.Fatalf("unexpected SSE frame on no-diff reconcile: %+v", extra)
	case <-time.After(120 * time.Millisecond):
	}

	cancel()
	_ = sseResp.Body.Close()
	<-done
}
func TestEventsSSE_LiveStreamLifecycleAndZeroSecretLeak(t *testing.T) {
	cfg := config.Config{
		ListenAddr:       ":0",
		LiveKitURL:       "ws://localhost:7880",
		LiveKitAPIKey:    testAPIKey,
		LiveKitAPISecret: testAPISecret,
		ServerName:       "Mumbo Live SSE Test",
		ServerVersion:    "0.1.0",
		ProtocolVersion:  "1",
		TokenTTL:         time.Hour,
	}
	store := channel.NewStore()
	stageCh, err := store.Create(channel.CreateRequest{
		ParentID: channel.RootChannelID,
		Name:     "Stage",
	})
	if err != nil {
		t.Fatalf("create stage channel: %v", err)
	}
	tracker := presence.NewTracker()
	hub := NewPublicEventHub(64)
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	handler := NewHandlerWithOptions(cfg, store, minter, minter, nil,
		WithPresenceTracker(tracker),
		WithPublicEventHub(hub),
		WithSSEHeartbeat(50*time.Millisecond),
	)
	ts := httptest.NewServer(handler)
	defer ts.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	frames, comments, done, sseResp := startSSEReader(
		ctx,
		t,
		ts.URL+"/api/v1/events?types=live_stream_started,live_stream_updated,live_stream_ended",
		"",
	)
	defer sseResp.Body.Close()
	waitForSSEComment(t, comments, ": connected")

	resolve := func(rn string) string {
		if ch, ok := store.GetByRoomName(rn); ok {
			return ch.ID
		}
		return ""
	}

	// Loopback live stream events must never appear on SSE.
	hub.PublishLiveStreamChange(presence.LiveStreamChangeEvent{
		Action:    presence.LiveStreamActionStarted,
		ChannelID: "loop",
		RoomName:  "mumbo-loopback-secret",
		Stream: presence.LiveStream{
			StreamID:            "IN_loop",
			RoomName:            "mumbo-loopback-secret",
			Source:              presence.LiveStreamSourceWHIP,
			ParticipantIdentity: "loop-user",
			Status:              presence.LiveStreamStatusLive,
		},
	})

	// 1. ingress_started -> live_stream_started.
	tracker.HandleWebhookEvent(presence.WebhookEvent{
		Event: "ingress_started",
		Room:  presence.WebhookRoom{Name: stageCh.RoomName()},
		Ingress: &presence.WebhookIngressInfo{
			IngressID:           "IN_sse_1",
			Name:                "OBS Stream",
			RoomName:            stageCh.RoomName(),
			InputType:           "WHIP_INPUT",
			ParticipantIdentity: "whip-alice",
		},
	}, resolve)
	fStart := waitForSSEFrame(t, frames, func(f parsedSSEFrame) bool {
		return f.event == PublicEventLiveStreamStarted
	}, "live_stream_started")
	if strings.Contains(fStart.data, `"stream_key"`) || strings.Contains(fStart.data, `"whip_url"`) || strings.Contains(fStart.data, "loopback") {
		t.Fatalf("forbidden field or loopback event leaked in SSE: %s", fStart.data)
	}
	var startEv PublicEvent
	if err := json.Unmarshal([]byte(fStart.data), &startEv); err != nil {
		t.Fatalf("unmarshal live_stream_started: %v", err)
	}
	if startEv.LiveStream == nil || startEv.LiveStream.IngressID != "IN_sse_1" || startEv.LiveStream.Status != "live" {
		t.Fatalf("unexpected live_stream_started payload: %+v", startEv)
	}

	// 2. ingress_state_changed -> live_stream_updated.
	tracker.HandleWebhookEvent(presence.WebhookEvent{
		Event: "ingress_state_changed",
		Room:  presence.WebhookRoom{Name: stageCh.RoomName()},
		Ingress: &presence.WebhookIngressInfo{
			IngressID:           "IN_sse_1",
			RoomName:            stageCh.RoomName(),
			InputType:           "WHIP_INPUT",
			ParticipantIdentity: "whip-alice",
			Status:              "ENDPOINT_BUFFERING",
		},
	}, resolve)
	fUpd := waitForSSEFrame(t, frames, func(f parsedSSEFrame) bool {
		return f.event == PublicEventLiveStreamUpdated
	}, "live_stream_updated")
	if strings.Contains(fUpd.data, `"stream_key"`) || strings.Contains(fUpd.data, `"whip_url"`) {
		t.Fatalf("forbidden field leaked in live_stream_updated SSE: %s", fUpd.data)
	}

	// 3. Screen share merges into GET /api/v1/channels/{id}/live alongside WHIP.
	tracker.HandleWebhookEvent(presence.WebhookEvent{
		Event:       "track_published",
		Room:        presence.WebhookRoom{Name: stageCh.RoomName()},
		Participant: presence.WebhookParticipant{Identity: "bob"},
		Track:       presence.WebhookTrack{SID: "TR_bob_ss", Type: "VIDEO", Source: "SCREEN_SHARE"},
	}, resolve)
	waitForSSEFrame(t, frames, func(f parsedSSEFrame) bool {
		return f.event == PublicEventLiveStreamStarted && strings.Contains(f.data, `"source":"screen_share"`)
	}, "screen share live_stream_started")

	liveResp, err := http.Get(ts.URL + "/api/v1/channels/" + stageCh.ID + "/live")
	if err != nil {
		t.Fatalf("GET /live: %v", err)
	}
	rawLive, _ := io.ReadAll(liveResp.Body)
	_ = liveResp.Body.Close()
	if liveResp.StatusCode != http.StatusOK {
		t.Fatalf("GET /live status: want 200, got %d (%s)", liveResp.StatusCode, string(rawLive))
	}
	if strings.Contains(string(rawLive), `"stream_key"`) || strings.Contains(string(rawLive), `"whip_url"`) {
		t.Fatalf("GET /live leaked forbidden fields: %s", string(rawLive))
	}
	var liveBody channelLiveResponse
	if err := json.Unmarshal(rawLive, &liveBody); err != nil {
		t.Fatalf("decode GET /live: %v", err)
	}
	if liveBody.ActiveCount != 2 || len(liveBody.Streams) != 2 {
		t.Fatalf("expected 2 merged live streams, got %+v", liveBody)
	}

	// 4. ingress_ended -> live_stream_ended.
	tracker.HandleWebhookEvent(presence.WebhookEvent{
		Event: "ingress_ended",
		Room:  presence.WebhookRoom{Name: stageCh.RoomName()},
		Ingress: &presence.WebhookIngressInfo{
			IngressID: "IN_sse_1",
			RoomName:  stageCh.RoomName(),
		},
	}, resolve)
	fEnd := waitForSSEFrame(t, frames, func(f parsedSSEFrame) bool {
		return f.event == PublicEventLiveStreamEnded && strings.Contains(f.data, "IN_sse_1")
	}, "live_stream_ended")
	if strings.Contains(fEnd.data, `"stream_key"`) || strings.Contains(fEnd.data, `"whip_url"`) {
		t.Fatalf("forbidden field leaked in live_stream_ended SSE: %s", fEnd.data)
	}

	cancel()
	_ = sseResp.Body.Close()
	<-done
}

func startSSEReaderWithAuth(ctx context.Context, t *testing.T, url, lastEventID, authHeader string) (<-chan parsedSSEFrame, <-chan string, <-chan struct{}, *http.Response) {
	t.Helper()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		t.Fatalf("NewRequestWithContext: %v", err)
	}
	req.Header.Set("Accept", "text/event-stream")
	if lastEventID != "" {
		req.Header.Set("Last-Event-ID", lastEventID)
	}
	if authHeader != "" {
		req.Header.Set("Authorization", authHeader)
	}
	resp, err := (&http.Client{}).Do(req)
	if err != nil {
		t.Fatalf("SSE GET %s: %v", url, err)
	}
	if resp.StatusCode != http.StatusOK {
		body, _ := io.ReadAll(resp.Body)
		_ = resp.Body.Close()
		t.Fatalf("SSE status: want 200, got %d (%s)", resp.StatusCode, string(body))
	}
	frames := make(chan parsedSSEFrame, 128)
	comments := make(chan string, 128)
	done := make(chan struct{})
	go func() {
		defer close(done)
		scanner := bufio.NewScanner(resp.Body)
		var cur parsedSSEFrame
		var dataLines []string
		flush := func() {
			if cur.id == "" && cur.event == "" && len(dataLines) == 0 {
				return
			}
			cur.data = strings.Join(dataLines, "\n")
			select {
			case frames <- cur:
			default:
			}
			cur = parsedSSEFrame{}
			dataLines = nil
		}
		for scanner.Scan() {
			line := scanner.Text()
			if line == "" {
				flush()
				continue
			}
			if strings.HasPrefix(line, ":") {
				select {
				case comments <- line:
				default:
				}
				continue
			}
			if val, ok := strings.CutPrefix(line, "id:"); ok {
				cur.id = strings.TrimSpace(val)
			} else if val, ok := strings.CutPrefix(line, "event:"); ok {
				cur.event = strings.TrimSpace(val)
			} else if val, ok := strings.CutPrefix(line, "data:"); ok {
				dataLines = append(dataLines, strings.TrimPrefix(val, " "))
			}
		}
		flush()
	}()
	return frames, comments, done, resp
}

func TestEventsSSE_ReadCursorUpdatedChannelAndPrivateDM(t *testing.T) {
	cfg := config.Config{
		GuestDirectMessages: true,
		ListenAddr:          ":0",
		LiveKitURL:          "ws://localhost:7880",
		LiveKitAPIKey:       testAPIKey,
		LiveKitAPISecret:    testAPISecret,
		ServerName:          "Mumbo SSE Read Receipt Test",
		ServerVersion:       "0.1.0",
		ProtocolVersion:     "1",
		TokenTTL:            time.Hour,
	}
	store := channel.NewStore()
	ch, err := store.Create(channel.CreateRequest{ParentID: channel.RootChannelID, Name: "Chat"})
	if err != nil {
		t.Fatal(err)
	}
	msgStore := message.NewMemoryStore()
	profStore := profile.NewMemoryProfileStore()
	aliceDisplay := "Alice Wonderland"
	if _, err := profStore.Patch(context.Background(), "alice", profile.PatchInput{DisplayName: &aliceDisplay}); err != nil {
		t.Fatal(err)
	}
	if _, err := profStore.SetAvatarMeta(context.Background(), "alice", profile.AvatarMeta{
		UserID:      "alice",
		ContentType: "image/png",
		ETag:        "sse-etag-alice",
		SizeBytes:   16,
	}); err != nil {
		t.Fatal(err)
	}
	hub := NewPublicEventHub(64)
	evLog := events.NewLog(128)
	var logBuf lockedBuffer
	logger := slog.New(slog.NewTextHandler(&logBuf, nil))
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatal(err)
	}
	handler := NewHandlerWithOptions(cfg, store, minter, minter, logger,
		WithMessageStore(msgStore),
		WithProfileStore(profStore),
		WithPublicEventHub(hub),
		WithEventLog(evLog),
		WithSSEHeartbeat(50*time.Millisecond),
	)
	ts := httptest.NewServer(handler)
	defer ts.Close()

	aliceAuth := mintBearerForTest(t, minter, "alice", ch.RoomName())
	bobAuth := mintBearerForTest(t, minter, "bob", ch.RoomName())
	charlieAuth := mintBearerForTest(t, minter, "charlie", ch.RoomName())

	// Seed channel message and DM message.
	chMsg, _, err := msgStore.Create(message.CreateInput{
		ClientMsgID:    "11111111-1111-4111-8111-111111111901",
		Scope:          message.ScopeChannel,
		ChannelID:      ch.ID,
		SenderIdentity: "alice",
		Body:           "public hi",
	})
	if err != nil {
		t.Fatal(err)
	}
	dmMsg, _, err := msgStore.Create(message.CreateInput{
		ClientMsgID:       "11111111-1111-4111-8111-111111111902",
		Scope:             message.ScopeDirect,
		SenderIdentity:    "bob",
		RecipientIdentity: "alice",
		Body:              "private hi",
	})
	if err != nil {
		t.Fatal(err)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()

	// Connect 4 SSE streams: unauth, alice, bob, charlie (filtered to read_cursor_updated).
	unauthFrames, unauthComments, unauthDone, unauthResp := startSSEReaderWithAuth(ctx, t, ts.URL+"/api/v1/events?types=read_cursor_updated", "", "")
	defer func() { _ = unauthResp.Body.Close() }()
	aliceFrames, aliceComments, aliceDone, aliceResp := startSSEReaderWithAuth(ctx, t, ts.URL+"/api/v1/events?types=read_cursor_updated", "", aliceAuth)
	defer func() { _ = aliceResp.Body.Close() }()
	bobFrames, bobComments, bobDone, bobResp := startSSEReaderWithAuth(ctx, t, ts.URL+"/api/v1/events?types=read_cursor_updated", "", bobAuth)
	defer func() { _ = bobResp.Body.Close() }()
	charlieFrames, charlieComments, charlieDone, charlieResp := startSSEReaderWithAuth(ctx, t, ts.URL+"/api/v1/events?types=read_cursor_updated", "", charlieAuth)
	defer func() { _ = charlieResp.Body.Close() }()

	waitForSSEComment(t, unauthComments, ": connected")
	waitForSSEComment(t, aliceComments, ": connected")
	waitForSSEComment(t, bobComments, ": connected")
	waitForSSEComment(t, charlieComments, ": connected")

	// 1. Public channel read cursor update -> broadcast to subscribers with channel access with numeric id and no unread_count.
	putReq, _ := http.NewRequest(http.MethodPut, ts.URL+"/api/v1/channels/"+ch.ID+"/read-cursor", strings.NewReader(`{"last_read_message_id":"`+chMsg.ID+`"}`))
	putReq.Header.Set("Authorization", aliceAuth)
	resp, err := http.DefaultClient.Do(putReq)
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("PUT channel read-cursor failed: resp=%v err=%v", resp, err)
	}
	_ = resp.Body.Close()

	chFrame := waitForSSEFrame(t, charlieFrames, func(f parsedSSEFrame) bool {
		return f.event == PublicEventReadCursorUpdated && strings.Contains(f.data, `"scope":"channel"`)
	}, "channel read_cursor_updated")
	if chFrame.id == "" || strings.Contains(chFrame.data, `"unread_count"`) {
		t.Fatalf("unexpected channel read_cursor_updated frame: %+v", chFrame)
	}
	if !strings.Contains(chFrame.data, `"display_name":"Alice Wonderland"`) ||
		!strings.Contains(chFrame.data, `"has_avatar":true`) ||
		!strings.Contains(chFrame.data, `"avatar_etag":"sse-etag-alice"`) {
		t.Fatalf("channel read_cursor_updated missing profile metadata: %s", chFrame.data)
	}
	firstPublicID := chFrame.id

	// 2. Fail-closed guard: Publish() strictly refuses direct read_cursor_updated events.
	beforeDirect := hub.nextID
	if rejected := hub.Publish(PublicEvent{
		Type: PublicEventReadCursorUpdated,
		ReadCursor: &ReadCursorUpdatedPayload{
			Scope:             "direct",
			Identity:          "alice",
			PeerIdentity:      "bob",
			LastReadMessageID: dmMsg.ID,
		},
	}); rejected.ID != 0 {
		t.Fatalf("PublicEventHub.Publish failed to drop direct read cursor event: %+v", rejected)
	}
	if hub.nextID != beforeDirect {
		t.Fatalf("Publish incremented nextID on rejected direct event")
	}

	// 3. Direct read cursor update by alice -> ONLY alice and bob receive it, with NO id: line and NO nextID gap.
	dmPutReq, _ := http.NewRequest(http.MethodPut, ts.URL+"/api/v1/direct-messages/bob/read-cursor", strings.NewReader(`{"last_read_message_id":"`+dmMsg.ID+`"}`))
	dmPutReq.Header.Set("Authorization", aliceAuth)
	dmResp, err := http.DefaultClient.Do(dmPutReq)
	if err != nil || dmResp.StatusCode != http.StatusOK {
		t.Fatalf("PUT DM read-cursor failed: resp=%v err=%v", dmResp, err)
	}
	_ = dmResp.Body.Close()

	aliceDMFrame := waitForSSEFrame(t, aliceFrames, func(f parsedSSEFrame) bool {
		return f.event == PublicEventReadCursorUpdated && strings.Contains(f.data, `"scope":"direct"`)
	}, "alice DM read_cursor_updated")
	bobDMFrame := waitForSSEFrame(t, bobFrames, func(f parsedSSEFrame) bool {
		return f.event == PublicEventReadCursorUpdated && strings.Contains(f.data, `"scope":"direct"`)
	}, "bob DM read_cursor_updated")
	if aliceDMFrame.id != "" || bobDMFrame.id != "" {
		t.Fatalf("DM read_cursor_updated must omit SSE id: line: alice=%q bob=%q", aliceDMFrame.id, bobDMFrame.id)
	}
	if strings.Contains(aliceDMFrame.data, `"unread_count"`) || strings.Contains(bobDMFrame.data, `"unread_count"`) {
		t.Fatalf("DM read_cursor_updated leaked unread_count: %s", aliceDMFrame.data)
	}
	for _, f := range []parsedSSEFrame{aliceDMFrame, bobDMFrame} {
		if !strings.Contains(f.data, `"display_name":"Alice Wonderland"`) ||
			!strings.Contains(f.data, `"has_avatar":true`) ||
			!strings.Contains(f.data, `"avatar_etag":"sse-etag-alice"`) {
			t.Fatalf("DM read_cursor_updated missing profile metadata: %s", f.data)
		}
	}

	// Confirm unauth and charlie receive NO DM read_cursor_updated event.
	drainNoDM := func(name string, ch <-chan parsedSSEFrame) {
		timer := time.NewTimer(150 * time.Millisecond)
		defer timer.Stop()
		for {
			select {
			case f := <-ch:
				if strings.Contains(f.data, `"scope":"direct"`) || strings.Contains(f.data, dmMsg.ID) {
					t.Fatalf("%s SSE leaked DM read_cursor_updated: %+v", name, f)
				}
			case <-timer.C:
				return
			}
		}
	}
	drainNoDM("unauth", unauthFrames)
	drainNoDM("charlie", charlieFrames)

	// Confirm zero nextID gap and zero replay of DM read cursor via Last-Event-ID.
	if hub.nextID != beforeDirect {
		t.Fatalf("DM read cursor incremented public hub.nextID: before=%d after=%d", beforeDirect, hub.nextID)
	}
	replayed, _, replaySub := hub.subscribeWithReplay(0, 16, nil)
	replaySub.close()
	_ = replayed
	afterChannelReplay, _, replaySub2 := hub.subscribeWithReplay(1, 16, []string{PublicEventReadCursorUpdated})
	replaySub2.close()
	if len(afterChannelReplay) != 0 {
		t.Fatalf("Last-Event-ID replay leaked events after channel cursor: %+v", afterChannelReplay)
	}
	// Verify channel read cursor IS replayable from Last-Event-ID: 0 (via direct ring buffer check after explicit event).
	var firstIDUint uint64
	_, _ = fmt.Sscanf(firstPublicID, "%d", &firstIDUint)
	if firstIDUint > 1 {
		chReplay, _, rSub := hub.subscribeWithReplay(firstIDUint-1, 16, []string{PublicEventReadCursorUpdated})
		rSub.close()
		if len(chReplay) != 1 || chReplay[0].ReadCursor == nil || chReplay[0].ReadCursor.Scope != "channel" {
			t.Fatalf("expected channel read_cursor_updated replayable, got %+v", chReplay)
		}
	}

	cancel()
	_ = unauthResp.Body.Close()
	_ = aliceResp.Body.Close()
	_ = bobResp.Body.Close()
	_ = charlieResp.Body.Close()
	<-unauthDone
	<-aliceDone
	<-bobDone
	<-charlieDone

	// Confirm zero leakage in eventLog and slog after all SSE handlers finish.
	if strings.Contains(logBuf.String(), dmMsg.ID) {
		t.Fatalf("slog leaked DM read cursor message ID")
	}
	for _, entry := range evLog.List("", 100) {
		raw, _ := json.Marshal(entry)
		if strings.Contains(string(raw), dmMsg.ID) || strings.Contains(string(raw), "read_cursor") {
			t.Fatalf("eventLog leaked DM read cursor: %s", raw)
		}
	}
}

type lockedBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *lockedBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *lockedBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

func TestEventsSSE_MessageCreatedMentionsAndSliceImmutability(t *testing.T) {
	hub := NewPublicEventHub(16)
	_, _, sub := hub.subscribeWithReplay(0, 8, []string{PublicEventMessageCreated})
	defer sub.close()

	mentions := []string{"bob", "carol"}
	msgWithMentions := message.Message{
		ID:                "msg-1",
		Seq:               1,
		ClientMsgID:       "00000000-0000-4000-8000-000000000010",
		Scope:             message.ScopeChannel,
		ChannelID:         "general",
		SenderIdentity:    "alice",
		Body:              "ping @bob @carol @all",
		Format:            message.FormatPlain,
		MentionIdentities: mentions,
		MentionAll:        true,
		CreatedAt:         time.Date(2026, 12, 26, 1, 0, 0, 0, time.UTC),
	}
	hub.PublishMessageCreated(msgWithMentions, "mumbo-general")

	// Mutate caller slice after publish; subscriber copy and ring buffer must remain unaffected.
	mentions[0] = "MUTATED"

	ev := <-sub.events
	if ev.Message == nil || !ev.Message.MentionAll || len(ev.Message.MentionIdentities) != 2 || ev.Message.MentionIdentities[0] != "bob" {
		t.Fatalf("unexpected SSE message mentions (possible slice aliasing): %+v", ev.Message)
	}
	cloned := clonePublicEvent(ev)
	cloned.Message.MentionIdentities[1] = "CLONE_MUTATED"
	if ev.Message.MentionIdentities[1] != "carol" {
		t.Fatalf("clonePublicEvent shared MentionIdentities backing array: got %q", ev.Message.MentionIdentities[1])
	}

	raw, err := json.Marshal(ev)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(raw), `"mention_identities":["bob","carol"]`) || !strings.Contains(string(raw), `"mention_all":true`) {
		t.Fatalf("expected mentions in SSE JSON payload, got %s", raw)
	}

	// Message without mentions omits both fields.
	plainMsg := message.Message{
		ID:             "msg-2",
		Seq:            2,
		ClientMsgID:    "00000000-0000-4000-8000-000000000011",
		Scope:          message.ScopeTree,
		ChannelID:      "general",
		SenderIdentity: "alice",
		Body:           "tree plain",
		Format:         message.FormatPlain,
		CreatedAt:      time.Date(2026, 12, 26, 1, 1, 0, 0, time.UTC),
	}
	hub.PublishMessageCreated(plainMsg, "mumbo-general")
	plainEv := <-sub.events
	plainRaw, err := json.Marshal(plainEv)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(plainRaw), "mention_identities") || strings.Contains(string(plainRaw), "mention_all") {
		t.Fatalf("expected unset mentions omitted in SSE JSON payload, got %s", plainRaw)
	}

	// Tree message with mentions emits both fields.
	treeMentionMsg := message.Message{
		ID:                "msg-3",
		Seq:               3,
		ClientMsgID:       "00000000-0000-4000-8000-000000000012",
		Scope:             message.ScopeTree,
		ChannelID:         "sub1",
		TreeRootID:        "general",
		SenderIdentity:    "alice",
		Body:              "tree alert",
		Format:            message.FormatPlain,
		MentionIdentities: []string{"dave"},
		MentionAll:        true,
		CreatedAt:         time.Date(2026, 12, 26, 1, 2, 0, 0, time.UTC),
	}
	hub.PublishMessageCreated(treeMentionMsg, "mumbo-sub1")
	treeEv := <-sub.events
	if treeEv.Message == nil || !treeEv.Message.MentionAll || len(treeEv.Message.MentionIdentities) != 1 || treeEv.Message.MentionIdentities[0] != "dave" {
		t.Fatalf("unexpected tree SSE message mentions: %+v", treeEv.Message)
	}
}

func TestEventsSSE_PrivateDirectMessageCreatedAndFailClosed(t *testing.T) {
	if isAllowedPublicEventType(PublicEventDirectMessageCreated) {
		t.Fatal("isAllowedPublicEventType must exclude direct_message_created")
	}

	cfg := config.Config{
		GuestDirectMessages:    true,
		ListenAddr:             ":0",
		LiveKitURL:             "ws://localhost:7880",
		LiveKitAPIKey:          testAPIKey,
		LiveKitAPISecret:       testAPISecret,
		ServerName:             "Mumbo SSE Private DM Test",
		ServerVersion:          "0.1.0",
		ProtocolVersion:        "1",
		TokenTTL:               time.Hour,
		MessageRateLimitPerMin: 60,
	}
	store := channel.NewStore()
	ch, err := store.Create(channel.CreateRequest{ParentID: channel.RootChannelID, Name: "Lobby"})
	if err != nil {
		t.Fatal(err)
	}
	msgStore := message.NewMemoryStore()
	hub := NewPublicEventHub(64)
	evLog := events.NewLog(128)
	auditStore := audit.NewMemoryStore()
	var logBuf lockedBuffer
	logger := slog.New(slog.NewTextHandler(&logBuf, nil))
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatal(err)
	}
	handler := NewHandlerWithOptions(cfg, store, minter, minter, logger,
		WithMessageStore(msgStore),
		WithPublicEventHub(hub),
		WithEventLog(evLog),
		WithAuditStore(auditStore),
		WithSSEHeartbeat(50*time.Millisecond),
	)
	ts := httptest.NewServer(handler)
	defer ts.Close()

	aliceAuth := mintBearerForTest(t, minter, "alice", ch.RoomName())
	bobAuth := mintBearerForTest(t, minter, "bob", ch.RoomName())
	charlieAuth := mintBearerForTest(t, minter, "charlie", ch.RoomName())

	// Fail-closed: PublicEventHub.Publish rejects direct_message_created and ScopeDirect messages.
	beforeNextID := hub.nextID
	beforeItems := len(hub.items)
	if rejected := hub.Publish(PublicEvent{
		Type:     PublicEventDirectMessageCreated,
		Identity: "alice",
		Message: &message.Message{
			ID:                "dm-rejected",
			Scope:             message.ScopeDirect,
			SenderIdentity:    "alice",
			RecipientIdentity: "bob",
			Body:              "should-never-enter-ring",
		},
	}); rejected.ID != 0 {
		t.Fatalf("Publish accepted direct_message_created: %+v", rejected)
	}
	if rejected := hub.Publish(PublicEvent{
		Type:     PublicEventMessageCreated,
		Identity: "alice",
		Message: &message.Message{
			ID:                "dm-rejected-scope",
			Scope:             message.ScopeDirect,
			SenderIdentity:    "alice",
			RecipientIdentity: "bob",
			Body:              "should-never-enter-ring",
		},
	}); rejected.ID != 0 {
		t.Fatalf("Publish accepted ScopeDirect under message_created: %+v", rejected)
	}
	if hub.nextID != beforeNextID || len(hub.items) != beforeItems {
		t.Fatalf("rejected DM publish mutated ring buffer: nextID %d->%d items %d->%d", beforeNextID, hub.nextID, beforeItems, len(hub.items))
	}

	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()

	unauthFrames, unauthComments, unauthDone, unauthResp := startSSEReaderWithAuth(ctx, t, ts.URL+"/api/v1/events?types=direct_message_created", "", "")
	defer func() { _ = unauthResp.Body.Close() }()
	aliceFrames, aliceComments, aliceDone, aliceResp := startSSEReaderWithAuth(ctx, t, ts.URL+"/api/v1/events?types=direct_message_created", "", aliceAuth)
	defer func() { _ = aliceResp.Body.Close() }()
	bobFrames, bobComments, bobDone, bobResp := startSSEReaderWithAuth(ctx, t, ts.URL+"/api/v1/events?types=direct_message_created", "", bobAuth)
	defer func() { _ = bobResp.Body.Close() }()
	charlieFrames, charlieComments, charlieDone, charlieResp := startSSEReaderWithAuth(ctx, t, ts.URL+"/api/v1/events?types=direct_message_created", "", charlieAuth)
	defer func() { _ = charlieResp.Body.Close() }()

	waitForSSEComment(t, unauthComments, ": connected")
	waitForSSEComment(t, aliceComments, ": connected")
	waitForSSEComment(t, bobComments, ": connected")
	waitForSSEComment(t, charlieComments, ": connected")

	secretText := "ephemeral-private-dm-sse-secret-999"
	clientMsgID := "11111111-1111-4111-8111-111111111999"
	postBody := `{"client_msg_id":"` + clientMsgID + `","body":"` + secretText + `","mention_identities":["bob"]}`
	postReq, _ := http.NewRequest(http.MethodPost, ts.URL+"/api/v1/direct-messages/bob", strings.NewReader(postBody))
	postReq.Header.Set("Authorization", aliceAuth)
	resp, err := http.DefaultClient.Do(postReq)
	if err != nil || resp.StatusCode != http.StatusCreated {
		t.Fatalf("POST DM failed: resp=%v err=%v", resp, err)
	}
	var mutResp messageMutationResponse
	_ = json.NewDecoder(resp.Body).Decode(&mutResp)
	_ = resp.Body.Close()

	aliceFrame := waitForSSEFrame(t, aliceFrames, func(f parsedSSEFrame) bool {
		return f.event == PublicEventDirectMessageCreated
	}, "alice direct_message_created")
	bobFrame := waitForSSEFrame(t, bobFrames, func(f parsedSSEFrame) bool {
		return f.event == PublicEventDirectMessageCreated
	}, "bob direct_message_created")

	for name, f := range map[string]parsedSSEFrame{"alice": aliceFrame, "bob": bobFrame} {
		if f.id != "" {
			t.Fatalf("%s direct_message_created must omit SSE id: line, got %q", name, f.id)
		}
		var ev PublicEvent
		if err := json.Unmarshal([]byte(f.data), &ev); err != nil {
			t.Fatalf("%s unmarshal direct_message_created: %v", name, err)
		}
		if ev.ID != 0 || ev.Type != PublicEventDirectMessageCreated || ev.Identity != "alice" ||
			ev.Message == nil || ev.Message.ID != mutResp.Message.ID || ev.Message.Body != secretText ||
			ev.Message.RecipientIdentity != "bob" {
			t.Fatalf("%s unexpected direct_message_created payload: %+v", name, ev)
		}
	}

	// Deduplicated replay (HTTP 200) must NOT re-emit direct_message_created.
	dupReq, _ := http.NewRequest(http.MethodPost, ts.URL+"/api/v1/direct-messages/bob", strings.NewReader(postBody))
	dupReq.Header.Set("Authorization", aliceAuth)
	dupResp, err := http.DefaultClient.Do(dupReq)
	if err != nil || dupResp.StatusCode != http.StatusOK {
		t.Fatalf("POST DM dedup failed: resp=%v err=%v", dupResp, err)
	}
	_ = dupResp.Body.Close()

	drainForbidden := func(name string, ch <-chan parsedSSEFrame) {
		timer := time.NewTimer(150 * time.Millisecond)
		defer timer.Stop()
		for {
			select {
			case f := <-ch:
				t.Fatalf("%s unexpectedly received direct_message_created frame: %+v", name, f)
			case <-timer.C:
				return
			}
		}
	}
	drainForbidden("unauth", unauthFrames)
	drainForbidden("charlie", charlieFrames)
	drainForbidden("alice (dedup replay)", aliceFrames)
	drainForbidden("bob (dedup replay)", bobFrames)

	// Confirm ring buffer & nextID untouched and Last-Event-ID replay yields nothing.
	if hub.nextID != beforeNextID || len(hub.items) != beforeItems {
		t.Fatalf("direct_message_created mutated hub state: nextID %d->%d items %d->%d", beforeNextID, hub.nextID, beforeItems, len(hub.items))
	}
	replayed, _, rSub := hub.subscribeWithReplay(0, 16, []string{PublicEventDirectMessageCreated})
	rSub.close()
	if len(replayed) != 0 {
		t.Fatalf("Last-Event-ID replay leaked direct_message_created: %+v", replayed)
	}

	cancel()
	_ = unauthResp.Body.Close()
	_ = aliceResp.Body.Close()
	_ = bobResp.Body.Close()
	_ = charlieResp.Body.Close()
	<-unauthDone
	<-aliceDone
	<-bobDone
	<-charlieDone

	// Confirm zero DM leakage in eventLog, auditStore, and slog.
	if strings.Contains(logBuf.String(), secretText) || strings.Contains(logBuf.String(), mutResp.Message.ID) {
		t.Fatalf("slog leaked private DM event: %s", logBuf.String())
	}
	for _, entry := range evLog.List("", 200) {
		raw, _ := json.Marshal(entry)
		if strings.Contains(string(raw), secretText) || strings.Contains(string(raw), mutResp.Message.ID) || strings.Contains(string(raw), PublicEventDirectMessageCreated) {
			t.Fatalf("eventLog leaked private DM event: %s", raw)
		}
	}
	auditPage, err := auditStore.Query(context.Background(), audit.Query{Limit: 100})
	if err != nil {
		t.Fatal(err)
	}
	for _, entry := range auditPage.Entries {
		raw, _ := json.Marshal(entry)
		if strings.Contains(string(raw), secretText) || strings.Contains(string(raw), mutResp.Message.ID) || strings.Contains(string(raw), PublicEventDirectMessageCreated) {
			t.Fatalf("auditStore leaked private DM event: %s", raw)
		}
	}
}

func TestEventsSSE_EphemeralTypingUpdatedChannelAndPrivateDM(t *testing.T) {
	cfg := config.Config{
		GuestDirectMessages: true,
		ListenAddr:          ":0",
		LiveKitURL:          "ws://localhost:7880",
		LiveKitAPIKey:       testAPIKey,
		LiveKitAPISecret:    testAPISecret,
		ServerName:          "Mumbo SSE Typing Test",
		ServerVersion:       "0.1.0",
		ProtocolVersion:     "1",
		TokenTTL:            time.Hour,
	}
	store := channel.NewStore()
	ch, err := store.Create(channel.CreateRequest{ParentID: channel.RootChannelID, Name: "Lobby"})
	if err != nil {
		t.Fatal(err)
	}
	msgStore := message.NewMemoryStore()
	profStore := profile.NewMemoryProfileStore()
	aliceDisplay := "Alice Typer"
	if _, err := profStore.Patch(context.Background(), "alice", profile.PatchInput{DisplayName: &aliceDisplay}); err != nil {
		t.Fatal(err)
	}
	if _, err := profStore.SetAvatarMeta(context.Background(), "alice", profile.AvatarMeta{
		UserID:      "alice",
		ContentType: "image/png",
		ETag:        "typing-etag-alice",
		SizeBytes:   16,
	}); err != nil {
		t.Fatal(err)
	}

	hub := NewPublicEventHub(64)
	evLog := events.NewLog(128)
	auditStore := audit.NewMemoryStore()
	var logBuf lockedBuffer
	logger := slog.New(slog.NewTextHandler(&logBuf, nil))
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatal(err)
	}

	handler := NewHandlerWithOptions(cfg, store, minter, minter, logger,
		WithMessageStore(msgStore),
		WithProfileStore(profStore),
		WithPublicEventHub(hub),
		WithEventLog(evLog),
		WithAuditStore(auditStore),
		WithSSEHeartbeat(50*time.Millisecond),
	)
	ts := httptest.NewServer(handler)
	defer ts.Close()

	aliceAuth := mintBearerForTest(t, minter, "alice", ch.RoomName())
	bobAuth := mintBearerForTest(t, minter, "bob", ch.RoomName())
	charlieAuth := mintBearerForTest(t, minter, "charlie", ch.RoomName())

	// 1. Disallowed from public replayable event types and rejected by Publish().
	if isAllowedPublicEventType(PublicEventTypingUpdated) {
		t.Fatalf("isAllowedPublicEventType(%q) must be false", PublicEventTypingUpdated)
	}
	beforeNextID := hub.nextID
	beforeItems := len(hub.items)
	for _, bad := range []PublicEvent{
		{
			Type:      PublicEventTypingUpdated,
			ChannelID: ch.ID,
			Identity:  "alice",
			Typing: &TypingUpdatedPayload{
				Scope:     "channel",
				Identity:  "alice",
				ChannelID: ch.ID,
				IsTyping:  true,
			},
		},
		{
			Type:     PublicEventTypingUpdated,
			Identity: "alice",
			Typing: &TypingUpdatedPayload{
				Scope:        "direct",
				Identity:     "alice",
				PeerIdentity: "bob",
				IsTyping:     true,
			},
		},
		{
			// Even if someone passes an allowed event type with non-nil Typing payload, fail closed.
			Type:      PublicEventChannelUpdated,
			ChannelID: ch.ID,
			Typing: &TypingUpdatedPayload{
				Scope:     "channel",
				Identity:  "alice",
				ChannelID: ch.ID,
				IsTyping:  true,
			},
		},
	} {
		if got := hub.Publish(bad); got.ID != 0 {
			t.Fatalf("Publish accepted forbidden typing event %+v -> %+v", bad, got)
		}
	}
	if hub.nextID != beforeNextID || len(hub.items) != beforeItems {
		t.Fatalf("Publish mutated hub state on rejected typing events: nextID %d->%d items %d->%d",
			beforeNextID, hub.nextID, beforeItems, len(hub.items))
	}

	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer cancel()

	// Subscribe 4 SSE clients filtered to typing_updated (and verify a non-typing subscriber ignores typing_updated).
	unauthFrames, unauthComments, unauthDone, unauthResp := startSSEReaderWithAuth(ctx, t, ts.URL+"/api/v1/events?types=typing_updated", "", "")
	defer func() { _ = unauthResp.Body.Close() }()
	aliceFrames, aliceComments, aliceDone, aliceResp := startSSEReaderWithAuth(ctx, t, ts.URL+"/api/v1/events?types=typing_updated", "", aliceAuth)
	defer func() { _ = aliceResp.Body.Close() }()
	bobFrames, bobComments, bobDone, bobResp := startSSEReaderWithAuth(ctx, t, ts.URL+"/api/v1/events?types=typing_updated", "", bobAuth)
	defer func() { _ = bobResp.Body.Close() }()
	charlieFrames, charlieComments, charlieDone, charlieResp := startSSEReaderWithAuth(ctx, t, ts.URL+"/api/v1/events?types=typing_updated", "", charlieAuth)
	defer func() { _ = charlieResp.Body.Close() }()
	otherFrames, otherComments, otherDone, otherResp := startSSEReaderWithAuth(ctx, t, ts.URL+"/api/v1/events?types=channel_updated", "", "")
	defer func() { _ = otherResp.Body.Close() }()

	waitForSSEComment(t, unauthComments, ": connected")
	waitForSSEComment(t, aliceComments, ": connected")
	waitForSSEComment(t, bobComments, ": connected")
	waitForSSEComment(t, charlieComments, ": connected")
	waitForSSEComment(t, otherComments, ": connected")

	// 2. Channel typing indicator -> delivered to typing_updated subscribers with channel access with NO id: line and JSON id == 0.
	chTypingReq, _ := http.NewRequest(http.MethodPost, ts.URL+"/api/v1/channels/"+ch.ID+"/typing", strings.NewReader(`{}`))
	chTypingReq.Header.Set("Authorization", aliceAuth)
	chTypingResp, err := http.DefaultClient.Do(chTypingReq)
	if err != nil || chTypingResp.StatusCode != http.StatusOK {
		t.Fatalf("POST channel typing failed: resp=%v err=%v", chTypingResp, err)
	}
	_ = chTypingResp.Body.Close()

	chFrame := waitForSSEFrame(t, charlieFrames, func(f parsedSSEFrame) bool {
		return f.event == PublicEventTypingUpdated && strings.Contains(f.data, `"scope":"channel"`)
	}, "channel typing_updated start")
	if chFrame.id != "" {
		t.Fatalf("channel typing_updated must omit SSE id: line, got %q", chFrame.id)
	}
	var chEv PublicEvent
	if err := json.Unmarshal([]byte(chFrame.data), &chEv); err != nil {
		t.Fatalf("unmarshal channel typing_updated: %v", err)
	}
	if chEv.ID != 0 || chEv.Typing == nil || !chEv.Typing.IsTyping || chEv.Typing.ExpiresAt == nil ||
		chEv.Typing.DisplayName != "Alice Typer" || !chEv.Typing.HasAvatar || chEv.Typing.AvatarETag != "typing-etag-alice" {
		t.Fatalf("unexpected channel typing_updated event: %+v", chEv)
	}
	if hub.nextID != beforeNextID || len(hub.items) != beforeItems {
		t.Fatalf("channel typing_updated mutated hub buffer: nextID %d->%d items %d->%d",
			beforeNextID, hub.nextID, beforeItems, len(hub.items))
	}

	// Verify channel message send immediately auto-clears typing and emits is_typing:false.
	chMsgBody := `{"client_msg_id":"` + uuidForTest(701) + `","body":"hello room"}`
	sendChMsg := func() int {
		req, _ := http.NewRequest(http.MethodPost, ts.URL+"/api/v1/channels/"+ch.ID+"/messages", strings.NewReader(chMsgBody))
		req.Header.Set("Authorization", aliceAuth)
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		_ = resp.Body.Close()
		return resp.StatusCode
	}
	if code := sendChMsg(); code != http.StatusCreated {
		t.Fatalf("send channel message status=%d want 201", code)
	}
	chStopFrame := waitForSSEFrame(t, charlieFrames, func(f parsedSSEFrame) bool {
		return f.event == PublicEventTypingUpdated && strings.Contains(f.data, `"scope":"channel"`) && strings.Contains(f.data, `"is_typing":false`)
	}, "channel typing_updated auto-clear")
	if chStopFrame.id != "" {
		t.Fatalf("channel typing_updated stop must omit SSE id: line, got %q", chStopFrame.id)
	}
	var chStopEv PublicEvent
	if err := json.Unmarshal([]byte(chStopFrame.data), &chStopEv); err != nil {
		t.Fatal(err)
	}
	if chStopEv.ID != 0 || chStopEv.Typing == nil || chStopEv.Typing.IsTyping || chStopEv.Typing.ExpiresAt != nil {
		t.Fatalf("unexpected channel typing_updated stop event: %+v", chStopEv)
	}

	// Deduplicated retry must NOT emit another typing stop event.
	if code := sendChMsg(); code != http.StatusOK {
		t.Fatalf("deduplicated channel message status=%d want 200", code)
	}

	// Channel message advanced public hub.nextID (message_created + read_cursor_updated); record baseline before DM typing.
	afterChNextID := hub.nextID
	afterChItems := len(hub.items)

	// 3. Direct typing indicator -> ONLY alice and bob receive it, NO id: line, id == 0, ZERO hub mutation.
	dmTypingReq, _ := http.NewRequest(http.MethodPost, ts.URL+"/api/v1/direct-messages/bob/typing", nil)
	dmTypingReq.Header.Set("Authorization", aliceAuth)
	dmTypingResp, err := http.DefaultClient.Do(dmTypingReq)
	if err != nil || dmTypingResp.StatusCode != http.StatusOK {
		t.Fatalf("POST DM typing failed: resp=%v err=%v", dmTypingResp, err)
	}
	if cc := dmTypingResp.Header.Get("Cache-Control"); cc != "no-store" {
		t.Fatalf("DM typing missing Cache-Control: no-store, got %q", cc)
	}
	_ = dmTypingResp.Body.Close()

	aliceDMStart := waitForSSEFrame(t, aliceFrames, func(f parsedSSEFrame) bool {
		return f.event == PublicEventTypingUpdated && strings.Contains(f.data, `"scope":"direct"`) && strings.Contains(f.data, `"is_typing":true`)
	}, "alice DM typing start")
	bobDMStart := waitForSSEFrame(t, bobFrames, func(f parsedSSEFrame) bool {
		return f.event == PublicEventTypingUpdated && strings.Contains(f.data, `"scope":"direct"`) && strings.Contains(f.data, `"is_typing":true`)
	}, "bob DM typing start")
	if aliceDMStart.id != "" || bobDMStart.id != "" {
		t.Fatalf("DM typing_updated must omit SSE id: line: alice=%q bob=%q", aliceDMStart.id, bobDMStart.id)
	}
	var dmStartEv PublicEvent
	if err := json.Unmarshal([]byte(bobDMStart.data), &dmStartEv); err != nil {
		t.Fatal(err)
	}
	if dmStartEv.ID != 0 || dmStartEv.Typing == nil || dmStartEv.Typing.Scope != "direct" ||
		dmStartEv.Typing.Identity != "alice" || dmStartEv.Typing.PeerIdentity != "bob" ||
		!dmStartEv.Typing.IsTyping || dmStartEv.Typing.ExpiresAt == nil ||
		dmStartEv.Typing.DisplayName != "Alice Typer" || !dmStartEv.Typing.HasAvatar || dmStartEv.Typing.AvatarETag != "typing-etag-alice" {
		t.Fatalf("unexpected DM typing_updated start event: %+v", dmStartEv)
	}
	if hub.nextID != afterChNextID || len(hub.items) != afterChItems {
		t.Fatalf("DM typing_updated mutated hub buffer: nextID %d->%d items %d->%d",
			afterChNextID, hub.nextID, afterChItems, len(hub.items))
	}

	// Sending a non-duplicate DM auto-clears typing and emits is_typing:false exclusively to alice & bob.
	dmMsgBody := `{"client_msg_id":"` + uuidForTest(702) + `","body":"secret dm typing stop"}`
	sendDM := func() int {
		req, _ := http.NewRequest(http.MethodPost, ts.URL+"/api/v1/direct-messages/bob", strings.NewReader(dmMsgBody))
		req.Header.Set("Authorization", aliceAuth)
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		_ = resp.Body.Close()
		return resp.StatusCode
	}
	if code := sendDM(); code != http.StatusCreated {
		t.Fatalf("send DM status=%d want 201", code)
	}
	aliceDMStop := waitForSSEFrame(t, aliceFrames, func(f parsedSSEFrame) bool {
		return f.event == PublicEventTypingUpdated && strings.Contains(f.data, `"scope":"direct"`) && strings.Contains(f.data, `"is_typing":false`)
	}, "alice DM typing auto-clear")
	bobDMStop := waitForSSEFrame(t, bobFrames, func(f parsedSSEFrame) bool {
		return f.event == PublicEventTypingUpdated && strings.Contains(f.data, `"scope":"direct"`) && strings.Contains(f.data, `"is_typing":false`)
	}, "bob DM typing auto-clear")
	if aliceDMStop.id != "" || bobDMStop.id != "" {
		t.Fatalf("DM typing_updated stop must omit SSE id: line: alice=%q bob=%q", aliceDMStop.id, bobDMStop.id)
	}

	// Deduplicated DM retry must NOT emit another stop event.
	if code := sendDM(); code != http.StatusOK {
		t.Fatalf("deduplicated DM status=%d want 200", code)
	}
	if hub.nextID != afterChNextID || len(hub.items) != afterChItems {
		t.Fatalf("DM send/typing mutated public hub buffer: nextID %d->%d items %d->%d",
			afterChNextID, hub.nextID, afterChItems, len(hub.items))
	}

	// Verify unauth, charlie, and wrong-type filter subscriber received zero unexpected typing frames.
	drainCheck := func(name string, ch <-chan parsedSSEFrame, forbid func(parsedSSEFrame) bool) {
		timer := time.NewTimer(150 * time.Millisecond)
		defer timer.Stop()
		for {
			select {
			case f := <-ch:
				if forbid(f) {
					t.Fatalf("%s SSE received forbidden frame: %+v", name, f)
				}
			case <-timer.C:
				return
			}
		}
	}
	isDirectOrDup := func(f parsedSSEFrame) bool {
		return strings.Contains(f.data, `"scope":"direct"`)
	}
	drainCheck("unauth", unauthFrames, func(f parsedSSEFrame) bool {
		return isDirectOrDup(f) || (f.event == PublicEventTypingUpdated && strings.Contains(f.data, `"is_typing":false`))
	})
	drainCheck("charlie", charlieFrames, isDirectOrDup)
	drainCheck("types=channel_updated", otherFrames, func(f parsedSSEFrame) bool {
		return f.event == PublicEventTypingUpdated
	})
	drainCheck("alice-dup-stop", aliceFrames, func(f parsedSSEFrame) bool {
		return f.event == PublicEventTypingUpdated
	})
	drainCheck("bob-dup-stop", bobFrames, func(f parsedSSEFrame) bool {
		return f.event == PublicEventTypingUpdated
	})

	// Replay check: Last-Event-ID: 0 must NEVER include typing_updated.
	replayed, _, rSub := hub.subscribeWithReplay(0, 16, []string{PublicEventTypingUpdated})
	rSub.close()
	if len(replayed) != 0 {
		t.Fatalf("Last-Event-ID replay leaked typing_updated: %+v", replayed)
	}

	cancel()
	_ = unauthResp.Body.Close()
	_ = aliceResp.Body.Close()
	_ = bobResp.Body.Close()
	_ = charlieResp.Body.Close()
	_ = otherResp.Body.Close()
	<-unauthDone
	<-aliceDone
	<-bobDone
	<-charlieDone
	<-otherDone

	// Confirm zero DM typing leakage in eventLog, auditStore, or handler slog output
	// (loggingMiddleware emits generic msg="http request" access lines and is out of scope).
	for _, line := range strings.Split(strings.TrimSpace(logBuf.String()), "\n") {
		if line == "" || strings.Contains(line, `msg="http request"`) {
			continue
		}
		if strings.Contains(line, "direct_typing") || strings.Contains(line, "typing_updated") || strings.Contains(line, "bob") || strings.Contains(line, "alice") || strings.Contains(line, "is_typing") {
			t.Fatalf("slog leaked DM typing details: %s", line)
		}
	}
	if strings.Contains(logBuf.String(), "direct_typing") || strings.Contains(logBuf.String(), "typing_updated") || strings.Contains(logBuf.String(), "is_typing") {
		t.Fatalf("slog leaked DM typing state: %s", logBuf.String())
	}
	for _, entry := range evLog.List("", 200) {
		raw, _ := json.Marshal(entry)
		if strings.Contains(string(raw), "typing") || strings.Contains(string(raw), "bob") {
			t.Fatalf("eventLog leaked DM typing details: %s", raw)
		}
	}
	auditPage, err := auditStore.Query(context.Background(), audit.Query{Limit: 100})
	if err != nil {
		t.Fatal(err)
	}
	for _, entry := range auditPage.Entries {
		raw, _ := json.Marshal(entry)
		if strings.Contains(string(raw), "typing") || strings.Contains(string(raw), "bob") {
			t.Fatalf("auditStore leaked DM typing details: %s", raw)
		}
	}
}
