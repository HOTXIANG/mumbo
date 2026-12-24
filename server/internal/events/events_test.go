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

func TestLogRecursiveRedaction(t *testing.T) {
	const fakeJWT = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhbGljZSJ9.signature_part_123"
	log := NewLog(16)

	recorded := log.Record("test", "auth failed for "+fakeJWT, map[string]any{
		"ok":                 true,
		"api_key":            "plain-api-key",
		"livekit_api_secret": "plain-secret",
		"password_hash":      "hashed-pw",
		"Authorization":      "Bearer raw-bearer-value",
		"Set-Cookie":         "mumbo_admin_session=abc",
		"jwt_claim":          fakeJWT,
		"free_text":          "header Bearer another-secret-val and token " + fakeJWT,
		"nested_map": map[string]any{
			"token":    "nested-token",
			"safe_msg": "contains " + fakeJWT,
			"slice": []any{
				map[string]any{
					"cookie": "sid=123",
					"note":   "ok",
				},
				fakeJWT,
			},
		},
		"struct_val": struct {
			Secret string `json:"secret"`
			Label  string `json:"label"`
		}{
			Secret: "struct-secret",
			Label:  "visible",
		},
	})

	if recorded.Summary != "auth failed for "+RedactedValue {
		t.Fatalf("expected redacted summary, got %q", recorded.Summary)
	}
	for _, key := range []string{"api_key", "livekit_api_secret", "password_hash", "Authorization", "Set-Cookie", "jwt_claim"} {
		if recorded.Data[key] != RedactedValue {
			t.Fatalf("expected %q to be redacted, got %#v", key, recorded.Data[key])
		}
	}
	if recorded.Data["ok"] != true {
		t.Fatalf("expected safe boolean to be preserved, got %#v", recorded.Data["ok"])
	}
	freeText, _ := recorded.Data["free_text"].(string)
	if freeText != "header Bearer "+RedactedValue+" and token "+RedactedValue {
		t.Fatalf("unexpected redacted free_text: %q", freeText)
	}

	nested := recorded.Data["nested_map"].(map[string]any)
	if nested["token"] != RedactedValue {
		t.Fatalf("expected nested token redacted, got %#v", nested["token"])
	}
	if nested["safe_msg"] != "contains "+RedactedValue {
		t.Fatalf("expected nested JWT redacted, got %#v", nested["safe_msg"])
	}
	sl := nested["slice"].([]any)
	inner := sl[0].(map[string]any)
	if inner["cookie"] != RedactedValue || inner["note"] != "ok" {
		t.Fatalf("unexpected nested slice map: %#v", inner)
	}
	if sl[1] != RedactedValue {
		t.Fatalf("expected JWT in slice redacted, got %#v", sl[1])
	}
	st := recorded.Data["struct_val"].(map[string]any)
	if st["secret"] != RedactedValue || st["label"] != "visible" {
		t.Fatalf("unexpected redacted struct: %#v", st)
	}

	// Mutating returned event must not corrupt stored ring buffer.
	nested["safe_msg"] = "mutated"
	listed := log.List("test", 1)
	if len(listed) != 1 {
		t.Fatalf("expected 1 stored event, got %d", len(listed))
	}
	storedNested := listed[0].Data["nested_map"].(map[string]any)
	if storedNested["safe_msg"] != "contains "+RedactedValue {
		t.Fatalf("stored event was mutated via returned copy: %#v", storedNested["safe_msg"])
	}
}

func TestLogReplayBackpressureAndFilter(t *testing.T) {
	log := NewLog(4)
	log.Record("a", "one", nil)
	log.Record("b", "two", nil)
	log.Record("a", "three", nil)

	replayed, gap, sub := log.SubscribeWithReplay(1, 2, []string{"a"})
	defer sub.Close()
	if gap {
		t.Fatal("expected no replay gap for afterID=1")
	}
	if len(replayed) != 1 || replayed[0].Summary != "three" {
		t.Fatalf("unexpected replayed events: %+v", replayed)
	}

	// Emit more than subscriber buffer (2) without reading; Record must never block.
	log.Record("b", "ignored", nil)
	log.Record("a", "four", nil)
	log.Record("a", "five", nil)
	log.Record("a", "six", nil)

	if dropped := sub.TakeDropped(); dropped == 0 {
		t.Fatal("expected slow subscriber drops to be counted")
	}
	if got := sub.TakeDropped(); got != 0 {
		t.Fatalf("expected TakeDropped to reset counter, got %d", got)
	}

	// Only latest 2 matching events should remain in channel.
	e1 := <-sub.Events
	e2 := <-sub.Events
	if e1.Summary != "five" || e2.Summary != "six" {
		t.Fatalf("expected drop-oldest to retain five and six, got %q and %q", e1.Summary, e2.Summary)
	}

	// Gap detection after ring eviction.
	replayedGap, hasGap, sub2 := log.SubscribeWithReplay(1, 4, nil)
	defer sub2.Close()
	if !hasGap {
		t.Fatal("expected replay gap after ring eviction")
	}
	if len(replayedGap) != 4 || replayedGap[0].ID != 4 || replayedGap[0].Summary != "ignored" || replayedGap[3].Summary != "six" {
		t.Fatalf("unexpected replayed events after eviction: %+v", replayedGap)
	}
}

func TestLogSubscribeCloseConcurrency(t *testing.T) {
	log := NewLog(32)
	var wg sync.WaitGroup
	for i := range 8 {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			sub := log.Subscribe(2, nil)
			for j := range 50 {
				log.Record("evt", fmt.Sprintf("%d-%d", idx, j), map[string]any{"secret": "never"})
			}
			sub.Close()
			sub.Close() // idempotent
		}(i)
	}
	wg.Wait()
}

func TestLogRedactsPassphraseInviteAndOpaquePrefixes(t *testing.T) {
	const (
		rawAccess  = "mbs_abcdefghijklmnopqrstuvwxyz0123456789"
		rawRefresh = "mbr_ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
		rawInvite  = "mbi_1234567890abcdefghijklmnopqrstuvwxyz"
	)
	log := NewLog(16)
	ev := log.Record("auth", "leak "+rawAccess+" "+rawRefresh+" "+rawInvite, map[string]any{
		"passphrase":    "super-secret-passphrase",
		"invite_code":   rawInvite,
		"invite_secret": "another-secret",
		"refresh_token": rawRefresh,
		"code_hash":     "abcdef0123456789",
		"note":          "raw " + rawAccess + " and " + rawRefresh + " and " + rawInvite,
		"user_id":       "usr_0123456789abcdef",
		"family_id":     "fam_0123456789abcdef",
		"invite_id":     "inv_0123456789abcdef",
	})

	for _, secret := range []string{rawAccess, rawRefresh, rawInvite, "super-secret-passphrase", "another-secret", "abcdef0123456789"} {
		if contains := (ev.Summary == secret); contains {
			t.Fatalf("unexpected raw summary: %q", ev.Summary)
		}
		if note, _ := ev.Data["note"].(string); note != "raw "+RedactedValue+" and "+RedactedValue+" and "+RedactedValue {
			t.Fatalf("expected opaque prefixes redacted in note, got %q", note)
		}
	}
	for _, key := range []string{"passphrase", "invite_code", "invite_secret", "refresh_token", "code_hash"} {
		if ev.Data[key] != RedactedValue {
			t.Fatalf("expected %q to be redacted, got %#v", key, ev.Data[key])
		}
	}
	// Non-secret identifiers must remain readable for diagnostics.
	if ev.Data["user_id"] != "usr_0123456789abcdef" || ev.Data["family_id"] != "fam_0123456789abcdef" || ev.Data["invite_id"] != "inv_0123456789abcdef" {
		t.Fatalf("expected safe IDs preserved, got %+v", ev.Data)
	}
}
