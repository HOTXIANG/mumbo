package presence

import (
	"testing"
	"time"

	"github.com/HOTXIANG/mumbo/server/internal/livekit"
)

func resolveSample(roomName string) string {
	switch roomName {
	case "mumbo-root":
		return "root"
	case "mumbo-alpha":
		return "alpha"
	default:
		return ""
	}
}

func TestTrackerEmptyNeverNil(t *testing.T) {
	tr := NewTracker()
	list := tr.ListParticipants()
	if list == nil || len(list) != 0 {
		t.Fatalf("expected empty non-nil slice, got %#v", list)
	}
}

func TestTrackerWebhookLifecycleAndSorting(t *testing.T) {
	tr := NewTracker()
	t1 := time.Date(2026, 12, 24, 12, 0, 0, 0, time.UTC)

	tr.HandleWebhookEvent(WebhookEvent{
		Event: "room_started",
		Room:  WebhookRoom{Name: "mumbo-root"},
	}, resolveSample)

	tr.HandleWebhookEvent(WebhookEvent{
		Event: "participant_joined",
		Room:  WebhookRoom{Name: "mumbo-root"},
		Participant: WebhookParticipant{
			Identity: "charlie-id",
			Name:     "bob",
			JoinedAt: t1,
		},
	}, resolveSample)

	tr.HandleWebhookEvent(WebhookEvent{
		Event: "participant_joined",
		Room:  WebhookRoom{Name: "mumbo-root"},
		Participant: WebhookParticipant{
			Identity: "alice-id",
			Name:     "Bob",
			JoinedAt: t1,
		},
	}, resolveSample)

	tr.HandleWebhookEvent(WebhookEvent{
		Event: "participant_joined",
		Room:  WebhookRoom{Name: "mumbo-alpha"},
		Participant: WebhookParticipant{
			Identity: "zoe",
			Name:     "Zoe",
			JoinedAt: t1,
		},
	}, resolveSample)

	// Publish muted audio track for alice-id.
	tr.HandleWebhookEvent(WebhookEvent{
		Event: "track_published",
		Room:  WebhookRoom{Name: "mumbo-root"},
		Participant: WebhookParticipant{
			Identity: "alice-id",
		},
		Track: WebhookTrack{Type: "AUDIO", Muted: true},
	}, resolveSample)

	// Video track should not change audio mute state.
	tr.HandleWebhookEvent(WebhookEvent{
		Event: "track_published",
		Room:  WebhookRoom{Name: "mumbo-root"},
		Participant: WebhookParticipant{
			Identity: "charlie-id",
		},
		Track: WebhookTrack{Type: "VIDEO", Muted: true},
	}, resolveSample)

	list := tr.ListParticipants()
	if len(list) != 3 {
		t.Fatalf("expected 3 participants, got %d", len(list))
	}
	// Expected sort order: (channel_id, lower(display_name), identity)
	// alpha/Zoe/zoe, root/Bob/alice-id, root/bob/charlie-id
	if list[0].ChannelID != "alpha" || list[0].Identity != "zoe" {
		t.Fatalf("unexpected list[0]: %+v", list[0])
	}
	if list[1].ChannelID != "root" || list[1].Identity != "alice-id" || !list[1].IsMuted {
		t.Fatalf("unexpected list[1]: %+v", list[1])
	}
	if list[2].ChannelID != "root" || list[2].Identity != "charlie-id" || list[2].IsMuted {
		t.Fatalf("unexpected list[2]: %+v", list[2])
	}

	// Unpublishing audio track marks participant muted.
	tr.HandleWebhookEvent(WebhookEvent{
		Event:       "track_unpublished",
		Room:        WebhookRoom{Name: "mumbo-root"},
		Participant: WebhookParticipant{Identity: "charlie-id"},
		Track:       WebhookTrack{Type: "AUDIO"},
	}, resolveSample)
	if !tr.ListParticipants()[2].IsMuted {
		t.Fatalf("expected charlie-id to be muted after audio track_unpublished")
	}

	if got := tr.RoomParticipantCount("mumbo-root"); got != 2 {
		t.Fatalf("expected 2 in mumbo-root, got %d", got)
	}
	if !tr.HasParticipant("mumbo-root", "alice-id") {
		t.Fatalf("expected alice-id in mumbo-root")
	}

	// Participant left removes them.
	tr.HandleWebhookEvent(WebhookEvent{
		Event:       "participant_left",
		Room:        WebhookRoom{Name: "mumbo-root"},
		Participant: WebhookParticipant{Identity: "alice-id"},
	}, resolveSample)
	if got := tr.RoomParticipantCount("mumbo-root"); got != 1 {
		t.Fatalf("expected 1 in mumbo-root after leave, got %d", got)
	}

	// room_finished clears the room.
	tr.HandleWebhookEvent(WebhookEvent{
		Event: "room_finished",
		Room:  WebhookRoom{Name: "mumbo-root"},
	}, resolveSample)
	if got := tr.RoomParticipantCount("mumbo-root"); got != 0 {
		t.Fatalf("expected 0 in mumbo-root after room_finished, got %d", got)
	}

	// RemoveRoom clears remaining room.
	tr.RemoveRoom("mumbo-alpha")
	if got := len(tr.ListParticipants()); got != 0 {
		t.Fatalf("expected 0 participants total, got %d", got)
	}
}

func TestTrackerReconcileAndParseWebhookEvent(t *testing.T) {
	tr := NewTracker()
	tr.HandleWebhookEvent(WebhookEvent{
		Event: "participant_joined",
		Room:  WebhookRoom{Name: "mumbo-root"},
		Participant: WebhookParticipant{
			Identity: "stale-user",
			Name:     "Stale",
		},
	}, resolveSample)

	joined := time.Date(2026, 12, 24, 15, 30, 0, 0, time.UTC)
	tr.Reconcile(
		[]livekit.RoomSnapshot{{Name: "mumbo-alpha", NumParticipants: 1}},
		map[string][]livekit.ParticipantSnapshot{
			"mumbo-alpha": {
				{
					Identity: "fresh",
					Name:     "Fresh",
					RoomName: "mumbo-alpha",
					IsMuted:  true,
					JoinedAt: joined,
				},
			},
		},
		resolveSample,
	)

	list := tr.ListParticipants()
	if len(list) != 1 || list[0].Identity != "fresh" || list[0].ChannelID != "alpha" || !list[0].IsMuted {
		t.Fatalf("unexpected reconciled participants: %+v", list)
	}

	// Verify camelCase protojson webhook parsing.
	ev, err := ParseWebhookEvent([]byte(`{
		"event": "participant_joined",
		"room": {"name": "mumbo-root"},
		"participant": {
			"identity": "alice",
			"name": "Alice",
			"joinedAt": "1766577600"
		},
		"track": {
			"type": "AUDIO",
			"muted": true
		}
	}`))
	if err != nil {
		t.Fatalf("ParseWebhookEvent: %v", err)
	}
	if ev.Event != "participant_joined" || ev.Room.Name != "mumbo-root" || ev.Participant.Identity != "alice" {
		t.Fatalf("unexpected parsed event: %+v", ev)
	}
	if ev.Participant.JoinedAt.UTC().Unix() != 1766577600 {
		t.Fatalf("unexpected joinedAt: %v", ev.Participant.JoinedAt)
	}
	if !ev.Track.Muted || !isAudioTrack(ev.Track) {
		t.Fatalf("unexpected track: %+v", ev.Track)
	}
}
