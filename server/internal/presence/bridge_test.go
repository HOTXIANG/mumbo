package presence

import (
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
)

func TestTrackerBridgesEventsPresenceStore(t *testing.T) {
	now := time.Date(2026, 12, 24, 12, 0, 0, 0, time.UTC)
	tracker := NewTracker()
	tracker.now = func() time.Time { return now }
	tracker.staleAfter = 2 * time.Minute

	ps := events.NewPresenceStoreWithBackend(tracker)

	// Initially stale with source=none.
	f := ps.Freshness()
	if f.Source != events.PresenceSourceNone || !f.Stale || f.Warning == "" {
		t.Fatalf("unexpected initial freshness: %+v", f)
	}

	// Webhook updates flow through tracker and appear identically in PresenceStore.
	tracker.HandleWebhookEvent(WebhookEvent{
		Event:       "participant_joined",
		Room:        WebhookRoom{Name: "mumbo-root"},
		Participant: WebhookParticipant{Identity: "alice", Name: "Alice"},
	}, func(string) string { return "root" })

	if ps.ActiveRoomCount() != 1 {
		t.Fatalf("expected 1 active room in PresenceStore, got %d", ps.ActiveRoomCount())
	}
	room, ok := ps.Room("mumbo-root")
	if !ok || len(room.Participants) != 1 || room.Participants["alice"].DisplayName != "Alice" {
		t.Fatalf("unexpected bridged room snapshot: %+v (ok=%v)", room, ok)
	}
	f = ps.Freshness()
	if f.Source != events.PresenceSourceWebhook || f.Stale || f.LastUpdatedAt == nil {
		t.Fatalf("unexpected webhook freshness: %+v", f)
	}

	// Advance clock past staleAfter.
	now = now.Add(3 * time.Minute)
	f = ps.Freshness()
	if !f.Stale || f.Warning == "" {
		t.Fatalf("expected stale warning after TTL, got %+v", f)
	}

	// LiveKit reconcile refreshes source to livekit_poll and clears staleness.
	tracker.Reconcile(
		[]livekit.RoomSnapshot{{Name: "mumbo-root", NumParticipants: 1}},
		map[string][]livekit.ParticipantSnapshot{
			"mumbo-root": {{Identity: "bob", Name: "Bob", IsMuted: true, JoinedAt: now}},
		},
		func(string) string { return "root" },
	)
	f = ps.Freshness()
	if f.Source != events.PresenceSourceLiveKitPoll || f.Stale {
		t.Fatalf("unexpected poll freshness: %+v", f)
	}
	if tracker.RoomParticipantCount("mumbo-root") != 1 {
		t.Fatalf("expected 1 participant in tracker")
	}
	snap := ps.Snapshot()
	if len(snap) != 1 || len(snap[0].Participants) != 1 {
		t.Fatalf("expected bridged snapshot to match tracker, got %+v", snap)
	}
	if _, exists := snap[0].Participants["bob"]; !exists {
		t.Fatalf("expected bob in bridged snapshot, got %+v", snap[0].Participants)
	}

	// ApplyWebhook via PresenceStore updates the shared tracker.
	ps.ApplyWebhook("participant_joined", "mumbo-root", "carol", "Carol")
	if !tracker.HasParticipant("mumbo-root", "carol") {
		t.Fatal("expected PresenceStore.ApplyWebhook to update canonical Tracker")
	}

	// Move preserves moderation state.
	tracker.SetModerationState("mumbo-root", "bob", ModerationState{
		Muted:                true,
		Deafened:             true,
		WasMutedBeforeDeafen: false,
	})
	tracker.MoveParticipant("mumbo-root", "bob", "mumbo-team", "team")
	if tracker.HasParticipant("mumbo-root", "bob") || !tracker.HasParticipant("mumbo-team", "bob") {
		t.Fatal("expected bob moved from mumbo-root to mumbo-team")
	}
	st, ok := tracker.GetModerationState("mumbo-team", "bob")
	if !ok || !st.Deafened || !st.Muted {
		t.Fatalf("expected moderation state preserved across move, got %+v (ok=%v)", st, ok)
	}

	// Reset via PresenceStore clears tracker and freshness.
	ps.Reset()
	if tracker.RoomParticipantCount("mumbo-root") != 0 || ps.ActiveRoomCount() != 0 {
		t.Fatal("expected Reset to clear canonical tracker")
	}
	if !ps.Freshness().Stale || ps.Freshness().Source != events.PresenceSourceNone {
		t.Fatalf("expected reset freshness, got %+v", ps.Freshness())
	}
}
