package events

import (
	"fmt"
	"sync"
	"testing"
)

func TestLogRingBufferWrapAndFilter(t *testing.T) {
	log := NewLog(4)
	log.Record("a", "one", map[string]any{"n": 1})
	log.Record("b", "two", map[string]any{"n": 2})
	log.Record("a", "three", map[string]any{"n": 3})
	log.Record("b", "four", map[string]any{"n": 4})
	log.Record("a", "five", map[string]any{"n": 5})

	all := log.List("", 10)
	if len(all) != 4 {
		t.Fatalf("expected 4 events after wrap, got %d", len(all))
	}
	if log.Len() != 4 || log.TotalRecorded() != 5 {
		t.Fatalf("expected len=4 total=5, got len=%d total=%d", log.Len(), log.TotalRecorded())
	}
	if all[0].Summary != "two" || all[3].Summary != "five" {
		t.Fatalf("unexpected ring order: %+v", all)
	}

	filtered := log.List("a", 1)
	if len(filtered) != 1 || filtered[0].Summary != "five" {
		t.Fatalf("unexpected filtered events: %+v", filtered)
	}

	log.Record("mcp_tool_call", "list_channels", map[string]any{"is_error": false})
	log.Record("mcp_tool_call", "broken", map[string]any{"is_error": true})
	if calls, errs := log.MCPToolCounts(); calls != 2 || errs != 1 {
		t.Fatalf("expected mcp calls=2 errors=1, got calls=%d errors=%d", calls, errs)
	}

	log.Reset()
	if got := log.List("", 10); len(got) != 0 || log.TotalRecorded() != 0 || log.Len() != 0 {
		t.Fatalf("expected empty log after reset, got len=%d total=%d", len(got), log.TotalRecorded())
	}
	if calls, errs := log.MCPToolCounts(); calls != 0 || errs != 0 {
		t.Fatalf("expected zero mcp counts after reset, got calls=%d errors=%d", calls, errs)
	}
}

func TestLogAndPresenceConcurrency(t *testing.T) {
	log := NewLog(32)
	presence := NewPresenceStore()

	var wg sync.WaitGroup
	for i := range 16 {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			id := fmt.Sprintf("user-%d", idx)
			log.Record("webhook", id, map[string]any{"idx": idx})
			presence.ApplyWebhook("participant_joined", "mumbo-root", id, "User "+id)
			_ = log.List("", 5)
			_ = presence.Snapshot()
		}(i)
	}
	wg.Wait()

	room, ok := presence.Room("mumbo-root")
	if !ok {
		t.Fatalf("expected mumbo-root to be active")
	}
	if len(room.Participants) != 16 {
		t.Fatalf("expected 16 participants, got %d", len(room.Participants))
	}
}

func TestPresenceLifecycle(t *testing.T) {
	p := NewPresenceStore()
	p.ApplyWebhook("room_started", "mumbo-general", "", "")
	if p.ActiveRoomCount() != 1 {
		t.Fatalf("expected 1 active room, got %d", p.ActiveRoomCount())
	}

	p.ApplyWebhook("participant_joined", "mumbo-general", "alice", "")
	room, ok := p.Room("mumbo-general")
	if !ok || room.Participants["alice"].DisplayName != "alice" {
		t.Fatalf("expected alice with fallback display name, got %+v", room)
	}

	p.ApplyWebhook("participant_joined", "mumbo-general", "bob", "Bob")
	p.ApplyWebhook("participant_left", "mumbo-general", "alice", "")
	room, _ = p.Room("mumbo-general")
	if len(room.Participants) != 1 || room.Participants["bob"].DisplayName != "Bob" {
		t.Fatalf("unexpected participants after leave: %+v", room.Participants)
	}
	if p.ParticipantCount() != 1 {
		t.Fatalf("expected 1 total participant, got %d", p.ParticipantCount())
	}

	p.ApplyWebhook("room_finished", "mumbo-general", "", "")
	if p.ActiveRoomCount() != 0 {
		t.Fatalf("expected 0 active rooms after finish, got %d", p.ActiveRoomCount())
	}

	p.ApplyWebhook("participant_joined", "mumbo-root", "carol", "Carol")
	p.Reset()
	if p.ActiveRoomCount() != 0 {
		t.Fatalf("expected 0 active rooms after reset, got %d", p.ActiveRoomCount())
	}
}
