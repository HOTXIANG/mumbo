package migrate_test

import (
	"context"
	"net/netip"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/acl"
	"github.com/mumbo-org/mumbo/server/internal/audit"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/message"
	"github.com/mumbo-org/mumbo/server/internal/policy"
	"github.com/mumbo-org/mumbo/server/internal/storage/migrate"
	"github.com/mumbo-org/mumbo/server/internal/storage/sqlite"
)

func TestImportLegacyJSON_RoundTripAndIdempotent(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()

	dataPath := filepath.Join(dir, "channels.json")
	policyPath := filepath.Join(dir, "policy.json")
	auditPath := filepath.Join(dir, "audit.jsonl")
	aclPath := filepath.Join(dir, "acls.json")
	msgPath := filepath.Join(dir, "messages.json")

	// 1. Seed legacy JSON stores.
	chPersist, err := channel.NewJSONFilePersistence(dataPath)
	if err != nil {
		t.Fatalf("NewJSONFilePersistence: %v", err)
	}
	chStore, err := channel.NewPersistentStore(chPersist)
	if err != nil {
		t.Fatalf("NewPersistentStore: %v", err)
	}
	parent, err := chStore.Create(channel.CreateRequest{
		ParentID:    channel.RootChannelID,
		Name:        "Ops",
		Description: "Protected ops room",
		Password:    "ops-secret-42",
	})
	if err != nil {
		t.Fatalf("create parent: %v", err)
	}
	child, err := chStore.Create(channel.CreateRequest{
		ParentID: parent.ID,
		Name:     "Oncall",
	})
	if err != nil {
		t.Fatalf("create child: %v", err)
	}

	polFile, err := policy.NewFileStore(policyPath)
	if err != nil {
		t.Fatalf("policy.NewFileStore: %v", err)
	}
	exp := time.Now().UTC().Add(2 * time.Hour)
	ban, err := polFile.CreateBan(ctx, policy.CreateBanInput{
		Identity:  "badactor",
		IPCIDR:    "198.51.100.7/32",
		Reason:    "legacy ban",
		ExpiresAt: &exp,
		CreatedBy: "legacy-admin",
	})
	if err != nil {
		t.Fatalf("CreateBan: %v", err)
	}
	if _, err := polFile.SetAllowlistMode(ctx, policy.SetAllowlistModeInput{Mode: policy.AllowlistModeEnforce}); err != nil {
		t.Fatalf("SetAllowlistMode: %v", err)
	}
	if _, _, _, err := polFile.UpsertAllowlistEntry(ctx, policy.UpsertAllowlistInput{
		Identity:  "alice",
		Note:      "founding member",
		CreatedBy: "legacy-admin",
	}); err != nil {
		t.Fatalf("UpsertAllowlistEntry: %v", err)
	}

	audFile, err := audit.NewJSONLStore(auditPath)
	if err != nil {
		t.Fatalf("audit.NewJSONLStore: %v", err)
	}
	if _, err := audFile.Append(ctx, audit.Entry{
		Actor:   "legacy-admin",
		Role:    "admin",
		Action:  "policy.ban.create",
		Target:  ban.ID,
		Outcome: "success",
	}); err != nil {
		t.Fatalf("Append audit 1: %v", err)
	}
	if _, err := audFile.Append(ctx, audit.Entry{
		Actor:   "legacy-admin",
		Role:    "admin",
		Action:  "channel.create",
		Target:  parent.ID,
		Outcome: "success",
	}); err != nil {
		t.Fatalf("Append audit 2: %v", err)
	}
	_ = audFile.Close()

	aclFile, err := acl.NewFileStore(aclPath)
	if err != nil {
		t.Fatalf("acl.NewFileStore: %v", err)
	}
	if _, err := aclFile.Put(ctx, acl.PutInput{
		ChannelID:        parent.ID,
		InheritParentACL: false,
		Rules: []acl.Rule{
			{ID: "r1", TargetType: acl.TargetEveryone, Allow: []acl.Permission{acl.PermEnter}},
		},
	}); err != nil {
		t.Fatalf("acl.Put: %v", err)
	}

	msgFile, err := message.NewJSONFileStore(msgPath)
	if err != nil {
		t.Fatalf("message.NewJSONFileStore: %v", err)
	}
	m1, _, err := msgFile.Create(message.CreateInput{
		ClientMsgID:    "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
		Scope:          message.ScopeChannel,
		ChannelID:      parent.ID,
		SenderIdentity: "alice",
		Body:           "legacy hello",
	})
	if err != nil {
		t.Fatalf("message.Create: %v", err)
	}
	if _, err := msgFile.SetReadCursor("alice", parent.ID, m1.ID); err != nil {
		t.Fatalf("SetReadCursor: %v", err)
	}

	// 2. Open SQLite and run legacy JSON import.
	bundle, err := sqlite.Open(ctx, filepath.Join(dir, "mumbo.db"))
	if err != nil {
		t.Fatalf("sqlite.Open: %v", err)
	}
	defer func() { _ = bundle.Close() }()

	opts := migrate.LegacyImportOptions{
		DataPath:    dataPath,
		PolicyPath:  policyPath,
		AuditPath:   auditPath,
		ACLPath:     aclPath,
		MessagePath: msgPath,
	}
	res, err := migrate.ImportLegacyJSON(ctx, bundle.DB(), bundle.Dialect(), opts)
	if err != nil {
		t.Fatalf("ImportLegacyJSON: %v", err)
	}
	if res.Channels != 3 || res.Bans != 1 || res.AllowlistEntries != 1 || res.AuditEntries != 2 || res.ACLs != 1 || res.Messages != 1 || res.ReadCursors != 1 {
		t.Fatalf("unexpected import counts: %+v", res)
	}

	// 3. Verify all domains preserved without data loss.
	sqlChannels, err := channel.NewPersistentStore(bundle.ChannelPersistence())
	if err != nil {
		t.Fatalf("sql channel store: %v", err)
	}
	gotParent, err := sqlChannels.Get(parent.ID)
	if err != nil || !gotParent.HasPassword {
		t.Fatalf("imported parent channel missing or password flag lost: %+v err=%v", gotParent, err)
	}
	if err := gotParent.VerifyPassword("ops-secret-42"); err != nil {
		t.Fatalf("imported password hash failed verification: %v", err)
	}
	gotChild, err := sqlChannels.Get(child.ID)
	if err != nil || gotChild.ParentID == nil || *gotChild.ParentID != parent.ID {
		t.Fatalf("imported child channel tree broken: %+v err=%v", gotChild, err)
	}

	sqlPolicy := bundle.PolicyStore()
	gotBan, err := sqlPolicy.GetBan(ctx, ban.ID)
	if err != nil || gotBan.Reason != "legacy ban" || gotBan.IPCIDR != "198.51.100.7/32" {
		t.Fatalf("imported ban mismatch: %+v err=%v", gotBan, err)
	}
	alState, err := sqlPolicy.GetAllowlist(ctx)
	if err != nil || alState.Mode != policy.AllowlistModeEnforce || len(alState.Entries) != 1 || alState.Entries[0].Identity != "alice" {
		t.Fatalf("imported allowlist mismatch: %+v err=%v", alState, err)
	}
	dec, err := sqlPolicy.CheckAccess(ctx, "alice", netip.MustParseAddr("192.0.2.1"))
	if err != nil || !dec.Allowed {
		t.Fatalf("expected allowlisted alice allowed after import: %+v err=%v", dec, err)
	}

	sqlAudit := bundle.AuditStore()
	page, err := sqlAudit.Query(ctx, audit.Query{Limit: 10})
	if err != nil || len(page.Entries) != 2 || page.Entries[0].Action != "channel.create" || page.Entries[1].Action != "policy.ban.create" {
		t.Fatalf("imported audit entries mismatch: %+v err=%v", page.Entries, err)
	}

	sqlACL := bundle.ACLStore()
	gotACL, exists, err := sqlACL.Get(ctx, parent.ID)
	if err != nil || !exists || gotACL.InheritParentACL || len(gotACL.Rules) != 1 {
		t.Fatalf("imported ACL mismatch: %+v exists=%v err=%v", gotACL, exists, err)
	}

	sqlMsg := bundle.MessageStore()
	msgList, err := sqlMsg.ListChannelMessages(parent.ID, message.ListOptions{})
	if err != nil || len(msgList.Messages) != 1 || msgList.Messages[0].Body != "legacy hello" {
		t.Fatalf("imported messages mismatch: %+v err=%v", msgList, err)
	}
	gotRC, err := sqlMsg.GetReadCursor("alice", parent.ID)
	if err != nil || gotRC.LastReadMessageID != m1.ID || gotRC.UnreadCount != 0 {
		t.Fatalf("imported read cursor mismatch: %+v err=%v", gotRC, err)
	}

	// 4. Verify idempotency: running import again is a no-op.
	res2, err := migrate.ImportLegacyJSON(ctx, bundle.DB(), bundle.Dialect(), opts)
	if err != nil {
		t.Fatalf("second ImportLegacyJSON: %v", err)
	}
	if res2.TotalImported() != 0 {
		t.Fatalf("expected second import to be a no-op, got %+v", res2)
	}
}

func TestImportLegacyJSON_FailsFastOnCorruptInput(t *testing.T) {
	ctx := context.Background()

	cases := []struct {
		name string
		file string
		body string
		opts func(p string) migrate.LegacyImportOptions
	}{
		{
			name: "corrupt channels json",
			file: "channels.json",
			body: "{not valid json",
			opts: func(p string) migrate.LegacyImportOptions { return migrate.LegacyImportOptions{DataPath: p} },
		},
		{
			name: "corrupt policy cidr",
			file: "policy.json",
			body: `{"schema_version":1,"bans":[{"id":"b1","ip_cidr":"999.999.999.999/32","reason":"bad"}],"allowlist":{"mode":"off"}}`,
			opts: func(p string) migrate.LegacyImportOptions { return migrate.LegacyImportOptions{PolicyPath: p} },
		},
		{
			name: "corrupt audit jsonl",
			file: "audit.jsonl",
			body: "{\"id\":\"1\",\"action\":\"ok\"}\n{corrupt line\n",
			opts: func(p string) migrate.LegacyImportOptions { return migrate.LegacyImportOptions{AuditPath: p} },
		},
		{
			name: "corrupt acl permission",
			file: "acls.json",
			body: `{"schema_version":1,"channels":[{"channel_id":"root","rules":[{"id":"r1","target_type":"everyone","allow":["not_a_perm"]}]}]}`,
			opts: func(p string) migrate.LegacyImportOptions { return migrate.LegacyImportOptions{ACLPath: p} },
		},
		{
			name: "corrupt messages json",
			file: "messages.json",
			body: `{"schema_version":999}`,
			opts: func(p string) migrate.LegacyImportOptions { return migrate.LegacyImportOptions{MessagePath: p} },
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			p := filepath.Join(dir, tc.file)
			if err := os.WriteFile(p, []byte(tc.body), 0o600); err != nil {
				t.Fatalf("write corrupt file: %v", err)
			}
			bundle, err := sqlite.Open(ctx, filepath.Join(dir, "mumbo.db"))
			if err != nil {
				t.Fatalf("sqlite.Open: %v", err)
			}
			defer func() { _ = bundle.Close() }()

			if _, err := migrate.ImportLegacyJSON(ctx, bundle.DB(), bundle.Dialect(), tc.opts(p)); err == nil {
				t.Fatalf("expected error on corrupt %s, got nil", tc.file)
			}
		})
	}
}
