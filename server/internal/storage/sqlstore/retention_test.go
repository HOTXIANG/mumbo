package sqlstore_test

import (
	"bytes"
	"context"
	"errors"
	"log/slog"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/message"
	"github.com/mumbo-org/mumbo/server/internal/retention"
	"github.com/mumbo-org/mumbo/server/internal/storage/sqlite"
)

func TestSQLiteRetentionStoreRestartAndClamping(t *testing.T) {
	ctx := context.Background()
	dsn := filepath.Join(t.TempDir(), "mumbo.db")
	now := time.Date(2026, 12, 26, 1, 0, 0, 0, time.UTC)

	bundle, err := sqlite.Open(ctx, dsn)
	if err != nil {
		t.Fatalf("sqlite.Open: %v", err)
	}
	rs := bundle.RetentionStore(retention.StoreOptions{
		MaxTTL: 90 * 24 * time.Hour,
		Now:    func() time.Time { return now },
	})
	if _, found, err := rs.Get(ctx); err != nil || found {
		t.Fatalf("expected empty retention store, found=%v err=%v", found, err)
	}
	if _, err := rs.Update(ctx, 0, 24*time.Hour, "admin"); !errors.Is(err, retention.ErrInvalidTTL) {
		t.Fatalf("expected ErrInvalidTTL for 0, got %v", err)
	}
	if _, err := rs.Update(ctx, 60*24*time.Hour, 45*24*time.Hour, "ops-admin"); err != nil {
		t.Fatalf("Update: %v", err)
	}
	_ = bundle.Close()

	// Reopen with lower ceiling -> clamps and emits metadata-only warning.
	var logBuf bytes.Buffer
	logger := slog.New(slog.NewTextHandler(&logBuf, &slog.HandlerOptions{Level: slog.LevelWarn}))
	bundle2, err := sqlite.Open(ctx, dsn)
	if err != nil {
		t.Fatalf("reopen sqlite: %v", err)
	}
	defer func() { _ = bundle2.Close() }()

	rs2 := bundle2.RetentionStore(retention.StoreOptions{
		MaxTTL: 30 * 24 * time.Hour,
		Logger: logger,
	})
	got, found, err := rs2.Get(ctx)
	if err != nil || !found {
		t.Fatalf("reopened Get: found=%v err=%v", found, err)
	}
	if got.MessageRetentionTTL != 30*24*time.Hour || got.AttachmentRetentionTTL != 30*24*time.Hour {
		t.Fatalf("expected clamped 30d TTLs, got %+v", got)
	}
	if !strings.Contains(logBuf.String(), "persisted retention policy clamped") {
		t.Fatalf("expected clamp warning log, got %q", logBuf.String())
	}
}

func TestSQLiteMessagePruneExpiredFractionalCutoffAndCursorStability(t *testing.T) {
	ctx := context.Background()
	bundle, err := sqlite.Open(ctx, filepath.Join(t.TempDir(), "messages.db"))
	if err != nil {
		t.Fatalf("sqlite.Open: %v", err)
	}
	defer func() { _ = bundle.Close() }()

	// Exact whole second vs fractional second in the same second:
	// "2026-12-01T00:00:00Z" < "2026-12-01T00:00:00.5Z" chronologically,
	// even though 'Z' > '.' lexicographically!
	base := time.Date(2026, 12, 1, 0, 0, 0, 0, time.UTC)
	now := base
	ms := bundle.MessageStore(func() time.Time { return now })

	chExpiredWhole, _, err := ms.Create(message.CreateInput{
		ClientMsgID:    "00000000-0000-4000-8000-000000000801",
		Scope:          message.ScopeChannel,
		ChannelID:      "general",
		SenderIdentity: "bob",
		Body:           "whole second expired",
	})
	if err != nil {
		t.Fatalf("create chExpiredWhole: %v", err)
	}

	now = base.Add(250 * time.Millisecond)
	dmExpiredFrac, _, err := ms.Create(message.CreateInput{
		ClientMsgID:       "00000000-0000-4000-8000-000000000802",
		Scope:             message.ScopeDirect,
		SenderIdentity:    "bob",
		RecipientIdentity: "alice",
		Body:              "frac expired dm",
	})
	if err != nil {
		t.Fatalf("create dmExpiredFrac: %v", err)
	}

	if _, err := ms.SetReadCursor("alice", "general", chExpiredWhole.ID); err != nil {
		t.Fatalf("SetReadCursor: %v", err)
	}
	if _, _, err := ms.SetDirectReadCursor("alice", "bob", dmExpiredFrac.ID); err != nil {
		t.Fatalf("SetDirectReadCursor: %v", err)
	}

	now = base.Add(750 * time.Millisecond)
	chKept, _, err := ms.Create(message.CreateInput{
		ClientMsgID:    "00000000-0000-4000-8000-000000000803",
		Scope:          message.ScopeChannel,
		ChannelID:      "general",
		SenderIdentity: "bob",
		Body:           "kept channel msg",
	})
	if err != nil {
		t.Fatalf("create chKept: %v", err)
	}
	dmKept, _, err := ms.Create(message.CreateInput{
		ClientMsgID:       "00000000-0000-4000-8000-000000000804",
		Scope:             message.ScopeDirect,
		SenderIdentity:    "bob",
		RecipientIdentity: "alice",
		Body:              "kept dm msg",
	})
	if err != nil {
		t.Fatalf("create dmKept: %v", err)
	}

	// Cutoff at base + 500ms must prune BOTH whole-second (0ms) and 250ms rows,
	// and keep the 750ms rows.
	removed, err := ms.PruneExpired(base.Add(500 * time.Millisecond))
	if err != nil {
		t.Fatalf("PruneExpired: %v", err)
	}
	if removed != 2 {
		t.Fatalf("PruneExpired removed = %d, want 2", removed)
	}

	chList, err := ms.ListChannelMessages("general", message.ListOptions{})
	if err != nil || len(chList.Messages) != 1 || chList.Messages[0].ID != chKept.ID {
		t.Fatalf("unexpected channel messages: %+v err=%v", chList, err)
	}
	dmList, err := ms.ListDirectMessages("alice", "bob", message.ListOptions{})
	if err != nil || len(dmList.Messages) != 1 || dmList.Messages[0].ID != dmKept.ID {
		t.Fatalf("unexpected dm messages: %+v err=%v", dmList, err)
	}

	chCur, err := ms.GetReadCursor("alice", "general")
	if err != nil {
		t.Fatalf("GetReadCursor: %v", err)
	}
	if chCur.LastReadSeq != chExpiredWhole.Seq || chCur.UnreadCount != 1 {
		t.Fatalf("channel cursor after prune = %+v, want seq=%d unread=1", chCur, chExpiredWhole.Seq)
	}

	dmCur, err := ms.GetDirectReadCursor("alice", "bob")
	if err != nil {
		t.Fatalf("GetDirectReadCursor: %v", err)
	}
	if dmCur.LastReadSeq != dmExpiredFrac.Seq || dmCur.UnreadCount != 1 {
		t.Fatalf("dm cursor after prune = %+v, want seq=%d unread=1", dmCur, dmExpiredFrac.Seq)
	}

	convs, err := ms.ListDirectConversations("alice", 10)
	if err != nil || len(convs) != 1 || convs[0].UnreadCount != 1 {
		t.Fatalf("unexpected direct conversations after prune: %+v err=%v", convs, err)
	}
}
