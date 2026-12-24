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

func TestParseWebhookEventEgressAndIngress(t *testing.T) {
	egressPayload := []byte(`{
		"event": "egress_started",
		"egressInfo": {
			"egressId": "EG_abc123",
			"roomName": "mumbo-room-1",
			"status": "EGRESS_ACTIVE",
			"error": ""
		}
	}`)
	ev, err := ParseWebhookEvent(egressPayload)
	if err != nil {
		t.Fatalf("ParseWebhookEvent egress failed: %v", err)
	}
	if ev.Event != "egress_started" || ev.Room.Name != "mumbo-room-1" || ev.Egress == nil {
		t.Fatalf("unexpected egress webhook event: %+v", ev)
	}
	if ev.Egress.EgressID != "EG_abc123" || ev.Egress.RoomName != "mumbo-room-1" || ev.Egress.Status != "EGRESS_ACTIVE" {
		t.Fatalf("unexpected egress info: %+v", ev.Egress)
	}

	ingressPayload := []byte(`{
		"event": "ingress_state_changed",
		"ingress_info": {
			"ingress_id": "IN_xyz789",
			"name": "Radio",
			"stream_key": "sk-secret-must-not-be-parsed",
			"room_name": "mumbo-radio",
			"input_type": "RTMP_INPUT",
			"participant_identity": "dj-bot",
			"state": {
				"status": "ENDPOINT_PUBLISHING",
				"error": ""
			}
		}
	}`)
	iev, err := ParseWebhookEvent(ingressPayload)
	if err != nil {
		t.Fatalf("ParseWebhookEvent ingress failed: %v", err)
	}
	if iev.Event != "ingress_state_changed" || iev.Room.Name != "mumbo-radio" || iev.Ingress == nil {
		t.Fatalf("unexpected ingress webhook event: %+v", iev)
	}
	if iev.Ingress.IngressID != "IN_xyz789" || iev.Ingress.InputType != "RTMP_INPUT" || iev.Ingress.Status != "ENDPOINT_PUBLISHING" {
		t.Fatalf("unexpected ingress info: %+v", iev.Ingress)
	}

	// Ensure tracker ignores media-extension events without altering participant state.
	tr := NewTracker()
	tr.HandleWebhookEvent(ev, resolveSample)
	tr.HandleWebhookEvent(iev, resolveSample)
	if got := tr.ListParticipants(); len(got) != 0 {
		t.Fatalf("expected egress/ingress webhooks not to create participants, got %+v", got)
	}
}

func TestTrackerModerationMatrixReconnectAndChangeEvents(t *testing.T) {
	tr := NewTracker()
	var events []ChangeEvent
	unsub := tr.AddChangeListener(func(ev ChangeEvent) {
		events = append(events, ev)
	})
	defer unsub()

	tr.HandleWebhookEvent(WebhookEvent{
		Event:       "participant_joined",
		Room:        WebhookRoom{Name: "mumbo-root"},
		Participant: WebhookParticipant{Identity: "alice", Name: "Alice"},
	}, resolveSample)

	// 1. unmuted -> deafen -> undeafen (restores unmuted)
	tr.SetModerationState("mumbo-root", "alice", ModerationState{Muted: false, Deafened: true, WasMutedBeforeDeafen: false})
	p := tr.ListParticipants()[0]
	if !p.ServerDeafened || !p.ServerMuted || !p.IsMuted {
		t.Fatalf("deafen invariant violated: %+v", p)
	}
	if len(events) == 0 || events[len(events)-1].Action != "participant_deafened" {
		t.Fatalf("expected participant_deafened event, got %+v", events)
	}

	tr.SetModerationState("mumbo-root", "alice", ModerationState{Muted: false, Deafened: false, WasMutedBeforeDeafen: false})
	p = tr.ListParticipants()[0]
	if p.ServerDeafened || p.ServerMuted || p.IsMuted {
		t.Fatalf("expected undeafen to restore unmuted, got %+v", p)
	}
	if events[len(events)-1].Action != "participant_undeafened" {
		t.Fatalf("expected participant_undeafened event, got %+v", events[len(events)-1].Action)
	}

	// 2. muted -> deafen -> undeafen (restores muted) and deafen on already-muted MUST emit SSE event
	tr.SetModerationState("mumbo-root", "alice", ModerationState{Muted: true})
	events = nil
	tr.SetModerationState("mumbo-root", "alice", ModerationState{Muted: true, Deafened: true, WasMutedBeforeDeafen: true})
	if len(events) != 1 || events[0].Action != "participant_deafened" {
		t.Fatalf("expected participant_deafened event on already-muted user, got %+v", events)
	}
	events = nil
	tr.SetModerationState("mumbo-root", "alice", ModerationState{Muted: true, Deafened: false, WasMutedBeforeDeafen: false})
	p = tr.ListParticipants()[0]
	if p.ServerDeafened || !p.ServerMuted || !p.IsMuted {
		t.Fatalf("expected undeafen to restore muted, got %+v", p)
	}
	if len(events) != 1 || events[0].Action != "participant_undeafened" {
		t.Fatalf("expected participant_undeafened event when restoring mute, got %+v", events)
	}

	// 3. Reconnect retention: active moderation survives participant_left, participant_connection_aborted,
	// room_finished, RemoveParticipant, and Reconcile absence.
	tr.SetModerationState("mumbo-root", "alice", ModerationState{Muted: true, Deafened: true, WasMutedBeforeDeafen: true})
	tr.HandleWebhookEvent(WebhookEvent{
		Event:       "participant_left",
		Room:        WebhookRoom{Name: "mumbo-root"},
		Participant: WebhookParticipant{Identity: "alice"},
	}, resolveSample)
	if st, ok := tr.GetModerationState("mumbo-root", "alice"); !ok || !st.Deafened || !st.Muted {
		t.Fatalf("expected moderation retained after participant_left, got %+v (ok=%v)", st, ok)
	}

	tr.HandleWebhookEvent(WebhookEvent{
		Event: "room_finished",
		Room:  WebhookRoom{Name: "mumbo-root"},
	}, resolveSample)
	if st, ok := tr.GetModerationState("mumbo-root", "alice"); !ok || !st.Deafened || !st.Muted {
		t.Fatalf("expected moderation retained after room_finished, got %+v (ok=%v)", st, ok)
	}

	tr.Reconcile(nil, nil, resolveSample)
	if st, ok := tr.GetModerationState("mumbo-root", "alice"); !ok || !st.Deafened || !st.Muted {
		t.Fatalf("expected moderation retained across Reconcile absence, got %+v (ok=%v)", st, ok)
	}

	// Rejoin + unmuted track_published webhook cannot clear server moderation flags.
	tr.HandleWebhookEvent(WebhookEvent{
		Event:       "participant_joined",
		Room:        WebhookRoom{Name: "mumbo-root"},
		Participant: WebhookParticipant{Identity: "alice", Name: "Alice"},
	}, resolveSample)
	tr.HandleWebhookEvent(WebhookEvent{
		Event:       "track_published",
		Room:        WebhookRoom{Name: "mumbo-root"},
		Participant: WebhookParticipant{Identity: "alice"},
		Track:       WebhookTrack{Type: "AUDIO", Muted: false},
	}, resolveSample)
	p = tr.ListParticipants()[0]
	if !p.ServerDeafened || !p.ServerMuted || !p.IsMuted {
		t.Fatalf("expected moderation flags re-applied after rejoin and unmuted track_published, got %+v", p)
	}

	// RemoveParticipant (kick) retains active moderation too.
	tr.RemoveParticipant("mumbo-root", "alice")
	if st, ok := tr.GetModerationState("mumbo-root", "alice"); !ok || !st.Deafened || !st.Muted {
		t.Fatalf("expected moderation retained after RemoveParticipant, got %+v (ok=%v)", st, ok)
	}

	// Explicit clear removes the stored moderation entry.
	tr.SetModerationState("mumbo-root", "alice", ModerationState{})
	if _, ok := tr.GetModerationState("mumbo-root", "alice"); ok {
		t.Fatal("expected cleared moderation state to be deleted")
	}
}

func TestTempChannelHookTransitions(t *testing.T) {
	tr := NewTracker()
	type note struct {
		room  string
		chID  string
		count int
	}
	var notes []note
	tr.SetTempChannelHook(func(roomName, channelID string, count int) {
		notes = append(notes, note{room: roomName, chID: channelID, count: count})
	})

	resolveTemp := func(roomName string) string {
		switch roomName {
		case "mumbo-temp":
			return "temp"
		case "mumbo-other":
			return "other"
		default:
			return ""
		}
	}

	// Join -> count 1.
	tr.HandleWebhookEvent(WebhookEvent{
		Event:       "participant_joined",
		Room:        WebhookRoom{Name: "mumbo-temp"},
		Participant: WebhookParticipant{Identity: "alice", Name: "Alice"},
	}, resolveTemp)

	// Move alice from mumbo-temp to mumbo-other -> emits both from(0) and to(1).
	tr.MoveParticipant("mumbo-temp", "alice", "mumbo-other", "other")

	// Second user joins via track_published -> count 2.
	tr.HandleWebhookEvent(WebhookEvent{
		Event:       "track_published",
		Room:        WebhookRoom{Name: "mumbo-other"},
		Participant: WebhookParticipant{Identity: "bob", Name: "Bob"},
		Track:       WebhookTrack{Type: "AUDIO", Muted: false},
	}, resolveTemp)

	// Remove alice -> count 1; leave bob -> count 0.
	tr.RemoveParticipant("mumbo-other", "alice")
	tr.HandleWebhookEvent(WebhookEvent{
		Event:       "participant_left",
		Room:        WebhookRoom{Name: "mumbo-other"},
		Participant: WebhookParticipant{Identity: "bob"},
	}, resolveTemp)

	want := []note{
		{room: "mumbo-temp", chID: "temp", count: 1},
		{room: "mumbo-temp", chID: "", count: 0},
		{room: "mumbo-other", chID: "other", count: 1},
		{room: "mumbo-other", chID: "other", count: 2},
		{room: "mumbo-other", chID: "other", count: 1},
		{room: "mumbo-other", chID: "other", count: 0},
	}
	if len(notes) != len(want) {
		t.Fatalf("expected %d notifications, got %d: %+v", len(want), len(notes), notes)
	}
	for i := range want {
		if notes[i] != want[i] {
			t.Fatalf("note[%d]: want %+v, got %+v", i, want[i], notes[i])
		}
	}

	// Clearing hook stops further notifications.
	notes = nil
	tr.SetTempChannelHook(nil)
	tr.HandleWebhookEvent(WebhookEvent{
		Event:       "participant_joined",
		Room:        WebhookRoom{Name: "mumbo-temp"},
		Participant: WebhookParticipant{Identity: "carol"},
	}, resolveSample)
	if len(notes) != 0 {
		t.Fatalf("expected no notifications after clearing hook, got %+v", notes)
	}
}
