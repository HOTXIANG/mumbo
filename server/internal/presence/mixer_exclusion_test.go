package presence

import (
	"testing"

	"github.com/mumbo-org/mumbo/server/internal/livekit"
)

func TestTrackerIgnoresMixerWebhooksReconcileAndMoves(t *testing.T) {
	tr := NewTracker()
	var changes []ChangeEvent
	tr.AddChangeListener(func(ev ChangeEvent) { changes = append(changes, ev) })
	var hookCalls int
	tr.SetTempChannelHook(func(string, string, int) { hookCalls++ })
	resolve := func(string) string { return "ch-1" }

	for _, ev := range []string{"participant_joined", "track_published", "track_unpublished", "participant_left", "participant_connection_aborted"} {
		tr.HandleWebhookEvent(WebhookEvent{Event: ev, Room: WebhookRoom{Name: "mumbo-ch-1"}, Participant: WebhookParticipant{Identity: " Mumbo-Mixer "}}, resolve)
	}
	if len(changes) != 0 || hookCalls != 0 || tr.RoomParticipantCount("mumbo-ch-1") != 0 || len(tr.ListParticipants()) != 0 {
		t.Fatalf("mixer webhooks mutated presence: changes=%d hook=%d", len(changes), hookCalls)
	}

	tr.ReconcileRoom("mumbo-ch-1", []livekit.ParticipantSnapshot{{Identity: livekit.MixerIdentity}, {Identity: "alice"}}, resolve)
	if tr.RoomParticipantCount("mumbo-ch-1") != 1 || tr.HasParticipant("mumbo-ch-1", livekit.MixerIdentity) {
		t.Fatal("reconcile must skip the mixer")
	}
	snap, ok := tr.RoomSnapshot("mumbo-ch-1")
	if !ok || len(snap.Participants) != 1 {
		t.Fatalf("RoomSnapshot = %+v", snap)
	}
	for _, p := range tr.ListParticipants() {
		if livekit.IsMixerIdentity(p.Identity) {
			t.Fatal("ListParticipants leaked mixer")
		}
	}

	// A room holding only the mixer is empty for the temp-channel reaper.
	tr.ReconcileRoom("mumbo-ch-2", []livekit.ParticipantSnapshot{{Identity: livekit.MixerIdentity}}, func(string) string { return "ch-2" })
	if tr.RoomParticipantCount("mumbo-ch-2") != 0 {
		t.Fatal("mixer-only room must count as empty")
	}

	tr.MoveParticipant("mumbo-ch-1", livekit.MixerIdentity, "mumbo-ch-2", "ch-2")
	if tr.HasParticipant("mumbo-ch-2", livekit.MixerIdentity) {
		t.Fatal("mixer must never be moved into presence")
	}
	// Room lifecycle webhooks still apply.
	tr.HandleWebhookEvent(WebhookEvent{Event: "room_finished", Room: WebhookRoom{Name: "mumbo-ch-1"}}, resolve)
	if tr.RoomParticipantCount("mumbo-ch-1") != 0 {
		t.Fatal("room_finished must clear the room")
	}
}
