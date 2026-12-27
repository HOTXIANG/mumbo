package mcp

import (
	"context"
	"encoding/json"
	"strings"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/acl"
	"github.com/mumbo-org/mumbo/server/internal/attachments"
	"github.com/mumbo-org/mumbo/server/internal/audit"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/message"
	"github.com/mumbo-org/mumbo/server/internal/policy"
	"github.com/mumbo-org/mumbo/server/internal/presence"
	"github.com/mumbo-org/mumbo/server/internal/retention"
)

type fakeInspectingRoomMgr struct {
	fakeRoomMgr
	stats map[string]*livekit.ParticipantStatsSnapshot
}

func (f *fakeInspectingRoomMgr) GetParticipant(_ context.Context, roomName, identity string) (*livekit.ParticipantStatsSnapshot, error) {
	if snap, ok := f.stats[roomName+"/"+identity]; ok {
		return snap, nil
	}
	return nil, livekit.ErrParticipantNotFound
}

func newTestOpsServer(t *testing.T, adminEnabled bool) (*Server, *channel.Store, *events.Log, audit.Store, *attachments.MemoryStore, retention.Store, *retention.Coordinator, policy.Store, acl.Store) {
	t.Helper()
	cfg := config.Config{
		LiveKitURL:                  "ws://lkuser:lkpass@127.0.0.1:7880",
		LiveKitAPIKey:               "devkey",
		LiveKitAPISecret:            "ops-lk-secret-do-not-leak",
		ServerName:                  "Mumbo Ops",
		ServerVersion:               "0.1.0",
		ProtocolVersion:             "1",
		TokenTTL:                    time.Hour,
		MCPEnabled:                  true,
		MCPPath:                     "/mcp",
		MCPAllowDebugTools:          true,
		MCPAllowAdminTools:          adminEnabled,
		ServerLoopbackEnabled:       true,
		AuthMode:                    "optional",
		MessageRetentionTTL:         48 * time.Hour,
		AttachmentRetentionTTL:      72 * time.Hour,
		RetentionMaxTTL:             720 * time.Hour,
		MessageCleanupInterval:      10 * time.Minute,
		AttachmentCleanupInterval:   15 * time.Minute,
		AttachmentS3Bucket:          "mumbo-test-bucket",
		AttachmentS3AccessKeyID:     "AKIA-SUPER-SECRET",
		AttachmentS3SecretAccessKey: "S3-SUPER-SECRET-VALUE",
		AttachmentS3Endpoint:        "https://s3user:s3pass@s3.example.com",
		AttachmentMaxTotalBytes:     1024 * 1024,
		AttachmentMaxUploaderBytes:  256 * 1024,
	}
	store := channel.NewStore()
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("new minter: %v", err)
	}
	eventLog := events.NewLog(128)
	tracker := presence.NewTracker()
	mcpPres := events.NewPresenceStoreWithBackend(tracker)
	auditStore := audit.NewMemoryStore()
	policyStore := policy.NewMemoryStore()
	aclStore := acl.NewMemoryStore()
	attStore := attachments.NewMemoryStore(attachments.StoreOptions{
		RetentionTTL:     cfg.AttachmentRetentionTTL,
		OrphanTTL:        time.Hour,
		MaxTotalBytes:    cfg.AttachmentMaxTotalBytes,
		MaxUploaderBytes: cfg.AttachmentMaxUploaderBytes,
	})
	retStore := retention.NewMemoryStore(retention.StoreOptions{MaxTTL: cfg.RetentionMaxTTL})
	msgStore := message.NewMemoryStore()
	retCoord := retention.NewCoordinator(retention.CoordinatorOptions{
		Messages:               msgStore,
		Attachments:            attStore,
		MessageRetentionTTL:    cfg.MessageRetentionTTL,
		AttachmentRetentionTTL: cfg.AttachmentRetentionTTL,
		MaxTTL:                 cfg.RetentionMaxTTL,
	})
	rm := &fakeInspectingRoomMgr{
		stats: map[string]*livekit.ParticipantStatsSnapshot{
			"mumbo-root/alice": {
				Identity:    "alice",
				Name:        "Alice",
				SID:         "PA_123",
				RoomName:    "mumbo-root",
				State:       "ACTIVE",
				JoinedAt:    time.Now().UTC().Add(-2 * time.Minute),
				IsPublisher: true,
				Region:      "us-west",
				Tracks: []livekit.TrackStatsSnapshot{
					{SID: "TR_A1", Type: "audio", MimeType: "audio/opus"},
				},
			},
		},
	}

	srv := NewMumboServer(cfg, store, minter, eventLog, mcpPres)
	srv.SetDependencies(Dependencies{
		Rooms:           rm,
		Policy:          policyStore,
		ACL:             aclStore,
		Audit:           auditStore,
		PresenceTracker: tracker,
		Messages:        msgStore,
		Attachments:     attStore,
		Retention:       retStore,
		RetentionCoord:  retCoord,
		ListChannelLive: func(channelID string) any {
			return map[string]any{
				"channel_id":         channelID,
				"room_name":          "mumbo-" + channelID,
				"e2ee_enabled":       false,
				"whip_available":     true,
				"active_count":       1,
				"stream_key":         "sk_must_be_redacted",
				"private_ingest_url": "https://ingestuser:ingestpass@internal.whip/live",
				"streams": []map[string]any{
					{
						"stream_id":            "in_1",
						"channel_id":           channelID,
						"room_name":            "mumbo-" + channelID,
						"source":               "whip",
						"participant_identity": "caster",
						"status":               "live",
						"has_stream_key":       true,
						"stream_key":           "sk_nested_secret",
						"whip_url":             "https://user:pass@whip.internal/in_1",
						"rtmp_url":             "rtmp://user:pass@rtmp.internal/live",
						"public_note":          "https://u:p@cdn.example.com/watch",
					},
				},
			}
		},
		ListAllLive: func() any {
			return []map[string]any{
				{
					"stream_id":            "in_1",
					"channel_id":           "root",
					"room_name":            "mumbo-root",
					"source":               "whip",
					"participant_identity": "caster",
					"status":               "live",
					"has_stream_key":       true,
					"stream_key":           "sk_all_secret",
					"private_ingest_url":   "https://private.ingest/in_1",
				},
				{
					"stream_id":  "lb_1",
					"channel_id": "loopback",
					"room_name":  "mumbo-loopback-abc",
					"status":     "live",
				},
			}
		},
		StartedAt: time.Now().UTC().Add(-5 * time.Second),
	})
	return srv, store, eventLog, auditStore, attStore, retStore, retCoord, policyStore, aclStore
}

func TestRefreshJoinTokenEnforcementAndRedaction(t *testing.T) {
	srv, store, eventLog, auditStore, _, _, _, policyStore, _ := newTestOpsServer(t, true)
	pw := "ultra-secret-channel-pw"
	ch, err := store.Create(channel.CreateRequest{
		Name:         "Protected E2EE",
		Password:     pw,
		E2EEEnabled:  true,
		E2EEMode:     channel.E2EEModeSFrameSharedKey,
		AudioProfile: "music_hifi",
	})
	if err != nil {
		t.Fatalf("create channel: %v", err)
	}

	// Missing / wrong password rejected.
	if res := callToolJSON(t, srv, "refresh_join_token", map[string]any{"channel_id": ch.ID, "identity": "alice"}); !res.IsError || !strings.Contains(res.Content[0].Text, "channel_password_required") {
		t.Fatalf("expected channel_password_required, got %+v", res)
	}
	if res := callToolJSON(t, srv, "refresh_join_token", map[string]any{"channel_id": ch.ID, "identity": "alice", "password": "wrong"}); !res.IsError || !strings.Contains(res.Content[0].Text, "invalid_channel_password") {
		t.Fatalf("expected invalid_channel_password, got %+v", res)
	}

	// Valid password mints fresh JWT with E2EE & TTL metadata.
	res := callToolJSON(t, srv, "refresh_join_token", map[string]any{"channel_id": ch.ID, "identity": "alice", "display_name": "Alice", "password": pw})
	if res.IsError {
		t.Fatalf("refresh_join_token failed: %+v", res)
	}
	var out struct {
		URL             string `json:"url"`
		Token           string `json:"token"`
		AudioProfile    string `json:"audio_profile"`
		E2EEEnabled     bool   `json:"e2ee_enabled"`
		E2EEMode        string `json:"e2ee_mode"`
		TokenTTLSeconds int64  `json:"token_ttl_seconds"`
		ExpiresAt       string `json:"expires_at"`
	}
	if err := json.Unmarshal([]byte(res.Content[0].Text), &out); err != nil {
		t.Fatalf("unmarshal refresh output: %v", err)
	}
	if out.Token == "" || !out.E2EEEnabled || out.E2EEMode != "sframe_shared_key" || out.AudioProfile != "music_hifi" || out.TokenTTLSeconds <= 0 || out.ExpiresAt == "" {
		t.Fatalf("unexpected refresh output: %+v", out)
	}
	if strings.Contains(out.URL, "lkpass") {
		t.Fatalf("refresh_join_token leaked URL credentials: %s", out.URL)
	}

	// Invalid previous_token rejected.
	if badPrev := callToolJSON(t, srv, "refresh_join_token", map[string]any{"channel_id": ch.ID, "identity": "alice", "password": pw, "previous_token": "not-a-valid-jwt"}); !badPrev.IsError || !strings.Contains(badPrev.Content[0].Text, "invalid_previous_token") {
		t.Fatalf("expected invalid_previous_token, got %+v", badPrev)
	}

	// Valid previous_token succeeds.
	if okPrev := callToolJSON(t, srv, "refresh_join_token", map[string]any{"channel_id": ch.ID, "identity": "alice", "password": pw, "previous_token": out.Token}); okPrev.IsError {
		t.Fatalf("expected valid previous_token refresh to succeed, got %+v", okPrev)
	}

	// Ban enforcement.
	if _, err := policyStore.CreateBan(context.Background(), policy.CreateBanInput{Identity: "mallory", Reason: "spam"}); err != nil {
		t.Fatalf("create ban: %v", err)
	}
	if banned := callToolJSON(t, srv, "refresh_join_token", map[string]any{"channel_id": ch.ID, "identity": "mallory", "password": pw}); !banned.IsError || !strings.Contains(banned.Content[0].Text, "banned") {
		t.Fatalf("expected banned rejection, got %+v", banned)
	}

	// Allowlist enforcement.
	if _, err := policyStore.SetAllowlistMode(context.Background(), policy.SetAllowlistModeInput{Mode: policy.AllowlistModeEnforce}); err != nil {
		t.Fatalf("set allowlist: %v", err)
	}
	if denied := callToolJSON(t, srv, "refresh_join_token", map[string]any{"channel_id": ch.ID, "identity": "eve", "password": pw}); !denied.IsError || !strings.Contains(denied.Content[0].Text, "not_allowlisted") {
		t.Fatalf("expected not_allowlisted rejection, got %+v", denied)
	}

	// Ensure neither password nor minted JWT leaked into events or audit logs.
	evRaw, _ := json.Marshal(eventLog.List("", 100))
	auditPage, _ := auditStore.Query(context.Background(), audit.Query{Limit: 100})
	auditRaw, _ := json.Marshal(auditPage)
	for _, secret := range []string{pw, out.Token, "ops-lk-secret-do-not-leak"} {
		if strings.Contains(string(evRaw), secret) {
			t.Fatalf("event log leaked secret!")
		}
		if strings.Contains(string(auditRaw), secret) {
			t.Fatalf("audit log leaked secret!")
		}
	}
}

func TestLiveAndParticipantStatsRedaction(t *testing.T) {
	srv, _, _, _, _, _, _, _, _ := newTestOpsServer(t, true)

	// get_channel_live (core)
	chLive := callToolJSON(t, srv, "get_channel_live", map[string]any{"channel_id": "root"})
	if chLive.IsError {
		t.Fatalf("get_channel_live failed: %+v", chLive)
	}
	chText := chLive.Content[0].Text
	for _, leaked := range []string{"sk_must_be_redacted", "sk_nested_secret", "ingestuser", "ingestpass", "whip.internal", "rtmp.internal", "u:p@"} {
		if strings.Contains(chText, leaked) {
			t.Fatalf("get_channel_live leaked %q: %s", leaked, chText)
		}
	}
	if !strings.Contains(chText, `"has_stream_key": true`) {
		t.Fatalf("expected has_stream_key preserved, got %s", chText)
	}

	// list_live_sessions (admin)
	allLive := callToolJSON(t, srv, "list_live_sessions", map[string]any{})
	if allLive.IsError {
		t.Fatalf("list_live_sessions failed: %+v", allLive)
	}
	allText := allLive.Content[0].Text
	for _, leaked := range []string{"sk_all_secret", "private.ingest", "mumbo-loopback-abc"} {
		if strings.Contains(allText, leaked) {
			t.Fatalf("list_live_sessions leaked/included %q: %s", leaked, allText)
		}
	}

	// get_participant_stats (admin)
	st := callToolJSON(t, srv, "get_participant_stats", map[string]any{"room_name": "mumbo-root", "identity": "alice"})
	if st.IsError {
		t.Fatalf("get_participant_stats failed: %+v", st)
	}
	if !strings.Contains(st.Content[0].Text, `"TR_A1"`) {
		t.Fatalf("expected track stats in response, got %s", st.Content[0].Text)
	}
	if missing := callToolJSON(t, srv, "get_participant_stats", map[string]any{"room_name": "mumbo-root", "identity": "nobody"}); !missing.IsError || !strings.Contains(missing.Content[0].Text, "participant_not_found") {
		t.Fatalf("expected participant_not_found, got %+v", missing)
	}
}

func TestAttachmentsRetentionResourceAndRedactedConfig(t *testing.T) {
	srv, _, _, auditStore, attStore, _, retCoord, _, _ := newTestOpsServer(t, true)

	// Seed a direct attachment to verify privacy-safe delete_attachment audit.
	id := attachments.NewID()
	now := time.Now().UTC()
	meta := attachments.Metadata{
		ID:                id,
		UploaderIdentity:  "alice",
		RecipientIdentity: "bob",
		Scope:             attachments.ScopeDirect,
		MIMEType:          "image/png",
		SizeBytes:         4,
		CreatedAt:         now,
		ExpiresAt:         now.Add(time.Hour),
		Referenced:        true,
	}
	if _, err := attStore.Put(context.Background(), meta, []byte("test"), nil); err != nil {
		t.Fatalf("seed attachment: %v", err)
	}

	// get_attachment_stats
	statsRes := callToolJSON(t, srv, "get_attachment_stats", map[string]any{})
	if statsRes.IsError || !strings.Contains(statsRes.Content[0].Text, `"total_count": 1`) {
		t.Fatalf("unexpected attachment stats: %+v", statsRes)
	}
	for _, secret := range []string{"AKIA-SUPER-SECRET", "S3-SUPER-SECRET-VALUE", "s3user", "s3pass"} {
		if strings.Contains(statsRes.Content[0].Text, secret) {
			t.Fatalf("get_attachment_stats leaked %q", secret)
		}
	}

	// delete_attachment scrubs DM participant identities from audit log.
	delRes := callToolJSON(t, srv, "delete_attachment", map[string]any{"id": id, "reason": "moderation"})
	if delRes.IsError || !strings.Contains(delRes.Content[0].Text, `"deleted": true`) {
		t.Fatalf("delete_attachment failed: %+v", delRes)
	}
	page, _ := auditStore.Query(context.Background(), audit.Query{Action: "admin.attachment.delete", Limit: 10})
	if len(page.Entries) != 1 {
		t.Fatalf("expected 1 delete_attachment audit entry, got %d", len(page.Entries))
	}
	entryJSON, _ := json.Marshal(page.Entries[0])
	if strings.Contains(string(entryJSON), "alice") || strings.Contains(string(entryJSON), "bob") {
		t.Fatalf("delete_attachment audit leaked DM identities: %s", string(entryJSON))
	}

	// get_retention_policy & update_retention_policy
	getRet := callToolJSON(t, srv, "get_retention_policy", map[string]any{})
	if getRet.IsError || !strings.Contains(getRet.Content[0].Text, `"message_retention_seconds": 172800`) {
		t.Fatalf("unexpected get_retention_policy: %+v", getRet)
	}
	if badRet := callToolJSON(t, srv, "update_retention_policy", map[string]any{"message_retention_seconds": 60}); !badRet.IsError {
		t.Fatalf("expected lower-bound error on update_retention_policy, got %+v", badRet)
	}
	updRet := callToolJSON(t, srv, "update_retention_policy", map[string]any{
		"message_retention_seconds":    7200,
		"attachment_retention_seconds": 10800,
	})
	if updRet.IsError {
		t.Fatalf("update_retention_policy failed: %+v", updRet)
	}
	if retCoord.MessageRetentionTTL() != 2*time.Hour || retCoord.AttachmentRetentionTTL() != 3*time.Hour || attStore.RetentionTTL() != 3*time.Hour {
		t.Fatalf("expected TTL propagation to coordinator and attachment store")
	}

	// run_retention_sweep
	sweep := callToolJSON(t, srv, "run_retention_sweep", map[string]any{})
	if sweep.IsError || !strings.Contains(sweep.Content[0].Text, `"swept_at"`) {
		t.Fatalf("run_retention_sweep failed: %+v", sweep)
	}

	// mumbo://server/retention resource
	rr, ok := callRPC(t, srv, `{"jsonrpc":"2.0","id":21,"method":"resources/read","params":{"uri":"mumbo://server/retention"}}`)
	if !ok || rr.Error != nil {
		t.Fatalf("read mumbo://server/retention failed: %+v", rr)
	}
	rrRaw, _ := json.Marshal(rr.Result)
	for _, secret := range []string{"AKIA-SUPER-SECRET", "S3-SUPER-SECRET-VALUE", "s3user", "s3pass", "ops-lk-secret-do-not-leak"} {
		if strings.Contains(string(rrRaw), secret) {
			t.Fatalf("mumbo://server/retention leaked %q", secret)
		}
	}

	// get_redacted_config enrichment & secret redaction
	cfgRes := callToolJSON(t, srv, "get_redacted_config", map[string]any{})
	if cfgRes.IsError {
		t.Fatalf("get_redacted_config failed: %+v", cfgRes)
	}
	cfgText := cfgRes.Content[0].Text
	for _, key := range []string{"server_loopback_enabled", "auth_mode", "message_retention_seconds", "attachment_retention_seconds", "attachment_backend"} {
		if !strings.Contains(cfgText, `"`+key+`"`) {
			t.Fatalf("get_redacted_config missing %q: %s", key, cfgText)
		}
	}
	for _, secret := range []string{"AKIA-SUPER-SECRET", "S3-SUPER-SECRET-VALUE", "s3user", "s3pass", "lkpass", "ops-lk-secret-do-not-leak"} {
		if strings.Contains(cfgText, secret) {
			t.Fatalf("get_redacted_config leaked %q", secret)
		}
	}
}

func TestRetentionResourceDegradesCleanlyWithNilStores(t *testing.T) {
	cfg := config.Config{
		LiveKitURL:         "ws://127.0.0.1:7880",
		LiveKitAPIKey:      "devkey",
		LiveKitAPISecret:   "secret-do-not-leak",
		ServerName:         "Mumbo Minimal",
		ServerVersion:      "0.1.0",
		ProtocolVersion:    "1",
		TokenTTL:           time.Hour,
		MCPEnabled:         true,
		MCPPath:            "/mcp",
		MCPAllowAdminTools: true,
	}
	minter, _ := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	srv := NewMumboServer(cfg, channel.NewStore(), minter, events.NewLog(16), events.NewPresenceStore())

	rr, ok := callRPC(t, srv, `{"jsonrpc":"2.0","id":31,"method":"resources/read","params":{"uri":"mumbo://server/retention"}}`)
	if !ok || rr.Error != nil {
		t.Fatalf("expected nil-store mumbo://server/retention to degrade cleanly, got %+v", rr)
	}
	raw, _ := json.Marshal(rr.Result)
	var readRes ReadResourceResult
	if err := json.Unmarshal(raw, &readRes); err != nil || len(readRes.Contents) != 1 {
		t.Fatalf("unexpected ReadResourceResult: err=%v raw=%s", err, string(raw))
	}
	if !strings.Contains(readRes.Contents[0].Text, `"backend": "none"`) {
		t.Fatalf("expected backend=none when attachments nil, got %s", readRes.Contents[0].Text)
	}
}
