package api

import (
	"bytes"
	"context"
	"encoding/json"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/livekit/protocol/auth"

	"github.com/mumbo-org/mumbo/server/internal/acl"
	"github.com/mumbo-org/mumbo/server/internal/audit"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/observability"
	"github.com/mumbo-org/mumbo/server/internal/policy"
	"github.com/mumbo-org/mumbo/server/internal/presence"
	"github.com/mumbo-org/mumbo/server/internal/rbac"
	"github.com/mumbo-org/mumbo/server/internal/users"
)

type channelMoveTestEnv struct {
	t          *testing.T
	cfg        config.Config
	channels   *channel.Store
	teamCh     channel.Channel
	secretCh   channel.Channel
	minter     *livekit.Minter
	rooms      *mockModerationRoomManager
	tracker    *presence.Tracker
	eventLog   *events.Log
	auditStore *audit.MemoryStore
	aclStore   *acl.LocalStore
	rbacStore  *rbac.LocalStore
	userStore  *users.LocalStore
	policy     policy.Store
	metrics    *observability.Metrics
	logBuf     *bytes.Buffer
	auditMu    sync.Mutex
	audits     []AuditEntry
	handler    http.Handler
}

func newChannelMoveTestEnv(t *testing.T, extraOpts ...Option) *channelMoveTestEnv {
	t.Helper()
	store := channel.NewStore()
	teamCh, err := store.Create(channel.CreateRequest{
		ParentID:         channel.RootChannelID,
		Name:             "Team A",
		MaxUsers:         2,
		AllowScreenShare: true,
		AllowVideo:       false,
	})
	if err != nil {
		t.Fatalf("create team channel: %v", err)
	}
	secretCh, err := store.Create(channel.CreateRequest{
		ParentID:         channel.RootChannelID,
		Name:             "Secret Vault",
		MaxUsers:         5,
		Password:         "s3cr3t-vault-pass!",
		AllowScreenShare: true,
		AllowVideo:       true,
	})
	if err != nil {
		t.Fatalf("create secret channel: %v", err)
	}

	cfg := config.Config{
		ListenAddr:       ":0",
		LiveKitURL:       "ws://localhost:7880",
		LiveKitAPIKey:    testAPIKey,
		LiveKitAPISecret: testAPISecret,
		ServerName:       "Mumbo Test",
		ServerVersion:    "0.1.0",
		ProtocolVersion:  "1",
		TokenTTL:         2 * time.Hour,
	}
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}

	tracker := presence.NewTracker()
	tracker.ApplyWebhookEvent("participant_joined", "mumbo-root", "alice", "Alice Display")
	tracker.ApplyWebhookEvent("participant_joined", "mumbo-root", "usr_mod", "Mod Display")

	env := &channelMoveTestEnv{
		t:          t,
		cfg:        cfg,
		channels:   store,
		teamCh:     teamCh,
		secretCh:   secretCh,
		minter:     minter,
		rooms:      &mockModerationRoomManager{},
		tracker:    tracker,
		eventLog:   events.NewLog(128),
		auditStore: audit.NewMemoryStore(),
		aclStore:   acl.NewMemoryStore(),
		rbacStore:  rbac.NewMemoryStore(),
		userStore:  users.NewMemoryStore(),
		policy:     policy.NewMemoryStore(),
		metrics:    observability.NewMetrics(time.Now().UTC()),
		logBuf:     &bytes.Buffer{},
	}

	ctx := context.Background()
	if _, err := env.userStore.Create(ctx, users.CreateInput{
		Identity:    "usr_mod",
		DisplayName: "Mod Display",
		Roles:       []string{rbac.RoleModerator},
	}); err != nil {
		t.Fatalf("create mod user: %v", err)
	}
	if _, err := env.userStore.Create(ctx, users.CreateInput{
		Identity:    "alice",
		DisplayName: "Alice Display",
		Roles:       []string{rbac.RoleMember},
	}); err != nil {
		t.Fatalf("create alice user: %v", err)
	}

	logger := slog.New(slog.NewTextHandler(env.logBuf, &slog.HandlerOptions{Level: slog.LevelDebug}))
	opts := []Option{
		WithRoomManager(env.rooms),
		WithPresenceTracker(env.tracker),
		WithEventLog(env.eventLog),
		WithAuditStore(env.auditStore),
		WithACLStore(env.aclStore),
		WithRBACStore(env.rbacStore),
		WithUserStore(env.userStore),
		WithPolicyStore(env.policy),
		WithMetrics(env.metrics),
		WithAuditHook(func(_ context.Context, entry AuditEntry) {
			env.auditMu.Lock()
			defer env.auditMu.Unlock()
			env.audits = append(env.audits, entry)
		}),
	}
	opts = append(opts, extraOpts...)
	env.handler = NewHandlerWithOptions(cfg, store, minter, minter, logger, opts...)
	return env
}

func (e *channelMoveTestEnv) mintToken(identity, roomName string) string {
	e.t.Helper()
	res, err := e.minter.MintJoinToken(livekit.TokenRequest{
		Identity:    identity,
		DisplayName: identity,
		RoomName:    roomName,
	})
	if err != nil {
		e.t.Fatalf("MintJoinToken(%s, %s): %v", identity, roomName, err)
	}
	return res.Token
}

func (e *channelMoveTestEnv) doMove(path, token string, body any, headers map[string]string) *httptest.ResponseRecorder {
	e.t.Helper()
	var buf bytes.Buffer
	if body != nil {
		if err := json.NewEncoder(&buf).Encode(body); err != nil {
			e.t.Fatalf("encode body: %v", err)
		}
	}
	req := httptest.NewRequest(http.MethodPost, path, &buf)
	req.Header.Set("Content-Type", "application/json")
	req.RemoteAddr = "198.51.100.10:12345"
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	rec := httptest.NewRecorder()
	e.handler.ServeHTTP(rec, req)
	return rec
}

func decodeErrorCode(t *testing.T, rec *httptest.ResponseRecorder) string {
	t.Helper()
	var env errorEnvelope
	if err := json.Unmarshal(rec.Body.Bytes(), &env); err != nil {
		t.Fatalf("decode error envelope (%s): %v", rec.Body.String(), err)
	}
	return env.Error.Code
}

func assertMoveNoSecretLeak(t *testing.T, env *channelMoveTestEnv, rec *httptest.ResponseRecorder, secret, label string) {
	t.Helper()
	if secret == "" {
		return
	}
	if strings.Contains(rec.Body.String(), secret) {
		t.Fatalf("HTTP response leaked %s", label)
	}
	if strings.Contains(env.logBuf.String(), secret) {
		t.Fatalf("logs leaked %s: %s", label, env.logBuf.String())
	}
	for _, ev := range env.eventLog.List("", 200) {
		raw, _ := json.Marshal(ev)
		if strings.Contains(string(raw), secret) {
			t.Fatalf("eventLog leaked %s: %s", label, string(raw))
		}
	}
	env.auditMu.Lock()
	auditJSON, _ := json.Marshal(env.audits)
	env.auditMu.Unlock()
	if strings.Contains(string(auditJSON), secret) {
		t.Fatalf("auditHook leaked %s: %s", label, string(auditJSON))
	}
}

func TestChannelMoveAuthAndValidation(t *testing.T) {
	env := newChannelMoveTestEnv(t)
	modToken := env.mintToken("usr_mod", "mumbo-lobby")
	aliceToken := env.mintToken("alice", "mumbo-root")
	loopbackToken := env.mintToken("usr_mod", livekit.LoopbackRoomPrefix+"sess-1")

	// Missing token -> 401 unauthorized.
	rec := env.doMove("/api/v1/channels/root/participants/alice/move", "", map[string]any{"target_channel_id": env.teamCh.ID}, nil)
	if rec.Code != http.StatusUnauthorized || decodeErrorCode(t, rec) != "unauthorized" {
		t.Fatalf("missing token: want 401 unauthorized, got %d (%s)", rec.Code, rec.Body.String())
	}

	// Invalid token -> 401 unauthorized.
	rec = env.doMove("/api/v1/channels/root/participants/alice/move", "not-a-valid-jwt", map[string]any{"target_channel_id": env.teamCh.ID}, nil)
	if rec.Code != http.StatusUnauthorized || decodeErrorCode(t, rec) != "unauthorized" {
		t.Fatalf("invalid token: want 401 unauthorized, got %d (%s)", rec.Code, rec.Body.String())
	}

	// Expired token -> 401 unauthorized.
	shortMinter, err := livekit.NewMinter(testAPIKey, testAPISecret, 50*time.Millisecond)
	if err != nil {
		t.Fatalf("NewMinter short: %v", err)
	}
	expiredRes, err := shortMinter.MintJoinToken(livekit.TokenRequest{Identity: "usr_mod", RoomName: "mumbo-root"})
	if err != nil {
		t.Fatalf("mint expired: %v", err)
	}
	time.Sleep(1100 * time.Millisecond)
	rec = env.doMove("/api/v1/channels/root/participants/alice/move", expiredRes.Token, map[string]any{"target_channel_id": env.teamCh.ID}, nil)
	if rec.Code != http.StatusUnauthorized || decodeErrorCode(t, rec) != "unauthorized" {
		t.Fatalf("expired token: want 401 unauthorized, got %d (%s)", rec.Code, rec.Body.String())
	}

	// Loopback room token -> 403 forbidden.
	rec = env.doMove("/api/v1/channels/root/participants/alice/move", loopbackToken, map[string]any{"target_channel_id": env.teamCh.ID}, nil)
	if rec.Code != http.StatusForbidden || decodeErrorCode(t, rec) != "forbidden" {
		t.Fatalf("loopback token: want 403 forbidden, got %d (%s)", rec.Code, rec.Body.String())
	}

	// Identity spoofing via header/query is ignored (alice lacks move -> 403 move_permission_denied).
	rec = env.doMove("/api/v1/channels/root/participants/mod/move?identity=mod&sender_identity=mod", aliceToken, map[string]any{
		"target_channel_id": env.teamCh.ID,
	}, map[string]string{"X-Mumbo-Identity": "usr_mod"})
	if rec.Code != http.StatusForbidden || decodeErrorCode(t, rec) != "move_permission_denied" {
		t.Fatalf("spoofed header/query: want 403 move_permission_denied, got %d (%s)", rec.Code, rec.Body.String())
	}

	// Unknown JSON body field (e.g. caller_identity) rejected with 400.
	rec = env.doMove("/api/v1/channels/root/participants/alice/move", modToken, map[string]any{
		"target_channel_id": env.teamCh.ID,
		"caller_identity":   "admin",
	}, nil)
	if rec.Code != http.StatusBadRequest || decodeErrorCode(t, rec) != "invalid_request" {
		t.Fatalf("unknown field: want 400 invalid_request, got %d (%s)", rec.Code, rec.Body.String())
	}

	// Invalid identity (>128 runes) -> 400 invalid_identity.
	tooLongID := strings.Repeat("a", maxIdentityLength+1)
	rec = env.doMove("/api/v1/channels/root/participants/"+tooLongID+"/move", modToken, map[string]any{"target_channel_id": env.teamCh.ID}, nil)
	if rec.Code != http.StatusBadRequest || decodeErrorCode(t, rec) != "invalid_identity" {
		t.Fatalf("long identity: want 400 invalid_identity, got %d (%s)", rec.Code, rec.Body.String())
	}

	// Invalid reason (>256 runes) -> 400 invalid_reason.
	rec = env.doMove("/api/v1/channels/root/participants/alice/move", modToken, map[string]any{
		"target_channel_id": env.teamCh.ID,
		"reason":            strings.Repeat("x", maxModerationReasonLen+1),
	}, nil)
	if rec.Code != http.StatusBadRequest || decodeErrorCode(t, rec) != "invalid_reason" {
		t.Fatalf("long reason: want 400 invalid_reason, got %d (%s)", rec.Code, rec.Body.String())
	}

	// Missing source channel -> 404 channel_not_found.
	rec = env.doMove("/api/v1/channels/does-not-exist/participants/alice/move", modToken, map[string]any{"target_channel_id": env.teamCh.ID}, nil)
	if rec.Code != http.StatusNotFound || decodeErrorCode(t, rec) != "channel_not_found" {
		t.Fatalf("missing source channel: want 404 channel_not_found, got %d (%s)", rec.Code, rec.Body.String())
	}

	// Missing target channel -> 404 channel_not_found.
	rec = env.doMove("/api/v1/channels/root/participants/alice/move", modToken, map[string]any{"target_channel_id": "missing-target"}, nil)
	if rec.Code != http.StatusNotFound || decodeErrorCode(t, rec) != "channel_not_found" {
		t.Fatalf("missing target channel: want 404 channel_not_found, got %d (%s)", rec.Code, rec.Body.String())
	}

	// Same source and target room -> 400 invalid_request.
	rec = env.doMove("/api/v1/channels/root/participants/alice/move", modToken, map[string]any{"target_channel_id": channel.RootChannelID}, nil)
	if rec.Code != http.StatusBadRequest || decodeErrorCode(t, rec) != "invalid_request" {
		t.Fatalf("same channel: want 400 invalid_request, got %d (%s)", rec.Code, rec.Body.String())
	}
}

func TestChannelMoveACLPolicyPasswordAndCapacity(t *testing.T) {
	env := newChannelMoveTestEnv(t)
	ctx := context.Background()
	modToken := env.mintToken("usr_mod", "mumbo-lobby")

	// Missing move ACL on source channel (deny mod on root only; allow on teamCh).
	if _, err := env.aclStore.Put(ctx, acl.PutInput{
		ChannelID:        channel.RootChannelID,
		InheritParentACL: true,
		Rules: []acl.Rule{
			{ID: "deny-src", TargetType: acl.TargetIdentity, Target: "usr_mod", InheritToChildren: false, Deny: []acl.Permission{acl.PermMove}},
		},
	}); err != nil {
		t.Fatalf("put source acl: %v", err)
	}
	rec := env.doMove("/api/v1/channels/root/participants/alice/move", modToken, map[string]any{"target_channel_id": env.teamCh.ID}, nil)
	if rec.Code != http.StatusForbidden || decodeErrorCode(t, rec) != "move_permission_denied" || !strings.Contains(rec.Body.String(), "source channel") {
		t.Fatalf("missing source move ACL: want 403 move_permission_denied (source channel), got %d (%s)", rec.Code, rec.Body.String())
	}

	// Missing move ACL on target channel.
	if _, err := env.aclStore.Put(ctx, acl.PutInput{
		ChannelID:        channel.RootChannelID,
		InheritParentACL: true,
		ExpectedVersion:  1,
		Rules:            []acl.Rule{},
	}); err != nil {
		t.Fatalf("clear source acl: %v", err)
	}
	if _, err := env.aclStore.Put(ctx, acl.PutInput{
		ChannelID:        env.teamCh.ID,
		InheritParentACL: true,
		Rules: []acl.Rule{
			{ID: "deny-tgt", TargetType: acl.TargetIdentity, Target: "usr_mod", Deny: []acl.Permission{acl.PermMove}},
		},
	}); err != nil {
		t.Fatalf("put target acl: %v", err)
	}
	rec = env.doMove("/api/v1/channels/root/participants/alice/move", modToken, map[string]any{"target_channel_id": env.teamCh.ID}, nil)
	if rec.Code != http.StatusForbidden || decodeErrorCode(t, rec) != "move_permission_denied" || !strings.Contains(rec.Body.String(), "target channel") {
		t.Fatalf("missing target move ACL: want 403 move_permission_denied (target channel), got %d (%s)", rec.Code, rec.Body.String())
	}

	// Target missing enter ACL -> 403 permission_denied.
	if _, err := env.aclStore.Put(ctx, acl.PutInput{
		ChannelID:        env.teamCh.ID,
		InheritParentACL: true,
		ExpectedVersion:  1,
		Rules: []acl.Rule{
			{ID: "deny-alice-enter", TargetType: acl.TargetIdentity, Target: "alice", Deny: []acl.Permission{acl.PermEnter}},
		},
	}); err != nil {
		t.Fatalf("put target enter deny: %v", err)
	}
	rec = env.doMove("/api/v1/channels/root/participants/alice/move", modToken, map[string]any{"target_channel_id": env.teamCh.ID}, nil)
	if rec.Code != http.StatusForbidden || decodeErrorCode(t, rec) != "permission_denied" {
		t.Fatalf("target missing enter: want 403 permission_denied, got %d (%s)", rec.Code, rec.Body.String())
	}
	// Clear target ACL.
	if _, err := env.aclStore.Put(ctx, acl.PutInput{
		ChannelID:        env.teamCh.ID,
		InheritParentACL: true,
		ExpectedVersion:  2,
		Rules:            []acl.Rule{},
	}); err != nil {
		t.Fatalf("clear target acl: %v", err)
	}

	// Target password required & invalid password (never leaked).
	rec = env.doMove("/api/v1/channels/root/participants/alice/move", modToken, map[string]any{"target_channel_id": env.secretCh.ID}, nil)
	if rec.Code != http.StatusForbidden || decodeErrorCode(t, rec) != "channel_password_required" {
		t.Fatalf("missing password: want 403 channel_password_required, got %d (%s)", rec.Code, rec.Body.String())
	}
	wrongPass := "totally-wrong-secret-pass!"
	rec = env.doMove("/api/v1/channels/root/participants/alice/move", modToken, map[string]any{
		"target_channel_id": env.secretCh.ID,
		"password":          wrongPass,
	}, nil)
	if rec.Code != http.StatusForbidden || decodeErrorCode(t, rec) != "invalid_channel_password" {
		t.Fatalf("wrong password: want 403 invalid_channel_password, got %d (%s)", rec.Code, rec.Body.String())
	}
	assertMoveNoSecretLeak(t, env, rec, wrongPass, "invalid target channel password")

	// Valid password succeeds and is never leaked.
	validPass := "s3cr3t-vault-pass!"
	rec = env.doMove("/api/v1/channels/root/participants/alice/move", modToken, map[string]any{
		"target_channel_id": env.secretCh.ID,
		"password":          validPass,
		"reason":            "verified entry",
	}, nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("valid password move: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}
	assertMoveNoSecretLeak(t, env, rec, validPass, "valid target channel password")

	// Target channel full -> 409 channel_full.
	env.tracker.ApplyWebhookEvent("participant_joined", env.teamCh.RoomName(), "bob", "Bob")
	env.tracker.ApplyWebhookEvent("participant_joined", env.teamCh.RoomName(), "carol", "Carol")
	rec = env.doMove("/api/v1/channels/root/participants/alice/move", modToken, map[string]any{"target_channel_id": env.teamCh.ID}, nil)
	if rec.Code != http.StatusConflict || decodeErrorCode(t, rec) != "channel_full" {
		t.Fatalf("channel full: want 409 channel_full, got %d (%s)", rec.Code, rec.Body.String())
	}

	// Target deactivated -> 403 user_deactivated.
	aliceUser, err := env.userStore.GetByIdentity(ctx, "alice")
	if err != nil {
		t.Fatalf("get alice: %v", err)
	}
	deactivated := users.StatusDeactivated
	if _, err := env.userStore.Update(ctx, aliceUser.ID, users.UpdateInput{Status: &deactivated, ExpectedVersion: aliceUser.Version}); err != nil {
		t.Fatalf("deactivate alice: %v", err)
	}
	rec = env.doMove("/api/v1/channels/root/participants/alice/move", modToken, map[string]any{"target_channel_id": env.secretCh.ID, "password": validPass}, nil)
	if rec.Code != http.StatusForbidden || decodeErrorCode(t, rec) != "user_deactivated" {
		t.Fatalf("deactivated target: want 403 user_deactivated, got %d (%s)", rec.Code, rec.Body.String())
	}

	// Caller deactivated -> 403 user_deactivated.
	modUser, err := env.userStore.GetByIdentity(ctx, "usr_mod")
	if err != nil {
		t.Fatalf("get mod: %v", err)
	}
	if _, err := env.userStore.Update(ctx, modUser.ID, users.UpdateInput{Status: &deactivated, ExpectedVersion: modUser.Version}); err != nil {
		t.Fatalf("deactivate mod: %v", err)
	}
	rec = env.doMove("/api/v1/channels/root/participants/alice/move", modToken, map[string]any{"target_channel_id": env.secretCh.ID, "password": validPass}, nil)
	if rec.Code != http.StatusForbidden || decodeErrorCode(t, rec) != "user_deactivated" {
		t.Fatalf("deactivated caller: want 403 user_deactivated, got %d (%s)", rec.Code, rec.Body.String())
	}

	// Banned caller -> 403 banned.
	if _, err := env.policy.CreateBan(ctx, policy.CreateBanInput{
		Identity:  "usr_mod",
		Reason:    "suspended",
		CreatedBy: "admin",
	}); err != nil {
		t.Fatalf("create ban: %v", err)
	}
	rec = env.doMove("/api/v1/channels/root/participants/alice/move", modToken, map[string]any{"target_channel_id": env.secretCh.ID, "password": validPass}, nil)
	if rec.Code != http.StatusForbidden || decodeErrorCode(t, rec) != "banned" {
		t.Fatalf("banned caller: want 403 banned, got %d (%s)", rec.Code, rec.Body.String())
	}
}

func TestChannelMoveSFUSuccessPresenceMetricAndAudit(t *testing.T) {
	env := newChannelMoveTestEnv(t)
	// Caller is stationed in a different room (mumbo-lobby) and tries spoofing X-Mumbo-Identity.
	modToken := env.mintToken("usr_mod", "mumbo-lobby")

	rec := env.doMove("/api/v1/channels/root/participants/alice/move?identity=spoofed", modToken, map[string]any{
		"target_channel_id": env.teamCh.ID,
		"reason":            "regroup",
	}, map[string]string{"X-Mumbo-Identity": "spoofed"})
	if rec.Code != http.StatusOK {
		t.Fatalf("sfu move: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}

	var resp adminModerationResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &resp); err != nil {
		t.Fatalf("unmarshal response: %v", err)
	}
	if !resp.OK || resp.Action != "move" || resp.MoveMode != livekit.MoveModeSFU || resp.TargetChannelID != env.teamCh.ID || resp.DestinationRoom != env.teamCh.RoomName() {
		t.Fatalf("unexpected response: %+v", resp)
	}

	// Presence updated.
	if env.tracker.HasParticipant("mumbo-root", "alice") || !env.tracker.HasParticipant(env.teamCh.RoomName(), "alice") {
		t.Fatal("expected presence to move alice from mumbo-root to target room")
	}

	// Moderation metric recorded.
	if !strings.Contains(string(env.metrics.Render()), `mumbo_moderation_actions_total{action="move"} 1`) {
		t.Fatalf("expected move moderation metric to equal 1, got:\n%s", string(env.metrics.Render()))
	}

	// Audit entry attributes actor strictly to JWT sub with actor_role "acl_move".
	env.auditMu.Lock()
	defer env.auditMu.Unlock()
	if len(env.audits) != 1 {
		t.Fatalf("expected 1 audit entry, got %d", len(env.audits))
	}
	entry := env.audits[0]
	if entry.Action != "participant_moved" || entry.Actor != "usr_mod" || entry.ActorRole != "acl_move" {
		t.Fatalf("unexpected audit actor fields: %+v", entry)
	}
	if entry.TargetType != "participant" || entry.TargetID != "alice" || entry.RoomName != "mumbo-root" {
		t.Fatalf("unexpected audit target fields: %+v", entry)
	}
	if entry.Metadata["target_channel_id"] != env.teamCh.ID || entry.Metadata["destination_room"] != env.teamCh.RoomName() || entry.Metadata["move_mode"] != livekit.MoveModeSFU {
		t.Fatalf("unexpected audit metadata: %+v", entry.Metadata)
	}
}

func TestChannelMoveRPCSwitchFallbackACLGrantsModerationAndErrors(t *testing.T) {
	env := newChannelMoveTestEnv(t)
	ctx := context.Background()
	modToken := env.mintToken("usr_mod", "mumbo-lobby")

	// Restrict alice on target channel: deny speak, text_message, camera; allow screen_share.
	if _, err := env.aclStore.Put(ctx, acl.PutInput{
		ChannelID:        env.teamCh.ID,
		InheritParentACL: true,
		Rules: []acl.Rule{
			{
				ID:         "alice-restrict",
				TargetType: acl.TargetIdentity,
				Target:     "alice",
				Allow:      []acl.Permission{acl.PermScreenShare},
				Deny:       []acl.Permission{acl.PermSpeak, acl.PermTextMessage, acl.PermScreenShareAudio, acl.PermCamera},
			},
		},
	}); err != nil {
		t.Fatalf("put target acl: %v", err)
	}

	// Mark alice deafened in source room to verify moderation state propagates into switch JWT.
	env.tracker.SetModerationState("mumbo-root", "alice", presence.ModerationState{
		Muted:    true,
		Deafened: true,
	})

	env.rooms.moveErr = livekit.ErrUnsupportedRPC
	env.rooms.rpcResp = `{"accepted":true}`

	rec := env.doMove("/api/v1/channels/root/participants/alice/move", modToken, map[string]any{
		"target_channel_id": env.teamCh.ID,
		"reason":            "oss fallback",
	}, nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("rpc fallback move: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}

	var resp adminModerationResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &resp); err != nil {
		t.Fatalf("unmarshal response: %v", err)
	}
	if !resp.OK || resp.MoveMode != livekit.MoveModeRPCSwitch || resp.RequestID == "" {
		t.Fatalf("unexpected rpc fallback response: %+v", resp)
	}
	if len(env.rooms.rpcCalls) != 1 {
		t.Fatalf("expected 1 PerformRpc call, got %d", len(env.rooms.rpcCalls))
	}

	var switchPayload livekit.ChannelSwitchPayload
	if err := json.Unmarshal([]byte(env.rooms.rpcCalls[0].payload), &switchPayload); err != nil {
		t.Fatalf("unmarshal switch payload: %v", err)
	}
	assertMoveNoSecretLeak(t, env, rec, switchPayload.Token, "raw switch JWT")

	// Verify short-lived JWT grants reflect target ACL + deafened moderation state + no privileged flags.
	verifier, err := auth.ParseAPIToken(switchPayload.Token)
	if err != nil {
		t.Fatalf("ParseAPIToken: %v", err)
	}
	stdClaims, claims, err := verifier.Verify(testAPISecret)
	if err != nil {
		t.Fatalf("Verify switch JWT: %v", err)
	}
	lifetime := stdClaims.ExpiresAt.Sub(stdClaims.NotBefore.Time)
	if lifetime <= 0 || lifetime > livekit.MaxChannelSwitchTokenTTL {
		t.Fatalf("switch JWT lifetime out of bounds: %s", lifetime)
	}
	if claims.Video == nil || !claims.Video.RoomJoin || claims.Video.Room != env.teamCh.RoomName() {
		t.Fatalf("unexpected video grant: %+v", claims.Video)
	}
	if claims.Video.Hidden || claims.Video.Agent || claims.Video.Recorder {
		t.Fatalf("switch JWT must not grant privileged flags: %+v", claims.Video)
	}
	if claims.Video.CanPublish == nil || *claims.Video.CanPublish {
		t.Fatalf("expected deafened alice CanPublish=false, got %+v", claims.Video.CanPublish)
	}
	if claims.Video.CanSubscribe == nil || *claims.Video.CanSubscribe {
		t.Fatalf("expected deafened alice CanSubscribe=false, got %+v", claims.Video.CanSubscribe)
	}
	if claims.Video.CanPublishData == nil || *claims.Video.CanPublishData {
		t.Fatalf("expected text_message-denied alice CanPublishData=false, got %+v", claims.Video.CanPublishData)
	}
	if !slices.Equal(claims.Video.CanPublishSources, []string{"screen_share"}) {
		t.Fatalf("expected CanPublishSources=[screen_share], got %v", claims.Video.CanPublishSources)
	}

	// Verify audit attribution for rpc_switch.
	env.auditMu.Lock()
	lastAudit := env.audits[len(env.audits)-1]
	env.auditMu.Unlock()
	if lastAudit.Actor != "usr_mod" || lastAudit.ActorRole != "acl_move" || lastAudit.Metadata["move_mode"] != livekit.MoveModeRPCSwitch || lastAudit.Metadata["request_id"] != resp.RequestID {
		t.Fatalf("unexpected rpc_switch audit entry: %+v", lastAudit)
	}

	// Rejected / malformed / mismatched ack -> 409 rpc_switch_rejected.
	for _, ack := range []string{
		`{"accepted":false,"error_code":"busy"}`,
		`{bad-json`,
		`{"accepted":true,"request_id":"sw_mismatch"}`,
	} {
		env.rooms.rpcResp = ack
		rec = env.doMove("/api/v1/channels/root/participants/alice/move", modToken, map[string]any{"target_channel_id": env.teamCh.ID}, nil)
		if rec.Code != http.StatusConflict || decodeErrorCode(t, rec) != "rpc_switch_rejected" {
			t.Fatalf("ack %q: want 409 rpc_switch_rejected, got %d (%s)", ack, rec.Code, rec.Body.String())
		}
	}
	env.rooms.rpcResp = ""

	// Timeout -> 504 rpc_timeout.
	env.rooms.rpcErr = livekit.ErrRPCTimeout
	rec = env.doMove("/api/v1/channels/root/participants/alice/move", modToken, map[string]any{"target_channel_id": env.teamCh.ID}, nil)
	if rec.Code != http.StatusGatewayTimeout || decodeErrorCode(t, rec) != "rpc_timeout" {
		t.Fatalf("rpc timeout: want 504 rpc_timeout, got %d (%s)", rec.Code, rec.Body.String())
	}

	// Offline -> 404 participant_not_found.
	env.rooms.rpcErr = livekit.ErrParticipantNotFound
	rec = env.doMove("/api/v1/channels/root/participants/alice/move", modToken, map[string]any{"target_channel_id": env.teamCh.ID}, nil)
	if rec.Code != http.StatusNotFound || decodeErrorCode(t, rec) != "participant_not_found" {
		t.Fatalf("rpc offline: want 404 participant_not_found, got %d (%s)", rec.Code, rec.Body.String())
	}

	// Unsupported -> 501 livekit_rpc_unsupported.
	env.rooms.rpcErr = livekit.ErrUnsupportedRPC
	rec = env.doMove("/api/v1/channels/root/participants/alice/move", modToken, map[string]any{"target_channel_id": env.teamCh.ID}, nil)
	if rec.Code != http.StatusNotImplemented || decodeErrorCode(t, rec) != "livekit_rpc_unsupported" {
		t.Fatalf("rpc unsupported: want 501 livekit_rpc_unsupported, got %d (%s)", rec.Code, rec.Body.String())
	}
}

func TestChannelMoveRateLimitAndUnavailableRooms(t *testing.T) {
	now := time.Date(2026, 12, 25, 20, 0, 0, 0, time.UTC)
	env := newChannelMoveTestEnv(t, WithChannelMoveRateLimiter(2, func() time.Time { return now }))
	modToken := env.mintToken("usr_mod", "mumbo-lobby")

	for i := 0; i < 2; i++ {
		rec := env.doMove("/api/v1/channels/root/participants/alice/move", modToken, map[string]any{"target_channel_id": env.teamCh.ID}, nil)
		if rec.Code != http.StatusOK {
			t.Fatalf("call %d: want 200, got %d (%s)", i+1, rec.Code, rec.Body.String())
		}
	}
	rec := env.doMove("/api/v1/channels/root/participants/alice/move", modToken, map[string]any{"target_channel_id": env.teamCh.ID}, nil)
	if rec.Code != http.StatusTooManyRequests || decodeErrorCode(t, rec) != "rate_limited" {
		t.Fatalf("rate limit: want 429 rate_limited, got %d (%s)", rec.Code, rec.Body.String())
	}

	// Nil room manager -> 503 livekit_unavailable.
	envNoRooms := newChannelMoveTestEnv(t, WithRoomManager(nil))
	rec = envNoRooms.doMove("/api/v1/channels/root/participants/alice/move", envNoRooms.mintToken("usr_mod", "mumbo-lobby"), map[string]any{"target_channel_id": envNoRooms.teamCh.ID}, nil)
	if rec.Code != http.StatusServiceUnavailable || decodeErrorCode(t, rec) != "livekit_unavailable" {
		t.Fatalf("nil rooms: want 503 livekit_unavailable, got %d (%s)", rec.Code, rec.Body.String())
	}
}
