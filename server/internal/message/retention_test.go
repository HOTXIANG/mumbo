package message

import (
	"path/filepath"
	"testing"
	"time"
)

func TestMemoryAndJSONStorePruneExpiredPreservesCursorUnreadCounts(t *testing.T) {
	path := filepath.Join(t.TempDir(), "messages.json")
	store, err := NewJSONFileStore(path)
	if err != nil {
		t.Fatalf("NewJSONFileStore: %v", err)
	}

	base := time.Date(2026, 12, 1, 0, 0, 0, 0, time.UTC)
	now := base
	store.now = func() time.Time { return now }

	// Old channel message (will be pruned), read by alice.
	chOld, _, err := store.Create(CreateInput{
		ClientMsgID:    "00000000-0000-4000-8000-000000000701",
		Scope:          ScopeChannel,
		ChannelID:      "general",
		SenderIdentity: "bob",
		Body:           "old channel msg",
	})
	if err != nil {
		t.Fatalf("create chOld: %v", err)
	}
	// Old tree broadcast (will be pruned).
	now = base.Add(10 * time.Minute)
	if _, _, err := store.CreateTreeBroadcast(TreeBroadcastInput{
		ClientMsgID:      "00000000-0000-4000-8000-000000000702",
		RootChannelID:    "root",
		TargetChannelIDs: []string{"general"},
		SenderIdentity:   "bob",
		Body:             "old tree msg",
	}); err != nil {
		t.Fatalf("create treeOld: %v", err)
	}
	// Old DM (will be pruned), read by alice.
	now = base.Add(20 * time.Minute)
	dmOld, _, err := store.Create(CreateInput{
		ClientMsgID:       "00000000-0000-4000-8000-000000000703",
		Scope:             ScopeDirect,
		SenderIdentity:    "bob",
		RecipientIdentity: "alice",
		Body:              "old dm msg",
	})
	if err != nil {
		t.Fatalf("create dmOld: %v", err)
	}

	// Mark the old channel message + one more read by setting cursor to chOld, then add newer read & unread.
	now = base.Add(25 * time.Minute)
	chOld2, _, err := store.Create(CreateInput{
		ClientMsgID:    "00000000-0000-4000-8000-000000000704",
		Scope:          ScopeChannel,
		ChannelID:      "general",
		SenderIdentity: "bob",
		Body:           "old channel msg 2",
	})
	if err != nil {
		t.Fatalf("create chOld2: %v", err)
	}
	if _, err := store.SetReadCursor("alice", "general", chOld2.ID); err != nil {
		t.Fatalf("SetReadCursor: %v", err)
	}
	if _, _, err := store.SetDirectReadCursor("alice", "bob", dmOld.ID); err != nil {
		t.Fatalf("SetDirectReadCursor: %v", err)
	}

	// Newer messages (survive pruning) — 1 unread in channel, 1 unread in DM.
	now = base.Add(2 * time.Hour)
	chNew, _, err := store.Create(CreateInput{
		ClientMsgID:    "00000000-0000-4000-8000-000000000705",
		Scope:          ScopeChannel,
		ChannelID:      "general",
		SenderIdentity: "bob",
		Body:           "new channel msg",
	})
	if err != nil {
		t.Fatalf("create chNew: %v", err)
	}
	dmNew, _, err := store.Create(CreateInput{
		ClientMsgID:       "00000000-0000-4000-8000-000000000706",
		Scope:             ScopeDirect,
		SenderIdentity:    "bob",
		RecipientIdentity: "alice",
		Body:              "new dm msg",
	})
	if err != nil {
		t.Fatalf("create dmNew: %v", err)
	}

	// Also mark a channel message that survives as read by carol, wait — check alice's cursor right before prune:
	// chOld (seq 1, pruned), treeOld (seq 2, pruned), dmOld (seq 3, pruned), chOld2 (seq 4, pruned), chNew (seq 5), dmNew (seq 6).
	// Alice's channel cursor is seq 4 -> unread should be 1 (chNew).
	// Alice's DM cursor is seq 3 -> unread should be 1 (dmNew).
	_ = chOld

	cutoff := base.Add(time.Hour)
	removed, err := store.PruneExpired(cutoff)
	if err != nil {
		t.Fatalf("PruneExpired: %v", err)
	}
	if removed != 4 {
		t.Fatalf("PruneExpired removed = %d, want 4", removed)
	}

	// Reload from disk to verify JSON persistence of LastReadSeq.
	reloaded, err := NewJSONFileStore(path)
	if err != nil {
		t.Fatalf("reload JSON store: %v", err)
	}

	chList, err := reloaded.ListChannelMessages("general", ListOptions{})
	if err != nil || len(chList.Messages) != 1 || chList.Messages[0].ID != chNew.ID {
		t.Fatalf("unexpected channel messages after prune: %+v err=%v", chList, err)
	}
	dmList, err := reloaded.ListDirectMessages("alice", "bob", ListOptions{})
	if err != nil || len(dmList.Messages) != 1 || dmList.Messages[0].ID != dmNew.ID {
		t.Fatalf("unexpected DM messages after prune: %+v err=%v", dmList, err)
	}

	chCur, err := reloaded.GetReadCursor("alice", "general")
	if err != nil {
		t.Fatalf("GetReadCursor: %v", err)
	}
	if chCur.LastReadSeq != chOld2.Seq || chCur.UnreadCount != 1 {
		t.Fatalf("channel cursor after prune = %+v, want seq=%d unread=1", chCur, chOld2.Seq)
	}

	dmCur, err := reloaded.GetDirectReadCursor("alice", "bob")
	if err != nil {
		t.Fatalf("GetDirectReadCursor: %v", err)
	}
	if dmCur.LastReadSeq != dmOld.Seq || dmCur.UnreadCount != 1 {
		t.Fatalf("DM cursor after prune = %+v, want seq=%d unread=1", dmCur, dmOld.Seq)
	}
}
