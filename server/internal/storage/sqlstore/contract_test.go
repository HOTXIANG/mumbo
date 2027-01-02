package sqlstore_test

import (
	"context"
	"database/sql"
	"errors"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/acl"
	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	"github.com/mumbo-org/mumbo/server/internal/audit"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/message"
	"github.com/mumbo-org/mumbo/server/internal/policy"
	"github.com/mumbo-org/mumbo/server/internal/storage/migrate"
	"github.com/mumbo-org/mumbo/server/internal/storage/postgres"
	"github.com/mumbo-org/mumbo/server/internal/storage/sqlite"
	"github.com/mumbo-org/mumbo/server/internal/storage/sqlstore"
)

type storeSuite struct {
	name          string
	channels      channel.Persistence
	policy        policy.Store
	audit         audit.Store
	adminSessions adminauth.SessionStore
	acls          acl.Store
	messages      message.MessageStore
	advanceClock  func(d time.Duration)
	cleanup       func()
}

func newJSONSuite(t *testing.T) storeSuite {
	t.Helper()
	dir := t.TempDir()
	now := time.Date(2026, 6, 1, 12, 0, 0, 0, time.UTC)
	clk := func() time.Time { return now }

	chPersist, err := channel.NewJSONFilePersistence(filepath.Join(dir, "channels.json"))
	if err != nil {
		t.Fatalf("NewJSONFilePersistence: %v", err)
	}
	polStore, err := policy.NewFileStore(filepath.Join(dir, "policy.json"), policy.WithClock(clk))
	if err != nil {
		t.Fatalf("policy.NewFileStore: %v", err)
	}
	audStore, err := audit.NewJSONLStore(filepath.Join(dir, "audit.jsonl"))
	if err != nil {
		t.Fatalf("audit.NewJSONLStore: %v", err)
	}
	aclStore, err := acl.NewFileStore(filepath.Join(dir, "acls.json"), acl.WithClock(clk))
	if err != nil {
		t.Fatalf("acl.NewFileStore: %v", err)
	}
	msgStore, err := message.NewJSONFileStore(filepath.Join(dir, "messages.json"))
	if err != nil {
		t.Fatalf("message.NewJSONFileStore: %v", err)
	}
	sessStore := adminauth.NewMemorySessionStoreWithClock(clk)

	return storeSuite{
		name:          "json_memory",
		channels:      chPersist,
		policy:        polStore,
		audit:         audStore,
		adminSessions: sessStore,
		acls:          aclStore,
		messages:      msgStore,
		advanceClock:  func(d time.Duration) { now = now.Add(d) },
		cleanup:       func() { _ = audStore.Close() },
	}
}

func newSQLiteSuite(t *testing.T) storeSuite {
	t.Helper()
	ctx := context.Background()
	dbPath := filepath.Join(t.TempDir(), "mumbo.db")
	bundle, err := sqlite.Open(ctx, dbPath)
	if err != nil {
		t.Fatalf("sqlite.Open: %v", err)
	}

	// Verify WAL mode and foreign keys are enabled.
	var journalMode string
	if err := bundle.DB().QueryRowContext(ctx, `PRAGMA journal_mode;`).Scan(&journalMode); err != nil {
		t.Fatalf("query journal_mode: %v", err)
	}
	if !strings.EqualFold(journalMode, "wal") {
		t.Fatalf("expected SQLite WAL journal_mode, got %q", journalMode)
	}
	var fkEnabled int
	if err := bundle.DB().QueryRowContext(ctx, `PRAGMA foreign_keys;`).Scan(&fkEnabled); err != nil {
		t.Fatalf("query foreign_keys: %v", err)
	}
	if fkEnabled != 1 {
		t.Fatalf("expected SQLite foreign_keys=1, got %d", fkEnabled)
	}

	// Verify migrations are idempotent on repeated execution.
	if err := migrate.Up(ctx, bundle.DB(), sqlstore.DialectSQLite); err != nil {
		t.Fatalf("idempotent migrate.Up failed: %v", err)
	}
	ver, err := migrate.AppliedVersion(ctx, bundle.DB())
	if err != nil || ver != migrate.CurrentVersion() {
		t.Fatalf("expected migration version %d, got %d (err=%v)", migrate.CurrentVersion(), ver, err)
	}

	now := time.Date(2026, 6, 1, 12, 0, 0, 0, time.UTC)
	clk := func() time.Time { return now }

	return storeSuite{
		name:          "sqlite",
		channels:      bundle.ChannelPersistence(),
		policy:        bundle.PolicyStore(clk),
		audit:         bundle.AuditStore(clk),
		adminSessions: bundle.AdminSessionStore(clk),
		acls:          bundle.ACLStore(clk),
		messages:      bundle.MessageStore(clk),
		advanceClock:  func(d time.Duration) { now = now.Add(d) },
		cleanup:       func() { _ = bundle.Close() },
	}
}

func runStoreContractSuite(t *testing.T, s storeSuite) {
	t.Helper()
	defer s.cleanup()
	ctx := context.Background()

	t.Run("channels", func(t *testing.T) {
		store, err := channel.NewPersistentStore(s.channels)
		if err != nil {
			t.Fatalf("NewPersistentStore: %v", err)
		}
		parent, err := store.Create(channel.CreateRequest{
			ParentID:    channel.RootChannelID,
			Name:        "Lobby",
			Description: "Main lobby",
			Password:    "super-secret-pass",
		})
		if err != nil {
			t.Fatalf("create parent channel: %v", err)
		}
		child, err := store.Create(channel.CreateRequest{
			ParentID:    parent.ID,
			Name:        "Subroom",
			E2EEEnabled: true,
			E2EEMode:    channel.E2EEModeSFrameSharedKey,
		})
		if err != nil {
			t.Fatalf("create child channel: %v", err)
		}

		// Reload from persistence to confirm tree + password hash durability.
		reloaded, err := channel.NewPersistentStore(s.channels)
		if err != nil {
			t.Fatalf("reload NewPersistentStore: %v", err)
		}
		gotParent, err := reloaded.Get(parent.ID)
		if err != nil {
			t.Fatalf("reloaded parent channel missing: %v", err)
		}
		if !gotParent.HasPassword {
			t.Fatalf("expected reloaded parent HasPassword=true")
		}
		if err := gotParent.VerifyPassword("super-secret-pass"); err != nil {
			t.Fatalf("expected password verification to pass: %v", err)
		}
		if err := gotParent.VerifyPassword("wrong"); !errors.Is(err, channel.ErrInvalidPassword) {
			t.Fatalf("expected ErrInvalidPassword, got %v", err)
		}
		gotChild, err := reloaded.Get(child.ID)
		if err != nil || gotChild.ParentID == nil || *gotChild.ParentID != parent.ID {
			t.Fatalf("reloaded child parent link mismatch: %+v err=%v", gotChild, err)
		}
		if !gotChild.E2EEEnabled || gotChild.E2EEMode != channel.E2EEModeSFrameSharedKey {
			t.Fatalf("reloaded child E2EE mismatch: %+v", gotChild)
		}

		// Delete child and verify persistence removes it.
		if err := reloaded.Delete(child.ID); err != nil {
			t.Fatalf("delete child: %v", err)
		}
		reloaded2, err := channel.NewPersistentStore(s.channels)
		if err != nil {
			t.Fatalf("reload2: %v", err)
		}
		if _, err := reloaded2.Get(child.ID); !errors.Is(err, channel.ErrNotFound) {
			t.Fatalf("expected deleted child to be absent after reload, got err=%v", err)
		}
	})

	t.Run("policy", func(t *testing.T) {
		exp := time.Date(2026, 6, 1, 13, 0, 0, 0, time.UTC)
		ban, err := s.policy.CreateBan(ctx, policy.CreateBanInput{
			Identity:  "troublemaker",
			IPCIDR:    "203.0.113.42",
			Reason:    "spam",
			ExpiresAt: &exp,
			CreatedBy: "admin",
		})
		if err != nil {
			t.Fatalf("CreateBan: %v", err)
		}
		if ban.IPCIDR != "203.0.113.42/32" || ban.Version != 1 {
			t.Fatalf("unexpected created ban: %+v", ban)
		}

		// Check access denied by IP and identity.
		dec, err := s.policy.CheckAccess(ctx, "someone-else", netip.MustParseAddr("203.0.113.42"))
		if err != nil || dec.Allowed || dec.Code != policy.DenyCodeBanned {
			t.Fatalf("expected IP ban denial, got dec=%+v err=%v", dec, err)
		}

		// Optimistic locking conflict on UpdateBan.
		newReason := "updated spam"
		if _, err := s.policy.UpdateBan(ctx, ban.ID, policy.UpdateBanInput{
			Reason:          &newReason,
			ExpectedVersion: 99,
		}); !errors.Is(err, policy.ErrConflict) {
			t.Fatalf("expected ErrConflict, got %v", err)
		}
		updated, err := s.policy.UpdateBan(ctx, ban.ID, policy.UpdateBanInput{
			Reason:          &newReason,
			ExpectedVersion: 1,
		})
		if err != nil || updated.Version != 2 || updated.Reason != newReason {
			t.Fatalf("UpdateBan failed: updated=%+v err=%v", updated, err)
		}

		// Allowlist enforce mode + entry upsert.
		state, err := s.policy.SetAllowlistMode(ctx, policy.SetAllowlistModeInput{
			Mode:            policy.AllowlistModeEnforce,
			ExpectedVersion: 1,
		})
		if err != nil || state.Mode != policy.AllowlistModeEnforce || state.Version != 2 {
			t.Fatalf("SetAllowlistMode failed: state=%+v err=%v", state, err)
		}
		entry, created, ver, err := s.policy.UpsertAllowlistEntry(ctx, policy.UpsertAllowlistInput{
			Identity:  "Alice",
			Note:      "trusted",
			CreatedBy: "admin",
		})
		if err != nil || !created || entry.Version != 1 || ver != 3 {
			t.Fatalf("UpsertAllowlistEntry failed: entry=%+v created=%v ver=%d err=%v", entry, created, ver, err)
		}

		// Case-insensitive allowlist match.
		dec, err = s.policy.CheckAccess(ctx, "alice", netip.MustParseAddr("198.51.100.10"))
		if err != nil || !dec.Allowed {
			t.Fatalf("expected allowlisted user allowed, got dec=%+v err=%v", dec, err)
		}
		dec, err = s.policy.CheckAccess(ctx, "bob", netip.MustParseAddr("198.51.100.10"))
		if err != nil || dec.Allowed || dec.Code != policy.DenyCodeNotAllowlisted {
			t.Fatalf("expected non-allowlisted denial, got dec=%+v err=%v", dec, err)
		}

		// Delete ban and allowlist entry.
		if _, err := s.policy.DeleteBan(ctx, ban.ID, 2); err != nil {
			t.Fatalf("DeleteBan: %v", err)
		}
		if _, err := s.policy.DeleteAllowlistEntry(ctx, "alice", 1); err != nil {
			t.Fatalf("DeleteAllowlistEntry: %v", err)
		}
	})

	t.Run("audit", func(t *testing.T) {
		e1, err := s.audit.Append(ctx, audit.Entry{
			Actor:    "admin",
			Role:     "admin",
			Action:   "ban.create",
			Target:   "ban-1",
			Outcome:  "success",
			Metadata: map[string]any{"password": "should-be-redacted", "note": "ok"},
		})
		if err != nil {
			t.Fatalf("Append e1: %v", err)
		}
		if e1.Metadata["password"] == "should-be-redacted" {
			t.Fatalf("expected secret metadata to be redacted")
		}
		e2, err := s.audit.Append(ctx, audit.Entry{
			Actor:   "admin",
			Role:    "admin",
			Action:  "channel.create",
			Target:  "ch-1",
			Outcome: "success",
		})
		if err != nil {
			t.Fatalf("Append e2: %v", err)
		}

		page1, err := s.audit.Query(ctx, audit.Query{Limit: 1})
		if err != nil || len(page1.Entries) != 1 || page1.Entries[0].ID != e2.ID || page1.NextCursor != e2.ID {
			t.Fatalf("unexpected page1: %+v err=%v", page1, err)
		}
		page2, err := s.audit.Query(ctx, audit.Query{Limit: 1, Cursor: page1.NextCursor})
		if err != nil || len(page2.Entries) != 1 || page2.Entries[0].ID != e1.ID {
			t.Fatalf("unexpected page2: %+v err=%v", page2, err)
		}
		if _, err := s.audit.Query(ctx, audit.Query{Cursor: "nonexistent"}); !errors.Is(err, audit.ErrInvalidCursor) {
			t.Fatalf("expected ErrInvalidCursor, got %v", err)
		}
	})

	t.Run("admin_sessions", func(t *testing.T) {
		exp := time.Date(2026, 6, 1, 14, 0, 0, 0, time.UTC)
		err := s.adminSessions.Create(ctx, adminauth.Session{
			ID:         "opaque-token-123",
			Subject:    "bootstrap-admin",
			Role:       adminauth.RoleAdmin,
			CSRFToken:  "csrf-abc",
			AuthMethod: adminauth.AuthMethodSession,
			CreatedAt:  time.Date(2026, 6, 1, 12, 0, 0, 0, time.UTC),
			ExpiresAt:  exp,
		})
		if err != nil {
			t.Fatalf("Create session: %v", err)
		}
		got, ok, err := s.adminSessions.Get(ctx, "opaque-token-123")
		if err != nil || !ok || got.Subject != "bootstrap-admin" || got.CSRFToken != "csrf-abc" {
			t.Fatalf("Get session failed: got=%+v ok=%v err=%v", got, ok, err)
		}
		if got.ID != "" {
			t.Fatalf("expected raw opaque session ID not to be returned/stored, got %q", got.ID)
		}

		if err := s.adminSessions.Delete(ctx, "opaque-token-123"); err != nil {
			t.Fatalf("Delete session: %v", err)
		}
		_, ok, err = s.adminSessions.Get(ctx, "opaque-token-123")
		if err != nil || ok {
			t.Fatalf("expected deleted session not found, ok=%v err=%v", ok, err)
		}
	})

	t.Run("acls", func(t *testing.T) {
		def, exists, err := s.acls.Get(ctx, "root")
		if err != nil || exists || def.ChannelID != "root" {
			t.Fatalf("expected default ACL for unset channel, got def=%+v exists=%v err=%v", def, exists, err)
		}
		saved, err := s.acls.Put(ctx, acl.PutInput{
			ChannelID:        "root",
			InheritParentACL: true,
			Rules: []acl.Rule{
				{
					ID:         "r1",
					TargetType: acl.TargetEveryone,
					Allow:      []acl.Permission{acl.PermEnter, acl.PermSpeak},
				},
			},
		})
		if err != nil || saved.Version != 1 {
			t.Fatalf("Put ACL failed: saved=%+v err=%v", saved, err)
		}
		if _, err := s.acls.Put(ctx, acl.PutInput{
			ChannelID:       "root",
			ExpectedVersion: 99,
		}); !errors.Is(err, acl.ErrConflict) {
			t.Fatalf("expected ACL ErrConflict, got %v", err)
		}
		got, exists, err := s.acls.Get(ctx, "root")
		if err != nil || !exists || len(got.Rules) != 1 || got.Rules[0].ID != "r1" {
			t.Fatalf("Get ACL mismatch: got=%+v exists=%v err=%v", got, exists, err)
		}
		if err := s.acls.Delete(ctx, "root"); err != nil {
			t.Fatalf("Delete ACL: %v", err)
		}
	})

	t.Run("messages", func(t *testing.T) {
		m1, dedup, err := s.messages.Create(message.CreateInput{
			ClientMsgID:    "11111111-1111-4111-8111-111111111111",
			Scope:          message.ScopeChannel,
			ChannelID:      "root",
			SenderIdentity: "alice",
			Body:           "hello world",
		})
		if err != nil || dedup {
			t.Fatalf("Create m1 failed: dedup=%v err=%v", dedup, err)
		}
		// Idempotent replay.
		m1Dup, dedup, err := s.messages.Create(message.CreateInput{
			ClientMsgID:    "11111111-1111-4111-8111-111111111111",
			Scope:          message.ScopeChannel,
			ChannelID:      "root",
			SenderIdentity: "alice",
			Body:           "hello world",
		})
		if err != nil || !dedup || m1Dup.ID != m1.ID {
			t.Fatalf("expected idempotent dedup, got id=%s dedup=%v err=%v", m1Dup.ID, dedup, err)
		}

		// Tree broadcast.
		treeMsgs, dedup, err := s.messages.CreateTreeBroadcast(message.TreeBroadcastInput{
			ClientMsgID:      "22222222-2222-4222-8222-222222222222",
			RootChannelID:    "root",
			TargetChannelIDs: []string{"root", "sub1"},
			SenderIdentity:   "admin",
			Body:             "broadcast!",
		})
		if err != nil || dedup || len(treeMsgs) != 2 {
			t.Fatalf("CreateTreeBroadcast failed: len=%d dedup=%v err=%v", len(treeMsgs), dedup, err)
		}

		// Pagination + read cursor + monotonic non-regression + list cursors.
		list, err := s.messages.ListChannelMessages("root", message.ListOptions{Limit: 1})
		if err != nil || len(list.Messages) != 1 || !list.HasMore {
			t.Fatalf("ListChannelMessages failed: %+v err=%v", list, err)
		}
		rc, err := s.messages.SetReadCursor("bob", "root", m1.ID)
		if err != nil || rc.UnreadCount != 1 || rc.LastReadSeq != m1.Seq {
			t.Fatalf("SetReadCursor failed: rc=%+v err=%v", rc, err)
		}
		gotRC, err := s.messages.GetReadCursor("bob", "root")
		if err != nil || gotRC.LastReadMessageID != m1.ID || gotRC.LastReadSeq != m1.Seq || gotRC.UnreadCount != 1 {
			t.Fatalf("GetReadCursor failed: rc=%+v err=%v", gotRC, err)
		}
		rc2, err := s.messages.SetReadCursor("bob", "root", treeMsgs[0].ID)
		if err != nil || rc2.LastReadMessageID != treeMsgs[0].ID || rc2.UnreadCount != 0 {
			t.Fatalf("SetReadCursor advance failed: rc=%+v err=%v", rc2, err)
		}
		rcReg, err := s.messages.SetReadCursor("bob", "root", m1.ID)
		if err != nil || rcReg.LastReadMessageID != treeMsgs[0].ID || rcReg.LastReadSeq != treeMsgs[0].Seq {
			t.Fatalf("SetReadCursor regressed: rc=%+v err=%v", rcReg, err)
		}
		s.advanceClock(time.Second)
		if _, err := s.messages.SetReadCursor("alice", "root", m1.ID); err != nil {
			t.Fatalf("alice SetReadCursor failed: %v", err)
		}
		cursors, err := s.messages.ListChannelReadCursors("root")
		if err != nil || len(cursors) != 2 || cursors[0].Identity != "alice" || cursors[1].Identity != "bob" {
			t.Fatalf("ListChannelReadCursors unexpected: %+v err=%v", cursors, err)
		}
		// The hidden ADR-0009 server mixer never holds read cursors.
		for _, reserved := range []string{"mumbo-mixer", " MUMBO-MIXER "} {
			if _, err := s.messages.SetReadCursor(reserved, "root", m1.ID); !errors.Is(err, message.ErrInvalidInput) {
				t.Fatalf("SetReadCursor(%q) err = %v, want ErrInvalidInput", reserved, err)
			}
			if _, err := s.messages.GetReadCursor(reserved, "root"); !errors.Is(err, message.ErrInvalidInput) {
				t.Fatalf("GetReadCursor(%q) err = %v, want ErrInvalidInput", reserved, err)
			}
		}
		if cursors, err := s.messages.ListChannelReadCursors("root"); err != nil || len(cursors) != 2 {
			t.Fatalf("ListChannelReadCursors after reserved attempts: %+v err=%v", cursors, err)
		}

		// Direct message symmetry + DM read cursors (incoming-only unread + monotonic + pair isolation).
		dm1, _, err := s.messages.Create(message.CreateInput{
			ClientMsgID:       "33333333-3333-4333-8333-333333333333",
			Scope:             message.ScopeDirect,
			SenderIdentity:    "alice",
			RecipientIdentity: "bob",
			Body:              "secret hi",
		})
		if err != nil {
			t.Fatalf("Create DM: %v", err)
		}
		dm2, _, err := s.messages.Create(message.CreateInput{
			ClientMsgID:       "44444444-4444-4444-8444-444444444444",
			Scope:             message.ScopeDirect,
			SenderIdentity:    "alice",
			RecipientIdentity: "bob",
			Body:              "secret follow up",
		})
		if err != nil {
			t.Fatalf("Create DM2: %v", err)
		}
		dmList, err := s.messages.ListDirectMessages("bob", "alice", message.ListOptions{})
		if err != nil || len(dmList.Messages) != 2 || dmList.Messages[1].Body != "secret hi" {
			t.Fatalf("ListDirectMessages symmetric failed: %+v err=%v", dmList, err)
		}
		aliceDM, err := s.messages.GetDirectReadCursor("alice", "bob")
		if err != nil || aliceDM.UnreadCount != 0 {
			t.Fatalf("alice own DMs should not be unread: %+v err=%v", aliceDM, err)
		}
		bobDM, err := s.messages.GetDirectReadCursor("bob", "alice")
		if err != nil || bobDM.UnreadCount != 2 {
			t.Fatalf("bob should have 2 incoming unread DMs: %+v err=%v", bobDM, err)
		}
		if _, _, err := s.messages.SetDirectReadCursor("bob", "alice", m1.ID); !errors.Is(err, message.ErrNotFound) {
			t.Fatalf("expected ErrNotFound for channel msg in DM cursor, got %v", err)
		}
		if _, _, err := s.messages.SetDirectReadCursor("charlie", "bob", dm1.ID); !errors.Is(err, message.ErrNotFound) {
			t.Fatalf("expected ErrNotFound for third-party DM msg in DM cursor, got %v", err)
		}
		bobSet, adv, err := s.messages.SetDirectReadCursor("bob", "alice", dm2.ID)
		if err != nil || !adv || bobSet.LastReadSeq != dm2.Seq || bobSet.UnreadCount != 0 {
			t.Fatalf("SetDirectReadCursor dm2 failed: cur=%+v adv=%v err=%v", bobSet, adv, err)
		}
		bobReg, adv, err := s.messages.SetDirectReadCursor("bob", "alice", dm1.ID)
		if err != nil || adv || bobReg.LastReadMessageID != dm2.ID || bobReg.LastReadSeq != dm2.Seq {
			t.Fatalf("SetDirectReadCursor regressed: cur=%+v adv=%v err=%v", bobReg, adv, err)
		}
		bobReloaded, err := s.messages.GetDirectReadCursor("bob", "alice")
		if err != nil || bobReloaded.LastReadMessageID != dm2.ID || bobReloaded.UnreadCount != 0 {
			t.Fatalf("GetDirectReadCursor after advance failed: %+v err=%v", bobReloaded, err)
		}

		// Structured mentions round-trip on channel, tree broadcast, and DM mention_all rejection.
		mMention, _, err := s.messages.Create(message.CreateInput{
			ClientMsgID:       "55555555-5555-4555-8555-555555555555",
			Scope:             message.ScopeChannel,
			ChannelID:         "root",
			SenderIdentity:    "alice",
			Body:              "hi @bob @all",
			MentionIdentities: []string{" bob ", "carol", "bob"},
			MentionAll:        true,
		})
		if err != nil {
			t.Fatalf("Create mention channel message failed: %v", err)
		}
		if !mMention.MentionAll || len(mMention.MentionIdentities) != 2 || mMention.MentionIdentities[0] != "bob" || mMention.MentionIdentities[1] != "carol" {
			t.Fatalf("unexpected mentions on created channel message: %+v", mMention)
		}
		chWithMentions, err := s.messages.ListChannelMessages("root", message.ListOptions{Limit: 1})
		if err != nil || len(chWithMentions.Messages) != 1 {
			t.Fatalf("ListChannelMessages mention reload failed: %+v err=%v", chWithMentions, err)
		}
		if !chWithMentions.Messages[0].MentionAll || len(chWithMentions.Messages[0].MentionIdentities) != 2 || chWithMentions.Messages[0].MentionIdentities[0] != "bob" {
			t.Fatalf("reloaded channel message lost mentions: %+v", chWithMentions.Messages[0])
		}

		treeMentionMsgs, _, err := s.messages.CreateTreeBroadcast(message.TreeBroadcastInput{
			ClientMsgID:       "66666666-6666-4666-8666-666666666666",
			RootChannelID:     "root",
			TargetChannelIDs:  []string{"root", "sub1"},
			SenderIdentity:    "admin",
			Body:              "tree @dave @all",
			MentionIdentities: []string{" dave ", "eve", "dave"},
			MentionAll:        true,
		})
		if err != nil || len(treeMentionMsgs) != 2 {
			t.Fatalf("CreateTreeBroadcast with mentions failed: len=%d err=%v", len(treeMentionMsgs), err)
		}
		for _, tm := range treeMentionMsgs {
			if !tm.MentionAll || len(tm.MentionIdentities) != 2 || tm.MentionIdentities[0] != "dave" || tm.MentionIdentities[1] != "eve" {
				t.Fatalf("unexpected mentions on tree message: %+v", tm)
			}
		}

		if _, _, err := s.messages.Create(message.CreateInput{
			ClientMsgID:       "77777777-7777-4777-8777-777777777777",
			Scope:             message.ScopeDirect,
			SenderIdentity:    "alice",
			RecipientIdentity: "bob",
			Body:              "no @all in dm",
			MentionAll:        true,
		}); !errors.Is(err, message.ErrInvalidInput) {
			t.Fatalf("expected ErrInvalidInput for DM mention_all=true, got %v", err)
		}

		// DM with optional mention_identities persists and reloads cleanly.
		dmMention, _, err := s.messages.Create(message.CreateInput{
			ClientMsgID:       "88888888-8888-4888-8888-888888888888",
			Scope:             message.ScopeDirect,
			SenderIdentity:    "alice",
			RecipientIdentity: "bob",
			Body:              "hey @bob",
			MentionIdentities: []string{" bob "},
		})
		if err != nil {
			t.Fatalf("Create DM with mention_identities failed: %v", err)
		}
		if dmMention.MentionAll || len(dmMention.MentionIdentities) != 1 || dmMention.MentionIdentities[0] != "bob" {
			t.Fatalf("unexpected DM mention_identities: %+v", dmMention)
		}

		// ListDirectConversations: empty slice (not nil), ordering (last_message_at DESC, peer_identity ASC),
		// limit enforcement, attachment-only "[Image]" preview, UTF-8-safe truncation, and unread counts.
		emptyConvs, err := s.messages.ListDirectConversations("nobody", 0)
		if err != nil || emptyConvs == nil || len(emptyConvs) != 0 {
			t.Fatalf("expected non-nil empty slice for nobody inbox, got %#v err=%v", emptyConvs, err)
		}
		if _, err := s.messages.ListDirectConversations("alice", -1); !errors.Is(err, message.ErrInvalidInput) {
			t.Fatalf("expected ErrInvalidInput for limit=-1, got %v", err)
		}
		if _, err := s.messages.ListDirectConversations("alice", 101); !errors.Is(err, message.ErrInvalidInput) {
			t.Fatalf("expected ErrInvalidInput for limit=101, got %v", err)
		}

		s.advanceClock(time.Second)
		if _, _, err := s.messages.Create(message.CreateInput{
			ClientMsgID:       "99999999-9999-4999-8999-999999999991",
			Scope:             message.ScopeDirect,
			SenderIdentity:    "carol",
			RecipientIdentity: "alice",
			AttachmentIDs:     []string{"att-1"},
		}); err != nil {
			t.Fatalf("Create attachment-only DM failed: %v", err)
		}
		// Same timestamp tie-break: "alpha" < "carol".
		if _, _, err := s.messages.Create(message.CreateInput{
			ClientMsgID:       "99999999-9999-4999-8999-999999999992",
			Scope:             message.ScopeDirect,
			SenderIdentity:    "alpha",
			RecipientIdentity: "alice",
			Body:              "  " + strings.Repeat("你", 140) + "\n  extra ",
		}); err != nil {
			t.Fatalf("Create long UTF-8 DM failed: %v", err)
		}
		convs, err := s.messages.ListDirectConversations("alice", 0)
		if err != nil {
			t.Fatalf("ListDirectConversations alice failed: %v", err)
		}
		if len(convs) != 3 {
			t.Fatalf("expected 3 conversations for alice, got %d: %+v", len(convs), convs)
		}
		if convs[0].PeerIdentity != "alpha" || len([]rune(convs[0].LastMessagePreview)) != message.MaxDirectPreviewRunes || convs[0].UnreadCount != 1 {
			t.Fatalf("unexpected convs[0]: %+v", convs[0])
		}
		if convs[1].PeerIdentity != "carol" || convs[1].LastMessagePreview != "[Image]" || convs[1].UnreadCount != 1 {
			t.Fatalf("unexpected convs[1]: %+v", convs[1])
		}
		if convs[2].PeerIdentity != "bob" || convs[2].LastMessageID != dmMention.ID || convs[2].UnreadCount != 0 {
			t.Fatalf("unexpected convs[2]: %+v", convs[2])
		}
		if _, _, err := s.messages.SetDirectReadCursor("alice", "carol", convs[1].LastMessageID); err != nil {
			t.Fatalf("SetDirectReadCursor carol failed: %v", err)
		}
		convsAfterRead, err := s.messages.ListDirectConversations("alice", 2)
		if err != nil || len(convsAfterRead) != 2 || convsAfterRead[1].PeerIdentity != "carol" || convsAfterRead[1].UnreadCount != 0 {
			t.Fatalf("ListDirectConversations after read failed: %+v err=%v", convsAfterRead, err)
		}
	})

	t.Run("messages_edit_delete", func(t *testing.T) {
		runMessageEditDeleteContract(t, s.messages, s.advanceClock)
	})

	t.Run("messages_reactions", func(t *testing.T) {
		runMessageReactionsContract(t, s.messages, s.advanceClock)
	})

	t.Run("messages_search", func(t *testing.T) {
		runMessageSearchContract(t, s.messages, s.advanceClock)
	})
}

func runMessageSearchContract(t *testing.T, msgStore message.MessageStore, advanceClock func(time.Duration)) {
	t.Helper()

	mk := func(cid, sender, recipient, body string, scope message.Scope, uuidSuffix string, atts []string) message.Message {
		t.Helper()
		m, _, err := msgStore.Create(message.CreateInput{
			ClientMsgID:       "cccccccc-0000-4000-8000-" + uuidSuffix,
			Scope:             scope,
			ChannelID:         cid,
			SenderIdentity:    sender,
			RecipientIdentity: recipient,
			Body:              body,
			AttachmentIDs:     atts,
		})
		if err != nil {
			t.Fatalf("Create %q failed: %v", body, err)
		}
		return m
	}

	const chA = "search-room-a"
	const chB = "search-room-b"

	// Expired message (before cutoff later).
	expiredMsg := mk(chA, "alice", "", "old expired 关键词 needle", message.ScopeChannel, "000000000001", nil)
	advanceClock(10 * time.Second)

	// Same timestamp group to verify deterministic seq DESC pagination tie-breaking.
	m1 := mk(chA, "alice", "", "Hello world 你好世界", message.ScopeChannel, "000000000002", nil)
	m2 := mk(chA, "bob", "", "HELLO 中文测试 Mixed", message.ScopeChannel, "000000000003", []string{"att-img-1"})
	m3 := mk(chA, "alice", "", "折扣 100% 保证", message.ScopeChannel, "000000000004", nil)
	_ = mk(chA, "alice", "", "折扣 1000 保证", message.ScopeChannel, "000000000005", nil)
	m5 := mk(chA, "bob", "", `foo_bar path C:\tmp\log`, message.ScopeChannel, "000000000006", nil)
	_ = mk(chA, "bob", "", `fooXbar path C:tmplog`, message.ScopeChannel, "000000000007", nil)
	delMsg := mk(chA, "alice", "", "deleted hello secret_pic", message.ScopeChannel, "000000000008", []string{"att-img-del"})
	// Tree broadcast targeting chA must be included.
	treeMsgs, _, err := msgStore.CreateTreeBroadcast(message.TreeBroadcastInput{
		ClientMsgID:      "cccccccc-0000-4000-8000-000000000009",
		RootChannelID:    "search-root",
		TargetChannelIDs: []string{chA, chB},
		SenderIdentity:   "bob",
		Body:             "hello from tree broadcast 你好",
	})
	if err != nil {
		t.Fatalf("CreateTreeBroadcast failed: %v", err)
	}
	var treeInA message.Message
	for _, tm := range treeMsgs {
		if tm.ChannelID == chA {
			treeInA = tm
		}
	}
	// Other channel message must NEVER leak into chA.
	chBMsg := mk(chB, "alice", "", "hello only in room B", message.ScopeChannel, "000000000010", nil)

	// Delete delMsg (must be excluded from text search and has=image).
	if _, err := msgStore.Delete(message.DeleteInput{ID: delMsg.ID, Scope: message.ScopeChannel, ChannelID: chA}); err != nil {
		t.Fatalf("Delete failed: %v", err)
	}

	// Direct messages between alice and bob, plus isolated third-party DM.
	dmExpired := mk("", "alice", "bob", "dm expired hello", message.ScopeDirect, "000000000011", nil)
	if !dmExpired.CreatedAt.IsZero() {
		// Advance clock so non-expired DMs are strictly newer.
		advanceClock(5 * time.Second)
	}
	dm1 := mk("", "alice", "bob", "DM Hello 中文 50%_ok\\end", message.ScopeDirect, "000000000012", nil)
	dm2 := mk("", "bob", "alice", "dm hello image", message.ScopeDirect, "000000000013", []string{"att-dm-1"})
	dmDel := mk("", "alice", "bob", "dm hello deleted", message.ScopeDirect, "000000000014", nil)
	if _, err := msgStore.Delete(message.DeleteInput{ID: dmDel.ID, Scope: message.ScopeDirect, IdentityA: "alice", IdentityB: "bob"}); err != nil {
		t.Fatalf("Delete dmDel failed: %v", err)
	}
	dmOther := mk("", "charlie", "alice", "dm hello third party", message.ScopeDirect, "000000000015", nil)

	// 1. Validation: empty, whitespace, >100 runes rejected without echoing raw query.
	secretBad := strings.Repeat("密", message.MaxSearchQueryRunes+1)
	for _, badQ := range []string{"", "   ", "\t\n", secretBad} {
		_, err := msgStore.SearchChannelMessages(chA, message.SearchOptions{Query: badQ})
		if !errors.Is(err, message.ErrInvalidInput) {
			t.Fatalf("expected ErrInvalidInput for bad query len=%d, got %v", len(badQ), err)
		}
		if badQ != "" && strings.TrimSpace(badQ) != "" && strings.Contains(err.Error(), badQ) {
			t.Fatalf("error echoed raw search query: %v", err)
		}
	}
	if _, err := msgStore.SearchChannelMessages(chA, message.SearchOptions{Query: "hello", Has: "video"}); !errors.Is(err, message.ErrInvalidInput) {
		t.Fatalf("expected ErrInvalidInput for unsupported has filter, got %v", err)
	}
	// Exactly 100 Chinese runes must succeed.
	if _, err := msgStore.SearchChannelMessages(chA, message.SearchOptions{Query: strings.Repeat("中", message.MaxSearchQueryRunes)}); err != nil {
		t.Fatalf("expected 100-rune Chinese query to succeed, got %v", err)
	}

	// 2. Case-insensitive English + tree broadcast + deleted excluded + cross-channel excluded.
	res, err := msgStore.SearchChannelMessages(chA, message.SearchOptions{Query: "hello"})
	if err != nil {
		t.Fatalf("SearchChannelMessages hello failed: %v", err)
	}
	wantIDs := []string{treeInA.ID, m2.ID, m1.ID}
	if len(res.Messages) != len(wantIDs) {
		t.Fatalf("hello matches=%d want %d (%+v)", len(res.Messages), len(wantIDs), res.Messages)
	}
	for i, want := range wantIDs {
		if res.Messages[i].ID != want {
			t.Fatalf("hello[%d]=%s want %s", i, res.Messages[i].ID, want)
		}
	}

	// 3. Stable pagination (limit=1 across tied timestamps).
	p1, err := msgStore.SearchChannelMessages(chA, message.SearchOptions{Query: "hello", Limit: 1})
	if err != nil || !p1.HasMore || p1.NextCursor == "" || len(p1.Messages) != 1 || p1.Messages[0].ID != treeInA.ID {
		t.Fatalf("page 1 mismatch: res=%+v err=%v", p1, err)
	}
	p2, err := msgStore.SearchChannelMessages(chA, message.SearchOptions{Query: "hello", Before: p1.NextCursor, Limit: 1})
	if err != nil || !p2.HasMore || p2.NextCursor == "" || len(p2.Messages) != 1 || p2.Messages[0].ID != m2.ID {
		t.Fatalf("page 2 mismatch: res=%+v err=%v", p2, err)
	}
	p3, err := msgStore.SearchChannelMessages(chA, message.SearchOptions{Query: "hello", Before: p2.NextCursor, Limit: 1})
	if err != nil || p3.HasMore || len(p3.Messages) != 1 || p3.Messages[0].ID != m1.ID {
		t.Fatalf("page 3 mismatch: res=%+v err=%v", p3, err)
	}
	// Cross-channel cursor rejected.
	if _, err := msgStore.SearchChannelMessages(chA, message.SearchOptions{Query: "hello", Before: chBMsg.ID}); !errors.Is(err, message.ErrInvalidCursor) {
		t.Fatalf("expected ErrInvalidCursor for cross-channel before cursor, got %v", err)
	}

	// 4. Chinese and mixed queries.
	zhRes, err := msgStore.SearchChannelMessages(chA, message.SearchOptions{Query: "中文测试"})
	if err != nil || len(zhRes.Messages) != 1 || zhRes.Messages[0].ID != m2.ID {
		t.Fatalf("Chinese search mismatch: res=%+v err=%v", zhRes, err)
	}
	mixRes, err := msgStore.SearchChannelMessages(chA, message.SearchOptions{Query: "world 你好"})
	if err != nil || len(mixRes.Messages) != 1 || mixRes.Messages[0].ID != m1.ID {
		t.Fatalf("Mixed search mismatch: res=%+v err=%v", mixRes, err)
	}

	// 5. Literal %, _, \ matching (wildcards must NOT match unrelated chars).
	pctRes, err := msgStore.SearchChannelMessages(chA, message.SearchOptions{Query: "100%"})
	if err != nil || len(pctRes.Messages) != 1 || pctRes.Messages[0].ID != m3.ID {
		t.Fatalf("literal %% search mismatch: res=%+v err=%v", pctRes, err)
	}
	undRes, err := msgStore.SearchChannelMessages(chA, message.SearchOptions{Query: "foo_bar"})
	if err != nil || len(undRes.Messages) != 1 || undRes.Messages[0].ID != m5.ID {
		t.Fatalf("literal _ search mismatch: res=%+v err=%v", undRes, err)
	}
	bsRes, err := msgStore.SearchChannelMessages(chA, message.SearchOptions{Query: `C:\tmp\`})
	if err != nil || len(bsRes.Messages) != 1 || bsRes.Messages[0].ID != m5.ID {
		t.Fatalf(`literal \ search mismatch: res=%+v err=%v`, bsRes, err)
	}

	// 6. from filter & has=image filter (deleted image message excluded).
	fromRes, err := msgStore.SearchChannelMessages(chA, message.SearchOptions{Query: "hello", From: "bob"})
	if err != nil || len(fromRes.Messages) != 2 || fromRes.Messages[0].ID != treeInA.ID || fromRes.Messages[1].ID != m2.ID {
		t.Fatalf("from=bob search mismatch: res=%+v err=%v", fromRes, err)
	}
	imgRes, err := msgStore.SearchChannelMessages(chA, message.SearchOptions{Query: "hello", Has: "image"})
	if err != nil || len(imgRes.Messages) != 1 || imgRes.Messages[0].ID != m2.ID {
		t.Fatalf("has=image search mismatch: res=%+v err=%v", imgRes, err)
	}

	// 7. Expiration filter (NotBefore excludes expiredMsg even before PruneExpired runs).
	expRes, err := msgStore.SearchChannelMessages(chA, message.SearchOptions{Query: "needle", NotBefore: expiredMsg.CreatedAt.Add(time.Millisecond)})
	if err != nil || len(expRes.Messages) != 0 {
		t.Fatalf("expected expired message excluded, got res=%+v err=%v", expRes, err)
	}
	// Exact cutoff boundary keeps message created at NotBefore.
	keepRes, err := msgStore.SearchChannelMessages(chA, message.SearchOptions{Query: "needle", NotBefore: expiredMsg.CreatedAt})
	if err != nil || len(keepRes.Messages) != 1 || keepRes.Messages[0].ID != expiredMsg.ID {
		t.Fatalf("expected message at exact NotBefore kept, got res=%+v err=%v", keepRes, err)
	}

	// 8. Direct message search: symmetric, isolated, deleted/expired excluded, from filter, literal special chars.
	dmResA, err := msgStore.SearchDirectMessages("alice", "bob", message.SearchOptions{Query: "hello", NotBefore: dm1.CreatedAt})
	if err != nil {
		t.Fatalf("SearchDirectMessages alice-bob failed: %v", err)
	}
	if len(dmResA.Messages) != 2 || dmResA.Messages[0].ID != dm2.ID || dmResA.Messages[1].ID != dm1.ID {
		t.Fatalf("DM search mismatch: %+v", dmResA.Messages)
	}
	dmResB, err := msgStore.SearchDirectMessages("bob", "alice", message.SearchOptions{Query: "hello", NotBefore: dm1.CreatedAt})
	if err != nil || len(dmResB.Messages) != 2 || dmResB.Messages[0].ID != dm2.ID || dmResB.Messages[1].ID != dm1.ID {
		t.Fatalf("symmetric DM search mismatch: res=%+v err=%v", dmResB, err)
	}
	dmLiteral, err := msgStore.SearchDirectMessages("alice", "bob", message.SearchOptions{Query: `50%_ok\`})
	if err != nil || len(dmLiteral.Messages) != 1 || dmLiteral.Messages[0].ID != dm1.ID {
		t.Fatalf("DM literal special char search mismatch: res=%+v err=%v", dmLiteral, err)
	}
	dmFromBob, err := msgStore.SearchDirectMessages("alice", "bob", message.SearchOptions{Query: "hello", From: "bob", Has: "image"})
	if err != nil || len(dmFromBob.Messages) != 1 || dmFromBob.Messages[0].ID != dm2.ID {
		t.Fatalf("DM from=bob has=image mismatch: res=%+v err=%v", dmFromBob, err)
	}
	dmThirdFrom, err := msgStore.SearchDirectMessages("alice", "bob", message.SearchOptions{Query: "hello", From: "charlie"})
	if err != nil || len(dmThirdFrom.Messages) != 0 {
		t.Fatalf("expected empty result for third-party from in DM store search, got %+v err=%v", dmThirdFrom, err)
	}
	if _, err := msgStore.SearchDirectMessages("alice", "bob", message.SearchOptions{Query: "hello", Before: dmOther.ID}); !errors.Is(err, message.ErrInvalidCursor) {
		t.Fatalf("expected ErrInvalidCursor for cross-DM before cursor, got %v", err)
	}
	if _, err := msgStore.SearchDirectMessages("alice", "bob", message.SearchOptions{Query: "hello", Before: m1.ID}); !errors.Is(err, message.ErrInvalidCursor) {
		t.Fatalf("expected ErrInvalidCursor for channel cursor in DM search, got %v", err)
	}
}

func runMessageReactionsContract(t *testing.T, msgStore message.MessageStore, advanceClock func(time.Duration)) {
	t.Helper()

	msg1, _, err := msgStore.Create(message.CreateInput{
		ClientMsgID:    "bbbbbbb1-1111-4111-8111-111111111111",
		Scope:          message.ScopeChannel,
		ChannelID:      "react-room",
		SenderIdentity: "alice",
		Body:           "react target 1",
	})
	if err != nil {
		t.Fatalf("Create msg1 failed: %v", err)
	}
	msg2, _, err := msgStore.Create(message.CreateInput{
		ClientMsgID:    "bbbbbbb2-2222-4222-8222-222222222222",
		Scope:          message.ScopeChannel,
		ChannelID:      "react-room",
		SenderIdentity: "bob",
		Body:           "react target 2",
	})
	if err != nil {
		t.Fatalf("Create msg2 failed: %v", err)
	}
	dmMsg, _, err := msgStore.Create(message.CreateInput{
		ClientMsgID:       "bbbbbbb3-3333-4333-8333-333333333333",
		Scope:             message.ScopeDirect,
		SenderIdentity:    "alice",
		RecipientIdentity: "bob",
		Body:              "dm react target",
	})
	if err != nil {
		t.Fatalf("Create dmMsg failed: %v", err)
	}

	// Idempotent add: adding twice changes only once and keeps count == 1.
	r1, err := msgStore.AddReaction(message.ReactionInput{
		MessageID: msg1.ID, Scope: message.ScopeChannel, ChannelID: "react-room",
		Identity: "alice", Emoji: "👍",
	})
	if err != nil || !r1.Changed || r1.Count != 1 {
		t.Fatalf("first AddReaction failed: %+v err=%v", r1, err)
	}
	r2, err := msgStore.AddReaction(message.ReactionInput{
		MessageID: msg1.ID, Scope: message.ScopeChannel, ChannelID: "react-room",
		Identity: "alice", Emoji: "👍",
	})
	if err != nil || r2.Changed || r2.Count != 1 {
		t.Fatalf("duplicate AddReaction should be idempotent: %+v err=%v", r2, err)
	}

	// Wrong channel / scope returns ErrNotFound.
	if _, err := msgStore.AddReaction(message.ReactionInput{
		MessageID: msg1.ID, Scope: message.ScopeChannel, ChannelID: "wrong-room",
		Identity: "bob", Emoji: "👍",
	}); !errors.Is(err, message.ErrNotFound) {
		t.Fatalf("expected ErrNotFound for wrong channel, got %v", err)
	}
	if _, err := msgStore.AddReaction(message.ReactionInput{
		MessageID: dmMsg.ID, Scope: message.ScopeDirect, IdentityA: "alice", IdentityB: "carol",
		Identity: "carol", Emoji: "👍",
	}); !errors.Is(err, message.ErrNotFound) {
		t.Fatalf("expected ErrNotFound for third-party DM reaction, got %v", err)
	}

	// Invalid emoji returns ErrInvalidInput.
	if _, err := msgStore.AddReaction(message.ReactionInput{
		MessageID: msg1.ID, Scope: message.ScopeChannel, ChannelID: "react-room",
		Identity: "bob", Emoji: "not-emoji",
	}); !errors.Is(err, message.ErrInvalidInput) {
		t.Fatalf("expected ErrInvalidInput for plain text, got %v", err)
	}

	// Batch loading across multiple messages with viewer-specific reacted_by_me and deterministic ordering.
	advanceClock(time.Second)
	if _, err := msgStore.AddReaction(message.ReactionInput{
		MessageID: msg1.ID, Scope: message.ScopeChannel, ChannelID: "react-room",
		Identity: "bob", Emoji: "🔥",
	}); err != nil {
		t.Fatalf("AddReaction 🔥 failed: %v", err)
	}
	if _, err := msgStore.AddReaction(message.ReactionInput{
		MessageID: msg2.ID, Scope: message.ScopeChannel, ChannelID: "react-room",
		Identity: "bob", Emoji: "❤️",
	}); err != nil {
		t.Fatalf("AddReaction ❤️ on msg2 failed: %v", err)
	}
	batchAlice, err := msgStore.GetReactionsBatch([]string{msg1.ID, msg2.ID, "missing-id"}, "alice")
	if err != nil {
		t.Fatalf("GetReactionsBatch alice failed: %v", err)
	}
	if len(batchAlice[msg1.ID]) != 2 ||
		batchAlice[msg1.ID][0].Emoji != "👍" || batchAlice[msg1.ID][0].Count != 1 || !batchAlice[msg1.ID][0].ReactedByMe ||
		batchAlice[msg1.ID][1].Emoji != "🔥" || batchAlice[msg1.ID][1].Count != 1 || batchAlice[msg1.ID][1].ReactedByMe {
		t.Fatalf("unexpected batchAlice[msg1]: %+v", batchAlice[msg1.ID])
	}
	if len(batchAlice[msg2.ID]) != 1 || batchAlice[msg2.ID][0].ReactedByMe {
		t.Fatalf("unexpected batchAlice[msg2]: %+v", batchAlice[msg2.ID])
	}

	// Concurrent double-add: exactly one caller wins (Changed == true), final count == 1.
	const workers = 6
	addResCh := make(chan message.ReactionResult, workers)
	addErrCh := make(chan error, workers)
	for range workers {
		go func() {
			r, e := msgStore.AddReaction(message.ReactionInput{
				MessageID: msg1.ID, Scope: message.ScopeChannel, ChannelID: "react-room",
				Identity: "carol", Emoji: "🎉",
			})
			addResCh <- r
			addErrCh <- e
		}()
	}
	changedCount := 0
	for i := range workers {
		if e := <-addErrCh; e != nil {
			t.Fatalf("concurrent AddReaction[%d] failed: %v", i, e)
		}
		if (<-addResCh).Changed {
			changedCount++
		}
	}
	if changedCount != 1 {
		t.Fatalf("expected exactly 1 Changed=true across concurrent adds, got %d", changedCount)
	}

	// Concurrent double-remove: exactly one caller wins (Changed == true), final count == 0.
	remResCh := make(chan message.ReactionResult, workers)
	remErrCh := make(chan error, workers)
	for range workers {
		go func() {
			r, e := msgStore.RemoveReaction(message.ReactionInput{
				MessageID: msg1.ID, Scope: message.ScopeChannel, ChannelID: "react-room",
				Identity: "carol", Emoji: "🎉",
			})
			remResCh <- r
			remErrCh <- e
		}()
	}
	remChangedCount := 0
	for i := range workers {
		if e := <-remErrCh; e != nil {
			t.Fatalf("concurrent RemoveReaction[%d] failed: %v", i, e)
		}
		if (<-remResCh).Changed {
			remChangedCount++
		}
	}
	if remChangedCount != 1 {
		t.Fatalf("expected exactly 1 Changed=true across concurrent removes, got %d", remChangedCount)
	}

	// Distinct emoji cap: 20 distinct emoji allowed; 21st rejected; adding another user to existing emoji succeeds!
	capMsg, _, err := msgStore.Create(message.CreateInput{
		ClientMsgID:    "bbbbbbb4-4444-4444-8444-444444444444",
		Scope:          message.ScopeChannel,
		ChannelID:      "react-room",
		SenderIdentity: "alice",
		Body:           "cap target",
	})
	if err != nil {
		t.Fatalf("Create capMsg failed: %v", err)
	}
	capEmojis := []string{
		"😀", "😃", "😄", "😁", "😆", "😅", "🤣", "😂", "🙂", "😉",
		"😊", "😇", "🥰", "😍", "🤩", "😘", "😗", "😚", "😙", "😋",
	}
	for _, em := range capEmojis {
		if _, err := msgStore.AddReaction(message.ReactionInput{
			MessageID: capMsg.ID, Scope: message.ScopeChannel, ChannelID: "react-room",
			Identity: "alice", Emoji: em,
		}); err != nil {
			t.Fatalf("AddReaction(%s) within cap failed: %v", em, err)
		}
	}
	if _, err := msgStore.AddReaction(message.ReactionInput{
		MessageID: capMsg.ID, Scope: message.ScopeChannel, ChannelID: "react-room",
		Identity: "bob", Emoji: "😛",
	}); !errors.Is(err, message.ErrReactionLimitExceeded) {
		t.Fatalf("expected ErrReactionLimitExceeded for 21st emoji, got %v", err)
	}
	existingRes, err := msgStore.AddReaction(message.ReactionInput{
		MessageID: capMsg.ID, Scope: message.ScopeChannel, ChannelID: "react-room",
		Identity: "bob", Emoji: capEmojis[0],
	})
	if err != nil || !existingRes.Changed || existingRes.Count != 2 {
		t.Fatalf("adding existing emoji at 20-distinct cap must succeed: %+v err=%v", existingRes, err)
	}

	// Deleting a message removes its reactions and subsequent reactions return ErrNotFound.
	if _, err := msgStore.Delete(message.DeleteInput{
		ID: msg1.ID, Scope: message.ScopeChannel, ChannelID: "react-room",
	}); err != nil {
		t.Fatalf("Delete msg1 failed: %v", err)
	}
	afterDel, err := msgStore.GetReactionsBatch([]string{msg1.ID}, "alice")
	if err != nil || len(afterDel[msg1.ID]) != 0 {
		t.Fatalf("expected deleted message reactions cleared, got %+v err=%v", afterDel, err)
	}
	if _, err := msgStore.AddReaction(message.ReactionInput{
		MessageID: msg1.ID, Scope: message.ScopeChannel, ChannelID: "react-room",
		Identity: "alice", Emoji: "👍",
	}); !errors.Is(err, message.ErrNotFound) {
		t.Fatalf("expected ErrNotFound reacting to deleted msg, got %v", err)
	}
	if _, err := msgStore.RemoveReaction(message.ReactionInput{
		MessageID: msg1.ID, Scope: message.ScopeChannel, ChannelID: "react-room",
		Identity: "alice", Emoji: "👍",
	}); !errors.Is(err, message.ErrNotFound) {
		t.Fatalf("expected ErrNotFound removing reaction on deleted msg, got %v", err)
	}

	// Retention cleanup removes reactions along with pruned messages.
	advanceClock(2 * time.Hour)
	time.Sleep(5 * time.Millisecond)
	keptMsg, _, err := msgStore.Create(message.CreateInput{
		ClientMsgID:    "bbbbbbb5-5555-4555-8555-555555555555",
		Scope:          message.ScopeChannel,
		ChannelID:      "react-room",
		SenderIdentity: "alice",
		Body:           "fresh msg",
	})
	if err != nil {
		t.Fatalf("Create keptMsg failed: %v", err)
	}
	if _, err := msgStore.AddReaction(message.ReactionInput{
		MessageID: keptMsg.ID, Scope: message.ScopeChannel, ChannelID: "react-room",
		Identity: "alice", Emoji: "⭐",
	}); err != nil {
		t.Fatalf("AddReaction keptMsg failed: %v", err)
	}
	pruned, err := msgStore.PruneExpired(keptMsg.CreatedAt)
	if err != nil || pruned == 0 {
		t.Fatalf("PruneExpired failed: pruned=%d err=%v", pruned, err)
	}
	afterPrune, err := msgStore.GetReactionsBatch([]string{msg2.ID, capMsg.ID, keptMsg.ID}, "alice")
	if err != nil {
		t.Fatalf("GetReactionsBatch after prune failed: %v", err)
	}
	if len(afterPrune[msg2.ID]) != 0 || len(afterPrune[capMsg.ID]) != 0 {
		t.Fatalf("expected pruned message reactions removed, got %+v", afterPrune)
	}
	if len(afterPrune[keptMsg.ID]) != 1 || afterPrune[keptMsg.ID][0].Emoji != "⭐" {
		t.Fatalf("expected keptMsg reaction preserved, got %+v", afterPrune[keptMsg.ID])
	}
}

func runMessageEditDeleteContract(t *testing.T, msgStore message.MessageStore, advanceClock func(time.Duration)) {
	t.Helper()
	chMsg, _, err := msgStore.Create(message.CreateInput{
		ClientMsgID:       "aaaaaaa1-1111-4111-8111-111111111111",
		Scope:             message.ScopeChannel,
		ChannelID:         "edit-room",
		SenderIdentity:    "alice",
		Body:              "original body",
		AttachmentIDs:     []string{"att_shared_1"},
		MentionIdentities: []string{"bob"},
		MentionAll:        true,
	})
	if err != nil {
		t.Fatalf("Create chMsg failed: %v", err)
	}
	treeMsgs, _, err := msgStore.CreateTreeBroadcast(message.TreeBroadcastInput{
		ClientMsgID:      "aaaaaaa2-2222-4222-8222-222222222222",
		RootChannelID:    "edit-room",
		TargetChannelIDs: []string{"edit-room", "edit-child"},
		SenderIdentity:   "alice",
		Body:             "tree body",
		AttachmentIDs:    []string{"att_shared_1"},
	})
	if err != nil || len(treeMsgs) != 2 {
		t.Fatalf("CreateTreeBroadcast failed: len=%d err=%v", len(treeMsgs), err)
	}
	dmMsg, _, err := msgStore.Create(message.CreateInput{
		ClientMsgID:       "aaaaaaa3-3333-4333-8333-333333333333",
		Scope:             message.ScopeDirect,
		SenderIdentity:    "alice",
		RecipientIdentity: "bob",
		Body:              "dm before edit",
	})
	if err != nil {
		t.Fatalf("Create dmMsg failed: %v", err)
	}

	// Get returns exact message; missing returns ErrNotFound.
	got, err := msgStore.Get(chMsg.ID)
	if err != nil || got.Body != "original body" || got.EditedAt != nil || got.DeletedAt != nil {
		t.Fatalf("Get chMsg unexpected: %+v err=%v", got, err)
	}
	if _, err := msgStore.Get("msg-does-not-exist"); !errors.Is(err, message.ErrNotFound) {
		t.Fatalf("expected ErrNotFound for missing message, got %v", err)
	}

	// Wrong channel / wrong conversation returns ErrNotFound.
	if _, err := msgStore.Update(message.UpdateInput{
		ID: chMsg.ID, Scope: message.ScopeChannel, ChannelID: "wrong-room", Body: "x",
	}); !errors.Is(err, message.ErrNotFound) {
		t.Fatalf("expected ErrNotFound for wrong channel Update, got %v", err)
	}
	if _, err := msgStore.Delete(message.DeleteInput{
		ID: dmMsg.ID, Scope: message.ScopeDirect, IdentityA: "alice", IdentityB: "charlie",
	}); !errors.Is(err, message.ErrNotFound) {
		t.Fatalf("expected ErrNotFound for wrong DM pair Delete, got %v", err)
	}

	// Edit preserves seq/attachments and sets edited_at; clearing mentions works.
	advanceClock(time.Second)
	clearMentions := []string{}
	clearAll := false
	edited, err := msgStore.Update(message.UpdateInput{
		ID:                chMsg.ID,
		Scope:             message.ScopeChannel,
		ChannelID:         "edit-room",
		Body:              "edited body",
		MentionIdentities: &clearMentions,
		MentionAll:        &clearAll,
	})
	if err != nil {
		t.Fatalf("Update chMsg failed: %v", err)
	}
	if edited.Body != "edited body" || edited.Seq != chMsg.Seq || edited.EditedAt == nil || edited.MentionAll || len(edited.MentionIdentities) != 0 || len(edited.AttachmentIDs) != 1 {
		t.Fatalf("unexpected edited chMsg: %+v", edited)
	}

	// DM mention_all=true rejected on Update.
	trueVal := true
	if _, err := msgStore.Update(message.UpdateInput{
		ID: dmMsg.ID, Scope: message.ScopeDirect, IdentityA: "alice", IdentityB: "bob", Body: "bad dm", MentionAll: &trueVal,
	}); !errors.Is(err, message.ErrInvalidInput) {
		t.Fatalf("expected ErrInvalidInput for DM Update mention_all=true, got %v", err)
	}

	// Valid DM Update updates body and conversation preview.
	dmEdited, err := msgStore.Update(message.UpdateInput{
		ID: dmMsg.ID, Scope: message.ScopeDirect, IdentityA: "alice", IdentityB: "bob", Body: "dm after edit",
	})
	if err != nil || dmEdited.Body != "dm after edit" || dmEdited.EditedAt == nil {
		t.Fatalf("Update dmMsg failed: %+v err=%v", dmEdited, err)
	}

	// Read cursor before deletion stays valid after deletion.
	if _, err := msgStore.SetReadCursor("bob", "edit-room", chMsg.ID); err != nil {
		t.Fatalf("SetReadCursor before delete failed: %v", err)
	}

	// Delete chMsg: leaves tombstone, clears body/mentions/attachments, keeps shared attachment ref alive via treeMsgs.
	delRes, err := msgStore.Delete(message.DeleteInput{
		ID: chMsg.ID, Scope: message.ScopeChannel, ChannelID: "edit-room",
	})
	if err != nil || delRes.AlreadyDeleted || delRes.Message.DeletedAt == nil || delRes.Message.Body != "" ||
		len(delRes.Message.AttachmentIDs) != 0 || len(delRes.ClearedAttachmentIDs) != 1 || delRes.ClearedAttachmentIDs[0] != "att_shared_1" {
		t.Fatalf("Delete chMsg unexpected: %+v err=%v", delRes, err)
	}
	if ref, err := msgStore.HasAttachmentReference("att_shared_1"); err != nil || !ref {
		t.Fatalf("expected shared attachment still referenced by tree copies, ref=%v err=%v", ref, err)
	}

	// Repeat delete is idempotent.
	delRes2, err := msgStore.Delete(message.DeleteInput{
		ID: chMsg.ID, Scope: message.ScopeChannel, ChannelID: "edit-room",
	})
	if err != nil || !delRes2.AlreadyDeleted || len(delRes2.ClearedAttachmentIDs) != 0 || !delRes2.Message.DeletedAt.Equal(*delRes.Message.DeletedAt) {
		t.Fatalf("repeat Delete chMsg unexpected: %+v err=%v", delRes2, err)
	}

	// Editing a deleted message returns ErrMessageDeleted.
	if _, err := msgStore.Update(message.UpdateInput{
		ID: chMsg.ID, Scope: message.ScopeChannel, ChannelID: "edit-room", Body: "resurrect",
	}); !errors.Is(err, message.ErrMessageDeleted) {
		t.Fatalf("expected ErrMessageDeleted, got %v", err)
	}

	// Deleting both tree copies releases the shared attachment reference.
	for _, tm := range treeMsgs {
		if _, err := msgStore.Delete(message.DeleteInput{
			ID: tm.ID, Scope: message.ScopeChannel, ChannelID: tm.ChannelID,
		}); err != nil {
			t.Fatalf("delete tree copy %s failed: %v", tm.ID, err)
		}
	}
	if ref, err := msgStore.HasAttachmentReference("att_shared_1"); err != nil || ref {
		t.Fatalf("expected shared attachment unreferenced after all deletes, ref=%v err=%v", ref, err)
	}

	// Read cursor and unread count remain consistent around tombstones.
	rcAfter, err := msgStore.GetReadCursor("bob", "edit-room")
	if err != nil || rcAfter.LastReadMessageID != chMsg.ID || rcAfter.LastReadSeq != chMsg.Seq || rcAfter.UnreadCount != 1 {
		t.Fatalf("read cursor inconsistent after delete: %+v err=%v", rcAfter, err)
	}

	// Delete DM clears preview and preserves seq/id.
	if _, err := msgStore.Delete(message.DeleteInput{
		ID: dmMsg.ID, Scope: message.ScopeDirect, IdentityA: "bob", IdentityB: "alice",
	}); err != nil {
		t.Fatalf("Delete dmMsg failed: %v", err)
	}
	dmReloaded, err := msgStore.Get(dmMsg.ID)
	if err != nil || dmReloaded.Body != "" || dmReloaded.DeletedAt == nil || message.FormatDirectMessagePreview(dmReloaded) != "" {
		t.Fatalf("reloaded deleted DM unexpected: %+v err=%v", dmReloaded, err)
	}

	// Concurrent double-Delete: exactly one returns AlreadyDeleted=false with cleared attachments,
	// both succeed and agree on DeletedAt (guarding against READ COMMITTED duplicate events).
	raceDelMsg, _, err := msgStore.Create(message.CreateInput{
		ClientMsgID:    "aaaaaaa4-4444-4444-8444-444444444444",
		Scope:          message.ScopeChannel,
		ChannelID:      "edit-room",
		SenderIdentity: "alice",
		Body:           "race delete body",
		AttachmentIDs:  []string{"att_race_1"},
	})
	if err != nil {
		t.Fatalf("Create raceDelMsg failed: %v", err)
	}
	delResCh := make(chan message.DeleteResult, 2)
	delErrCh := make(chan error, 2)
	for range 2 {
		go func() {
			r, e := msgStore.Delete(message.DeleteInput{
				ID: raceDelMsg.ID, Scope: message.ScopeChannel, ChannelID: "edit-room",
			})
			delResCh <- r
			delErrCh <- e
		}()
	}
	var firstDel, secondDel message.DeleteResult
	for i := range 2 {
		if e := <-delErrCh; e != nil {
			t.Fatalf("concurrent Delete[%d] failed: %v", i, e)
		}
		if i == 0 {
			firstDel = <-delResCh
		} else {
			secondDel = <-delResCh
		}
	}
	if firstDel.AlreadyDeleted == secondDel.AlreadyDeleted {
		t.Fatalf("expected exactly one concurrent Delete to win: first=%+v second=%+v", firstDel, secondDel)
	}
	if firstDel.Message.DeletedAt == nil || secondDel.Message.DeletedAt == nil || !firstDel.Message.DeletedAt.Equal(*secondDel.Message.DeletedAt) {
		t.Fatalf("concurrent Deletes disagreed on deleted_at: first=%+v second=%+v", firstDel, secondDel)
	}
	winner, loser := firstDel, secondDel
	if winner.AlreadyDeleted {
		winner, loser = loser, winner
	}
	if len(winner.ClearedAttachmentIDs) != 1 || winner.ClearedAttachmentIDs[0] != "att_race_1" || len(loser.ClearedAttachmentIDs) != 0 {
		t.Fatalf("unexpected ClearedAttachmentIDs across concurrent Deletes: winner=%+v loser=%+v", winner, loser)
	}

	// Concurrent Update + Delete: final persisted state must always be a clean tombstone.
	raceUpdMsg, _, err := msgStore.Create(message.CreateInput{
		ClientMsgID:    "aaaaaaa5-5555-4555-8555-555555555555",
		Scope:          message.ScopeChannel,
		ChannelID:      "edit-room",
		SenderIdentity: "alice",
		Body:           "race update body",
	})
	if err != nil {
		t.Fatalf("Create raceUpdMsg failed: %v", err)
	}
	done := make(chan error, 2)
	go func() {
		_, e := msgStore.Delete(message.DeleteInput{
			ID: raceUpdMsg.ID, Scope: message.ScopeChannel, ChannelID: "edit-room",
		})
		done <- e
	}()
	go func() {
		_, e := msgStore.Update(message.UpdateInput{
			ID: raceUpdMsg.ID, Scope: message.ScopeChannel, ChannelID: "edit-room", Body: "concurrent edit",
		})
		if errors.Is(e, message.ErrMessageDeleted) {
			e = nil
		}
		done <- e
	}()
	for i := range 2 {
		if e := <-done; e != nil {
			t.Fatalf("concurrent Update+Delete op[%d] failed: %v", i, e)
		}
	}
	finalState, err := msgStore.Get(raceUpdMsg.ID)
	if err != nil || finalState.DeletedAt == nil || finalState.Body != "" || finalState.EditedAt != nil {
		t.Fatalf("final state after concurrent Update+Delete must be clean tombstone: %+v err=%v", finalState, err)
	}
}

func TestMigrateV2ToV3_SQLitePreservesMessages(t *testing.T) {
	ctx := context.Background()
	dbPath := filepath.Join(t.TempDir(), "v2.db")
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatalf("sql.Open: %v", err)
	}
	defer func() { _ = db.Close() }()

	// Simulate a pre-v3 schema (messages table without mention_identities_json / mention_all).
	stmts := []string{
		`CREATE TABLE schema_migrations (version INTEGER PRIMARY KEY, name TEXT NOT NULL, applied_at TEXT NOT NULL)`,
		`CREATE TABLE channels (
			id TEXT PRIMARY KEY,
			parent_id TEXT NULL REFERENCES channels(id),
			name TEXT NOT NULL,
			description TEXT NOT NULL DEFAULT '',
			position INTEGER NOT NULL DEFAULT 0,
			max_users INTEGER NOT NULL DEFAULT 0,
			temporary INTEGER NOT NULL DEFAULT 0,
			password_hash TEXT NOT NULL DEFAULT '',
			audio_profile TEXT NOT NULL DEFAULT 'voice',
			allow_screen_share INTEGER NOT NULL DEFAULT 0,
			allow_video INTEGER NOT NULL DEFAULT 0,
			room_name TEXT NOT NULL,
			e2ee_enabled INTEGER NOT NULL DEFAULT 0,
			e2ee_mode TEXT NOT NULL DEFAULT 'none',
			created_at TEXT NOT NULL
		)`,
		`CREATE TABLE messages (
			seq INTEGER PRIMARY KEY,
			id TEXT NOT NULL UNIQUE,
			client_msg_id TEXT NOT NULL,
			scope TEXT NOT NULL,
			channel_id TEXT NOT NULL DEFAULT '',
			sender_identity TEXT NOT NULL,
			sender_display_name TEXT NOT NULL DEFAULT '',
			recipient_identity TEXT NOT NULL DEFAULT '',
			body TEXT NOT NULL DEFAULT '',
			format TEXT NOT NULL DEFAULT 'plain',
			reply_to_id TEXT NOT NULL DEFAULT '',
			tree_root_id TEXT NOT NULL DEFAULT '',
			attachment_ids_json TEXT NOT NULL DEFAULT '',
			created_at TEXT NOT NULL
		)`,
		`CREATE TABLE message_read_cursors (
			identity TEXT NOT NULL,
			channel_id TEXT NOT NULL,
			last_read_message_id TEXT NOT NULL,
			updated_at TEXT NOT NULL,
			PRIMARY KEY (identity, channel_id)
		)`,
		`CREATE TABLE dm_read_cursors (
			identity TEXT NOT NULL,
			peer_identity TEXT NOT NULL,
			last_read_message_id TEXT NOT NULL,
			updated_at TEXT NOT NULL,
			PRIMARY KEY (identity, peer_identity)
		)`,
		`INSERT INTO schema_migrations (version, name, applied_at) VALUES (1, 'initial_schema', '2026-06-01T00:00:00Z')`,
		`INSERT INTO schema_migrations (version, name, applied_at) VALUES (2, 'add_dm_read_cursors', '2026-06-02T00:00:00Z')`,
		`INSERT INTO messages (seq, id, client_msg_id, scope, channel_id, sender_identity, body, format, created_at)
		 VALUES (1, 'msg-legacy-1', '11111111-1111-4111-8111-111111111111', 'channel', 'root', 'alice', 'legacy msg', 'plain', '2026-06-02T12:00:00Z')`,
	}
	for _, stmt := range stmts {
		if _, err := db.ExecContext(ctx, stmt); err != nil {
			t.Fatalf("setup v2 stmt failed: %v", err)
		}
	}

	if err := migrate.Up(ctx, db, sqlstore.DialectSQLite); err != nil {
		t.Fatalf("migrate.Up v2->v3 failed: %v", err)
	}
	if err := migrate.Up(ctx, db, sqlstore.DialectSQLite); err != nil {
		t.Fatalf("idempotent migrate.Up v3 failed: %v", err)
	}
	ver, err := migrate.AppliedVersion(ctx, db)
	if err != nil || ver != migrate.CurrentVersion() {
		t.Fatalf("expected AppliedVersion=%d, got %d (err=%v)", migrate.CurrentVersion(), ver, err)
	}

	ms := sqlstore.NewMessageStore(db, sqlstore.DialectSQLite, nil)
	res, err := ms.ListChannelMessages("root", message.ListOptions{})
	if err != nil || len(res.Messages) != 1 {
		t.Fatalf("ListChannelMessages after v3 migration failed: %+v err=%v", res, err)
	}
	if res.Messages[0].ID != "msg-legacy-1" || res.Messages[0].Body != "legacy msg" || res.Messages[0].MentionAll || len(res.Messages[0].MentionIdentities) != 0 {
		t.Fatalf("unexpected legacy message after v3 migration: %+v", res.Messages[0])
	}
}

func TestStoreContracts_Memory(t *testing.T) {
	runMessageEditDeleteContract(t, message.NewMemoryStore(), func(time.Duration) {})
	runMessageReactionsContract(t, message.NewMemoryStore(), func(time.Duration) {})
	now := time.Date(2026, 6, 1, 12, 0, 0, 0, time.UTC)
	runMessageSearchContract(t, message.NewMemoryStore(), func(d time.Duration) { now = now.Add(d) })
}

func TestStoreContracts_JSON(t *testing.T) {
	runStoreContractSuite(t, newJSONSuite(t))
}

func TestStoreContracts_SQLite(t *testing.T) {
	runStoreContractSuite(t, newSQLiteSuite(t))
}

func TestStoreContracts_Postgres(t *testing.T) {
	dsn := strings.TrimSpace(os.Getenv("MUMBO_TEST_POSTGRES_DSN"))
	if dsn == "" {
		t.Skip("MUMBO_TEST_POSTGRES_DSN not set; skipping PostgreSQL integration contract test")
	}

	ctx := context.Background()
	bundle, err := postgres.Open(ctx, dsn)
	if err != nil {
		t.Fatalf("postgres.Open: %v", err)
	}

	// Clean tables before running contract test so re-runs are isolated.
	for _, table := range []string{
		"message_reactions",
		"dm_read_cursors",
		"message_read_cursors",
		"messages",
		"channel_acls",
		"admin_sessions",
		"audit_entries",
		"policy_allowlist_entries",
		"policy_allowlist_meta",
		"policy_bans",
		"channels",
		"legacy_imports",
	} {
		if _, err := bundle.DB().ExecContext(ctx, "DELETE FROM "+table); err != nil {
			_ = bundle.Close()
			t.Fatalf("clean table %s: %v", table, err)
		}
	}

	// Verify idempotent migrations.
	if err := migrate.Up(ctx, bundle.DB(), sqlstore.DialectPostgres); err != nil {
		_ = bundle.Close()
		t.Fatalf("idempotent postgres migrate.Up: %v", err)
	}

	now := time.Date(2026, 6, 1, 12, 0, 0, 0, time.UTC)
	clk := func() time.Time { return now }

	runStoreContractSuite(t, storeSuite{
		name:          "postgres",
		channels:      bundle.ChannelPersistence(),
		policy:        bundle.PolicyStore(clk),
		audit:         bundle.AuditStore(clk),
		adminSessions: bundle.AdminSessionStore(clk),
		acls:          bundle.ACLStore(clk),
		messages:      bundle.MessageStore(clk),
		advanceClock:  func(d time.Duration) { now = now.Add(d) },
		cleanup:       func() { _ = bundle.Close() },
	})
}

func TestDialectRebindAndRedactDSN(t *testing.T) {
	q := "SELECT * FROM t WHERE a = ? AND b = '?' AND c = ?"
	if got := sqlstore.DialectSQLite.Rebind(q); got != q {
		t.Fatalf("sqlite rebind altered query: %q", got)
	}
	wantPG := "SELECT * FROM t WHERE a = $1 AND b = '?' AND c = $2"
	if got := sqlstore.DialectPostgres.Rebind(q); got != wantPG {
		t.Fatalf("postgres rebind got %q, want %q", got, wantPG)
	}

	redactedURL := sqlstore.RedactDSN("postgres://admin:supersecret@db.internal:5432/mumbo?sslmode=require&password=abc")
	if strings.Contains(redactedURL, "supersecret") || strings.Contains(redactedURL, "abc") {
		t.Fatalf("RedactDSN leaked URL secret: %q", redactedURL)
	}

	redactedKV := sqlstore.RedactDSN("host=localhost user=mumbo password=mysecret dbname=mumbo")
	if strings.Contains(redactedKV, "mysecret") {
		t.Fatalf("RedactDSN leaked KV secret: %q", redactedKV)
	}

	redactedMalformed := sqlstore.RedactDSN("postgres://admin:supersecret@db.internal:badport%/mumbo")
	if strings.Contains(redactedMalformed, "supersecret") || redactedMalformed != "<redacted-dsn>" {
		t.Fatalf("RedactDSN leaked malformed URL secret: %q", redactedMalformed)
	}
}

func TestSQLiteListChannelReadCursorsExcludesMixer(t *testing.T) {
	ctx := context.Background()
	bundle, err := sqlite.Open(ctx, filepath.Join(t.TempDir(), "mumbo.db"))
	if err != nil {
		t.Fatalf("sqlite.Open: %v", err)
	}
	defer func() { _ = bundle.Close() }()
	store := bundle.MessageStore(func() time.Time { return time.Date(2026, 6, 1, 12, 0, 0, 0, time.UTC) })
	msg, _, err := store.Create(message.CreateInput{
		ClientMsgID:    "33333333-3333-4333-8333-333333333333",
		Scope:          message.ScopeChannel,
		ChannelID:      "root",
		SenderIdentity: "alice",
		Body:           "hello",
		Format:         message.FormatPlain,
	})
	if err != nil {
		t.Fatalf("Create: %v", err)
	}
	if _, err := store.SetReadCursor("alice", "root", msg.ID); err != nil {
		t.Fatalf("SetReadCursor: %v", err)
	}
	// Simulate a legacy/imported row for the mixer identity.
	if _, err := bundle.DB().ExecContext(ctx, `INSERT INTO message_read_cursors (identity, channel_id, last_read_message_id, last_read_seq, updated_at) VALUES (?, ?, ?, ?, ?)`,
		"mumbo-mixer", "root", msg.ID, msg.Seq, time.Date(2026, 6, 1, 12, 0, 1, 0, time.UTC).Format(time.RFC3339Nano)); err != nil {
		t.Fatalf("insert raw mixer cursor: %v", err)
	}
	cursors, err := store.ListChannelReadCursors("root")
	if err != nil || len(cursors) != 1 || cursors[0].Identity != "alice" {
		t.Fatalf("ListChannelReadCursors = %+v err=%v", cursors, err)
	}
}
