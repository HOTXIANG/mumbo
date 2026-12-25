package message

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

func testUUID(n int) string {
	return fmt.Sprintf("00000000-0000-4000-8000-%012d", n)
}

func TestValidateAndSanitizeBody(t *testing.T) {
	cleaned, err := SanitizeAndValidateBody("hello\x00\x07\x1b world\r\nline 2\t!")
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if cleaned != "hello world\nline 2\t!" {
		t.Fatalf("unexpected sanitized body: %q", cleaned)
	}

	// Harmless comparison math must be allowed.
	if _, err := SanitizeAndValidateBody("if a < b && c > d then ok"); err != nil {
		t.Fatalf("expected math comparison to pass, got %v", err)
	}

	// Oversize body -> ErrBodyTooLarge.
	big := strings.Repeat("a", MaxBodyBytes+1)
	if _, err := SanitizeAndValidateBody(big); !errors.Is(err, ErrBodyTooLarge) {
		t.Fatalf("expected ErrBodyTooLarge, got %v", err)
	}

	// Control-char-only or empty body -> ErrInvalidInput.
	for _, bad := range []string{"", "   ", "\x00\x07\x1b", "<b>bold</b>", "<script>alert(1)</script>", "<img src=x onerror=alert(1)>", "<!-- comment -->", "<!DOCTYPE html>", "[x](javascript:alert(1))", "[x](vbscript:msg)", "[x](data:text/html,hi)", string([]byte{0xff, 0xfe})} {
		if _, err := SanitizeAndValidateBody(bad); !errors.Is(err, ErrInvalidInput) {
			t.Fatalf("expected ErrInvalidInput for %q, got %v", bad, err)
		}
	}
}

func TestChannelMessageIdempotencyAndPagination(t *testing.T) {
	s := NewMemoryStore()
	first, dup, err := s.Create(CreateInput{
		ClientMsgID:    strings.ToUpper(testUUID(1)),
		Scope:          ScopeChannel,
		ChannelID:      "root",
		SenderIdentity: "alice",
		Body:           "msg-1",
		Format:         FormatPlain,
	})
	if err != nil || dup {
		t.Fatalf("first create: dup=%v err=%v", dup, err)
	}
	if first.ClientMsgID != testUUID(1) {
		t.Fatalf("expected lowercase UUID, got %q", first.ClientMsgID)
	}

	// Duplicate submission returns original record without adding a row.
	second, dup, err := s.Create(CreateInput{
		ClientMsgID:    testUUID(1),
		Scope:          ScopeChannel,
		ChannelID:      "root",
		SenderIdentity: "alice",
		Body:           "msg-1-retry",
	})
	if err != nil || !dup {
		t.Fatalf("duplicate create: dup=%v err=%v", dup, err)
	}
	if second.ID != first.ID || second.Body != first.Body {
		t.Fatalf("expected identical message, got %+v vs %+v", second, first)
	}

	// Conflicting reuse returns ErrIdempotencyConflict.
	if _, _, err := s.Create(CreateInput{
		ClientMsgID:    testUUID(1),
		Scope:          ScopeChannel,
		ChannelID:      "other",
		SenderIdentity: "alice",
		Body:           "conflict",
	}); !errors.Is(err, ErrIdempotencyConflict) {
		t.Fatalf("expected ErrIdempotencyConflict, got %v", err)
	}

	for i := 2; i <= 5; i++ {
		if _, _, err := s.Create(CreateInput{
			ClientMsgID:    testUUID(i),
			Scope:          ScopeChannel,
			ChannelID:      "root",
			SenderIdentity: "bob",
			Body:           fmt.Sprintf("msg-%d", i),
			Format:         FormatMarkdown,
		}); err != nil {
			t.Fatalf("create %d: %v", i, err)
		}
	}

	page1, err := s.ListChannelMessages("root", ListOptions{Limit: 2})
	if err != nil {
		t.Fatalf("page1: %v", err)
	}
	if !page1.HasMore || len(page1.Messages) != 2 || page1.Messages[0].Body != "msg-5" || page1.Messages[1].Body != "msg-4" {
		t.Fatalf("unexpected page1: %+v", page1)
	}

	page2, err := s.ListChannelMessages("root", ListOptions{Before: page1.NextCursor, Limit: 2})
	if err != nil {
		t.Fatalf("page2: %v", err)
	}
	if !page2.HasMore || len(page2.Messages) != 2 || page2.Messages[0].Body != "msg-3" || page2.Messages[1].Body != "msg-2" {
		t.Fatalf("unexpected page2: %+v", page2)
	}

	page3, err := s.ListChannelMessages("root", ListOptions{Before: page2.NextCursor, Limit: 2})
	if err != nil {
		t.Fatalf("page3: %v", err)
	}
	if page3.HasMore || len(page3.Messages) != 1 || page3.Messages[0].Body != "msg-1" || page3.NextCursor != "" {
		t.Fatalf("unexpected page3: %+v", page3)
	}

	if _, err := s.ListChannelMessages("root", ListOptions{Before: "not-a-cursor"}); !errors.Is(err, ErrInvalidCursor) {
		t.Fatalf("expected ErrInvalidCursor, got %v", err)
	}
	if _, err := s.ListChannelMessages("root", ListOptions{Limit: MaxListLimit + 1}); !errors.Is(err, ErrInvalidInput) {
		t.Fatalf("expected ErrInvalidInput for limit>max, got %v", err)
	}
}

func TestTreeBroadcastAndIdempotency(t *testing.T) {
	s := NewMemoryStore()
	msgs, dup, err := s.CreateTreeBroadcast(TreeBroadcastInput{
		ClientMsgID:      testUUID(100),
		RootChannelID:    "root",
		TargetChannelIDs: []string{"root", "child-a", "child-b", "child-a"},
		SenderIdentity:   "alice",
		Body:             "announcement",
	})
	if err != nil || dup || len(msgs) != 3 {
		t.Fatalf("tree broadcast: len=%d dup=%v err=%v", len(msgs), dup, err)
	}
	msgs2, dup2, err := s.CreateTreeBroadcast(TreeBroadcastInput{
		ClientMsgID:      testUUID(100),
		RootChannelID:    "root",
		TargetChannelIDs: []string{"root", "child-a", "child-b"},
		SenderIdentity:   "alice",
		Body:             "announcement",
	})
	if err != nil || !dup2 || len(msgs2) != 3 || msgs2[0].ID != msgs[0].ID {
		t.Fatalf("tree broadcast retry: len=%d dup=%v err=%v", len(msgs2), dup2, err)
	}

	tooMany := make([]string, MaxTreeBroadcastChannels+1)
	for i := range tooMany {
		tooMany[i] = fmt.Sprintf("ch-%d", i)
	}
	if _, _, err := s.CreateTreeBroadcast(TreeBroadcastInput{
		ClientMsgID:      testUUID(101),
		RootChannelID:    "root",
		TargetChannelIDs: tooMany,
		SenderIdentity:   "alice",
		Body:             "boom",
	}); !errors.Is(err, ErrBodyTooLarge) {
		t.Fatalf("expected ErrBodyTooLarge for oversized tree, got %v", err)
	}
}

func TestDirectMessageIsolation(t *testing.T) {
	s := NewMemoryStore()
	if _, _, err := s.Create(CreateInput{
		ClientMsgID:       testUUID(200),
		Scope:             ScopeDirect,
		SenderIdentity:    "alice",
		RecipientIdentity: "bob",
		Body:              "secret for bob",
	}); err != nil {
		t.Fatalf("alice->bob: %v", err)
	}
	if _, _, err := s.Create(CreateInput{
		ClientMsgID:       testUUID(201),
		Scope:             ScopeDirect,
		SenderIdentity:    "bob",
		RecipientIdentity: "alice",
		Body:              "reply to alice",
	}); err != nil {
		t.Fatalf("bob->alice: %v", err)
	}

	aliceView, err := s.ListDirectMessages("alice", "bob", ListOptions{})
	if err != nil || len(aliceView.Messages) != 2 {
		t.Fatalf("alice view: %+v err=%v", aliceView, err)
	}
	bobView, err := s.ListDirectMessages("bob", "alice", ListOptions{})
	if err != nil || len(bobView.Messages) != 2 {
		t.Fatalf("bob view: %+v err=%v", bobView, err)
	}
	charlieView, err := s.ListDirectMessages("charlie", "alice", ListOptions{})
	if err != nil || len(charlieView.Messages) != 0 {
		t.Fatalf("charlie must not see alice<->bob DMs: %+v err=%v", charlieView, err)
	}
	chView, err := s.ListChannelMessages("root", ListOptions{})
	if err != nil || len(chView.Messages) != 0 {
		t.Fatalf("channel history must not contain DMs: %+v err=%v", chView, err)
	}

	// Cross-scope cursors must be rejected with ErrInvalidCursor.
	dmID := aliceView.Messages[0].ID
	if _, err := s.ListChannelMessages("root", ListOptions{Before: dmID}); !errors.Is(err, ErrInvalidCursor) {
		t.Fatalf("expected ErrInvalidCursor when passing DM id to channel list, got %v", err)
	}
	chMsg, _, err := s.Create(CreateInput{
		ClientMsgID:    testUUID(202),
		Scope:          ScopeChannel,
		ChannelID:      "other-ch",
		SenderIdentity: "alice",
		Body:           "other channel message",
	})
	if err != nil {
		t.Fatalf("create other channel msg: %v", err)
	}
	if _, err := s.ListChannelMessages("root", ListOptions{Before: chMsg.ID}); !errors.Is(err, ErrInvalidCursor) {
		t.Fatalf("expected ErrInvalidCursor when passing other channel id as cursor, got %v", err)
	}
	if _, err := s.ListDirectMessages("alice", "bob", ListOptions{Before: chMsg.ID}); !errors.Is(err, ErrInvalidCursor) {
		t.Fatalf("expected ErrInvalidCursor when passing channel id to DM list, got %v", err)
	}
	if _, err := s.ListDirectMessages("charlie", "alice", ListOptions{Before: dmID}); !errors.Is(err, ErrInvalidCursor) {
		t.Fatalf("expected ErrInvalidCursor when passing alice<->bob DM id to charlie<->alice DM list, got %v", err)
	}
}

func TestReadCursorsAndJSONPersistence0600(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "messages.json")
	s, err := NewJSONFileStore(path)
	if err != nil {
		t.Fatalf("NewJSONFileStore: %v", err)
	}

	m1, _, err := s.Create(CreateInput{ClientMsgID: testUUID(301), Scope: ScopeChannel, ChannelID: "root", SenderIdentity: "alice", Body: "one"})
	if err != nil {
		t.Fatal(err)
	}
	if _, _, err := s.Create(CreateInput{ClientMsgID: testUUID(302), Scope: ScopeChannel, ChannelID: "root", SenderIdentity: "bob", Body: "two"}); err != nil {
		t.Fatal(err)
	}
	if _, _, err := s.Create(CreateInput{ClientMsgID: testUUID(303), Scope: ScopeChannel, ChannelID: "root", SenderIdentity: "bob", Body: "three"}); err != nil {
		t.Fatal(err)
	}

	info, err := os.Stat(path)
	if err != nil {
		t.Fatalf("stat messages file: %v", err)
	}
	if perm := info.Mode().Perm(); perm != 0o600 {
		t.Fatalf("expected 0600 permissions, got %04o", perm)
	}

	cur, err := s.GetReadCursor("alice", "root")
	if err != nil || cur.UnreadCount != 3 || cur.LastReadMessageID != "" {
		t.Fatalf("initial unread cursor: %+v err=%v", cur, err)
	}

	cur, err = s.SetReadCursor("alice", "root", m1.ID)
	if err != nil || cur.UnreadCount != 2 {
		t.Fatalf("updated unread cursor: %+v err=%v", cur, err)
	}

	if _, err := s.SetReadCursor("alice", "root", "nonexistent"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("expected ErrNotFound for unknown cursor message, got %v", err)
	}

	// Reload from disk and verify messages + read cursor survived.
	reloaded, err := NewJSONFileStore(path)
	if err != nil {
		t.Fatalf("reload: %v", err)
	}
	cur2, err := reloaded.GetReadCursor("alice", "root")
	if err != nil || cur2.LastReadMessageID != m1.ID || cur2.UnreadCount != 2 {
		t.Fatalf("reloaded cursor mismatch: %+v err=%v", cur2, err)
	}
	// Idempotency survives reload.
	dupMsg, dup, err := reloaded.Create(CreateInput{ClientMsgID: testUUID(301), Scope: ScopeChannel, ChannelID: "root", SenderIdentity: "alice", Body: "retry"})
	if err != nil || !dup || dupMsg.ID != m1.ID {
		t.Fatalf("reloaded dedup mismatch: dup=%v id=%s err=%v", dup, dupMsg.ID, err)
	}
}

func TestChannelCursorMonotonicListAndDirectReadCursorsPersistence(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "messages.json")
	s, err := NewJSONFileStore(path)
	if err != nil {
		t.Fatalf("NewJSONFileStore: %v", err)
	}
	curTime := time.Date(2026, 12, 25, 10, 0, 0, 0, time.UTC)
	s.now = func() time.Time { return curTime }

	m1, _, err := s.Create(CreateInput{ClientMsgID: testUUID(501), Scope: ScopeChannel, ChannelID: "root", SenderIdentity: "alice", Body: "c1"})
	if err != nil {
		t.Fatal(err)
	}
	m2, _, err := s.Create(CreateInput{ClientMsgID: testUUID(502), Scope: ScopeChannel, ChannelID: "root", SenderIdentity: "bob", Body: "c2"})
	if err != nil {
		t.Fatal(err)
	}

	// Channel monotonic non-regression + LastReadSeq + ListChannelReadCursors ordering.
	cAlice, err := s.SetReadCursor("alice", "root", m2.ID)
	if err != nil || cAlice.LastReadSeq != m2.Seq || cAlice.UnreadCount != 0 {
		t.Fatalf("alice set m2: %+v err=%v", cAlice, err)
	}
	cAliceReg, err := s.SetReadCursor("alice", "root", m1.ID)
	if err != nil || cAliceReg.LastReadMessageID != m2.ID || cAliceReg.LastReadSeq != m2.Seq || cAliceReg.UnreadCount != 0 {
		t.Fatalf("alice cursor regressed: %+v err=%v", cAliceReg, err)
	}
	curTime = curTime.Add(time.Minute)
	if _, err := s.SetReadCursor("bob", "root", m1.ID); err != nil {
		t.Fatal(err)
	}
	if _, err := s.SetReadCursor("charlie", "root", m1.ID); err != nil {
		t.Fatal(err)
	}
	listed, err := s.ListChannelReadCursors("root")
	if err != nil || len(listed) != 3 {
		t.Fatalf("ListChannelReadCursors: len=%d err=%v", len(listed), err)
	}
	// Deterministic order: updated_at DESC, identity ASC -> bob, charlie, alice.
	if listed[0].Identity != "bob" || listed[1].Identity != "charlie" || listed[2].Identity != "alice" {
		t.Fatalf("unexpected cursor order: %+v", listed)
	}

	// Direct messages: incoming-only unread count + monotonic + pair isolation.
	curTime = curTime.Add(time.Minute)
	dm1, _, err := s.Create(CreateInput{ClientMsgID: testUUID(511), Scope: ScopeDirect, SenderIdentity: "alice", RecipientIdentity: "bob", Body: "d1"})
	if err != nil {
		t.Fatal(err)
	}
	dm2, _, err := s.Create(CreateInput{ClientMsgID: testUUID(512), Scope: ScopeDirect, SenderIdentity: "alice", RecipientIdentity: "bob", Body: "d2"})
	if err != nil {
		t.Fatal(err)
	}
	otherDM, _, err := s.Create(CreateInput{ClientMsgID: testUUID(513), Scope: ScopeDirect, SenderIdentity: "charlie", RecipientIdentity: "dave", Body: "other"})
	if err != nil {
		t.Fatal(err)
	}

	// Alice's own sent messages must NOT increment alice's unread count.
	aliceSelf, err := s.GetDirectReadCursor("alice", "bob")
	if err != nil || aliceSelf.UnreadCount != 0 || aliceSelf.LastReadMessageID != "" {
		t.Fatalf("alice initial DM cursor: %+v err=%v", aliceSelf, err)
	}
	// Bob sees 2 incoming unread messages from alice.
	bobSelf, err := s.GetDirectReadCursor("bob", "alice")
	if err != nil || bobSelf.UnreadCount != 2 {
		t.Fatalf("bob initial DM cursor: %+v err=%v", bobSelf, err)
	}

	// Reject channel msg ID and third-party DM msg ID.
	if _, _, err := s.SetDirectReadCursor("bob", "alice", m1.ID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("expected ErrNotFound for channel msg ID in DM cursor, got %v", err)
	}
	if _, _, err := s.SetDirectReadCursor("bob", "alice", otherDM.ID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("expected ErrNotFound for cross-pair DM msg ID, got %v", err)
	}

	// Advance bob to dm2, then verify dm1 does NOT regress and returns advanced=false.
	cur, adv, err := s.SetDirectReadCursor("bob", "alice", dm2.ID)
	if err != nil || !adv || cur.LastReadSeq != dm2.Seq || cur.UnreadCount != 0 {
		t.Fatalf("bob set dm2: cur=%+v adv=%v err=%v", cur, adv, err)
	}
	cur, adv, err = s.SetDirectReadCursor("bob", "alice", dm2.ID)
	if err != nil || adv || cur.LastReadMessageID != dm2.ID {
		t.Fatalf("bob re-set dm2 should not advance: cur=%+v adv=%v err=%v", cur, adv, err)
	}
	cur, adv, err = s.SetDirectReadCursor("bob", "alice", dm1.ID)
	if err != nil || adv || cur.LastReadMessageID != dm2.ID || cur.LastReadSeq != dm2.Seq || cur.UnreadCount != 0 {
		t.Fatalf("bob cursor regressed: cur=%+v adv=%v err=%v", cur, adv, err)
	}

	// JSON persistence round-trip preserves 0600 mode and DM read cursor.
	info, err := os.Stat(path)
	if err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("expected 0600 permissions, got info=%v err=%v", info, err)
	}
	reloaded, err := NewJSONFileStore(path)
	if err != nil {
		t.Fatalf("reload: %v", err)
	}
	bobReloaded, err := reloaded.GetDirectReadCursor("bob", "alice")
	if err != nil || bobReloaded.LastReadMessageID != dm2.ID || bobReloaded.LastReadSeq != dm2.Seq || bobReloaded.UnreadCount != 0 {
		t.Fatalf("reloaded DM cursor mismatch: %+v err=%v", bobReloaded, err)
	}
}

func TestConcurrentIdempotency(t *testing.T) {
	s := NewMemoryStore()
	const workers = 16
	ids := make([]string, workers)
	dups := make([]bool, workers)
	var wg sync.WaitGroup
	for i := range workers {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			msg, dup, err := s.Create(CreateInput{
				ClientMsgID:    testUUID(400),
				Scope:          ScopeChannel,
				ChannelID:      "root",
				SenderIdentity: "alice",
				Body:           "concurrent",
			})
			if err != nil {
				t.Errorf("worker %d failed: %v", idx, err)
				return
			}
			ids[idx] = msg.ID
			dups[idx] = dup
		}(i)
	}
	wg.Wait()

	nonDupCount := 0
	for i := range workers {
		if ids[i] != ids[0] {
			t.Fatalf("expected all workers to receive same message ID, got %q vs %q", ids[i], ids[0])
		}
		if !dups[i] {
			nonDupCount++
		}
	}
	if nonDupCount != 1 {
		t.Fatalf("expected exactly 1 non-duplicate create, got %d", nonDupCount)
	}
}
