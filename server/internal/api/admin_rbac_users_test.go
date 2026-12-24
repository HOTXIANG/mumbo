package api

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/HOTXIANG/mumbo/server/internal/acl"
	"github.com/HOTXIANG/mumbo/server/internal/adminauth"
	"github.com/HOTXIANG/mumbo/server/internal/audit"
	"github.com/HOTXIANG/mumbo/server/internal/channel"
	"github.com/HOTXIANG/mumbo/server/internal/config"
	"github.com/HOTXIANG/mumbo/server/internal/livekit"
	"github.com/HOTXIANG/mumbo/server/internal/presence"
	"github.com/HOTXIANG/mumbo/server/internal/rbac"
	"github.com/HOTXIANG/mumbo/server/internal/users"
)

func setupRBACUsersTestServer(t *testing.T, opts ...Option) (
	http.Handler,
	*channel.Store,
	*aclSyncMockRoomManager,
	*audit.MemoryStore,
	string,
) {
	t.Helper()
	const adminToken = "rbac-test-bootstrap-token"
	cfg := config.Config{
		ListenAddr:                   ":8080",
		LiveKitURL:                   "ws://localhost:7880",
		LiveKitAPIKey:                "devkey",
		LiveKitAPISecret:             "secret",
		ServerName:                   "Mumbo Test",
		ServerVersion:                "0.1.0",
		ProtocolVersion:              "1",
		TokenTTL:                     time.Hour,
		AdminEnabled:                 true,
		AdminBootstrapToken:          adminToken,
		AdminMutationRateLimitPerMin: 60,
	}
	chStore := channel.NewStore()
	minter, err := livekit.NewMinter("devkey", "secret", time.Hour)
	if err != nil {
		t.Fatalf("new minter: %v", err)
	}
	rooms := &aclSyncMockRoomManager{
		participants: make(map[string][]livekit.ParticipantSnapshot),
	}
	tracker := presence.NewTracker()
	auditStore := audit.NewMemoryStore()

	baseOpts := []Option{
		WithRoomManager(rooms),
		WithPresenceTracker(tracker),
		WithAuditStore(auditStore),
	}
	baseOpts = append(baseOpts, opts...)
	handler := NewHandlerWithOptions(cfg, chStore, minter, minter, nil, baseOpts...)
	return handler, chStore, rooms, auditStore, adminToken
}

func doAdminJSONRequest(t *testing.T, h http.Handler, method, path, token string, body any, headers map[string]string) *httptest.ResponseRecorder {
	t.Helper()
	var buf bytes.Buffer
	if body != nil {
		if err := json.NewEncoder(&buf).Encode(body); err != nil {
			t.Fatalf("encode request body: %v", err)
		}
	}
	req := httptest.NewRequest(method, path, &buf)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	return rec
}

func TestAdminRBACRolesChannelOverridesAndLiveSync(t *testing.T) {
	handler, chStore, rooms, auditStore, adminToken := setupRBACUsersTestServer(t)

	// Create a child channel under root.
	rootID := channel.RootChannelID
	voiceCh, err := chStore.Create(channel.CreateRequest{
		Name:     "Voice Ops",
		ParentID: rootID,
	})
	if err != nil {
		t.Fatalf("create child channel: %v", err)
	}

	// Register alice with "member" role and bob with "moderator" role.
	rec := doAdminJSONRequest(t, handler, http.MethodPost, "/api/v1/admin/users", adminToken, map[string]any{
		"identity":     "alice",
		"display_name": "Alice",
		"roles":        []string{rbac.RoleMember},
	}, nil)
	if rec.Code != http.StatusCreated {
		t.Fatalf("create alice: status=%d body=%s", rec.Code, rec.Body.String())
	}
	rec = doAdminJSONRequest(t, handler, http.MethodPost, "/api/v1/admin/users", adminToken, map[string]any{
		"identity":     "bob",
		"display_name": "Bob",
		"roles":        []string{rbac.RoleModerator},
	}, nil)
	if rec.Code != http.StatusCreated {
		t.Fatalf("create bob: status=%d body=%s", rec.Code, rec.Body.String())
	}

	// Put alice and bob as active participants in voiceCh's LiveKit room.
	rooms.participants[voiceCh.RoomName()] = []livekit.ParticipantSnapshot{
		{
			Identity: "alice",
			Name:     "Alice",
			Tracks:   []livekit.TrackSnapshot{{SID: "TR_MIC_ALICE", Type: "audio", Source: "microphone"}},
		},
		{
			Identity: "bob",
			Name:     "Bob",
			Tracks:   []livekit.TrackSnapshot{{SID: "TR_MIC_BOB", Type: "audio", Source: "microphone"}},
		},
	}

	// List built-in roles.
	rec = doAdminJSONRequest(t, handler, http.MethodGet, "/api/v1/admin/roles", adminToken, nil, nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("list roles: status=%d body=%s", rec.Code, rec.Body.String())
	}
	var roleList adminRolesListResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &roleList); err != nil {
		t.Fatalf("decode roles: %v", err)
	}
	if len(roleList.Roles) != 5 {
		t.Fatalf("expected 5 built-in roles, got %d", len(roleList.Roles))
	}

	// Create a custom role "vip" (rank 50).
	rec = doAdminJSONRequest(t, handler, http.MethodPost, "/api/v1/admin/roles", adminToken, map[string]any{
		"id":          "vip",
		"name":        "VIP",
		"description": "VIP speakers",
		"rank":        50,
		"allow":       []string{"speak", "screen_share"},
	}, nil)
	if rec.Code != http.StatusCreated {
		t.Fatalf("create custom role: status=%d body=%s", rec.Code, rec.Body.String())
	}
	if etag := rec.Header().Get("ETag"); etag != `"1"` {
		t.Fatalf("expected ETag \"1\", got %q", etag)
	}

	// Update custom role with stale If-Match -> 409 version_conflict.
	rec = doAdminJSONRequest(t, handler, http.MethodPatch, "/api/v1/admin/roles/vip", adminToken, map[string]any{
		"name": "VIP Updated",
	}, map[string]string{"If-Match": `"99"`})
	if rec.Code != http.StatusConflict {
		t.Fatalf("expected 409 on stale If-Match, got %d body=%s", rec.Code, rec.Body.String())
	}

	// Put per-channel role override on root inherited to voiceCh: deny speak for member, allow for moderator.
	rec = doAdminJSONRequest(t, handler, http.MethodPut, "/api/v1/admin/channels/"+rootID+"/role-overrides", adminToken, map[string]any{
		"inherit_parent": true,
		"overrides": []map[string]any{
			{"role_id": "member", "inherit_to_children": true, "deny": []string{"speak"}},
			{"role_id": "moderator", "inherit_to_children": true, "allow": []string{"speak"}},
		},
	}, nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("put role overrides: status=%d body=%s", rec.Code, rec.Body.String())
	}
	var putResp adminPutChannelRoleOverridesResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &putResp); err != nil {
		t.Fatalf("decode put overrides response: %v", err)
	}
	if putResp.SyncedParticipants != 2 {
		t.Fatalf("expected 2 synced participants, got %d (errors=%+v)", putResp.SyncedParticipants, putResp.SyncErrors)
	}
	// Alice's mic track should have been muted because member lost speak!
	expectedMute := voiceCh.RoomName() + ":alice:TR_MIC_ALICE"
	if len(rooms.mutedTracks) != 1 || rooms.mutedTracks[0] != expectedMute {
		t.Fatalf("expected alice mic muted via RoomService (%q), got %+v", expectedMute, rooms.mutedTracks)
	}

	// GET /api/v1/channels?identity=alice must reflect my_permissions.speak == false on voiceCh.
	req := httptest.NewRequest(http.MethodGet, "/api/v1/channels?identity=alice", nil)
	chRec := httptest.NewRecorder()
	handler.ServeHTTP(chRec, req)
	if chRec.Code != http.StatusOK {
		t.Fatalf("list channels: status=%d body=%s", chRec.Code, chRec.Body.String())
	}
	var chList channelListResponse
	if err := json.Unmarshal(chRec.Body.Bytes(), &chList); err != nil {
		t.Fatalf("decode channels: %v", err)
	}
	var foundVoice bool
	for _, item := range chList.Channels {
		if item.ID == voiceCh.ID {
			foundVoice = true
			if item.MyPermissions == nil || item.MyPermissions.Speak {
				t.Fatalf("expected alice my_permissions.speak=false on voiceCh, got %+v", item.MyPermissions)
			}
		}
	}
	if !foundVoice {
		t.Fatalf("voiceCh not found in channel list")
	}

	// GET /api/v1/channels?identity=bob must reflect my_permissions.speak == true on voiceCh.
	reqBob := httptest.NewRequest(http.MethodGet, "/api/v1/channels?identity=bob", nil)
	chRecBob := httptest.NewRecorder()
	handler.ServeHTTP(chRecBob, reqBob)
	var chListBob channelListResponse
	if err := json.Unmarshal(chRecBob.Body.Bytes(), &chListBob); err != nil {
		t.Fatalf("decode channels for bob: %v", err)
	}
	for _, item := range chListBob.Channels {
		if item.ID == voiceCh.ID {
			if item.MyPermissions == nil || !item.MyPermissions.Speak {
				t.Fatalf("expected bob my_permissions.speak=true on voiceCh, got %+v", item.MyPermissions)
			}
		}
	}

	// Stale If-Match on channel role overrides returns 409 version_conflict.
	rec = doAdminJSONRequest(t, handler, http.MethodPut, "/api/v1/admin/channels/"+rootID+"/role-overrides", adminToken, map[string]any{
		"inherit_parent": true,
		"overrides":      []map[string]any{},
	}, map[string]string{"If-Match": `"99"`})
	if rec.Code != http.StatusConflict {
		t.Fatalf("expected 409 on stale overrides If-Match, got %d body=%s", rec.Code, rec.Body.String())
	}

	// Built-in system role cannot be deleted.
	rec = doAdminJSONRequest(t, handler, http.MethodDelete, "/api/v1/admin/roles/owner", adminToken, nil, nil)
	if rec.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 deleting system role, got %d body=%s", rec.Code, rec.Body.String())
	}

	// Audit entries recorded for role & override mutations.
	page, err := auditStore.Query(context.Background(), audit.Query{Limit: 50})
	if err != nil {
		t.Fatalf("query audit: %v", err)
	}
	var sawRoleCreate, sawOverrideUpdate bool
	for _, e := range page.Entries {
		if e.Action == "admin.role.create" && e.Target == "vip" {
			sawRoleCreate = true
		}
		if e.Action == "admin.channel.role_overrides.update" && e.Target == rootID {
			sawOverrideUpdate = true
		}
	}
	if !sawRoleCreate || !sawOverrideUpdate {
		t.Fatalf("expected audit entries for role create and override update, got %+v", page.Entries)
	}
}

func TestAdminUsersDeactivateDeleteSessionRevocationAndAuditRedaction(t *testing.T) {
	var revokedUserIDs []string
	revoker := users.SessionRevokerFunc(func(_ context.Context, userID, _ string) (int, error) {
		revokedUserIDs = append(revokedUserIDs, userID)
		return 2, nil
	})
	handler, chStore, rooms, auditStore, adminToken := setupRBACUsersTestServer(t, WithSessionRevoker(revoker))

	// Create registered user "charlie".
	rec := doAdminJSONRequest(t, handler, http.MethodPost, "/api/v1/admin/users", adminToken, map[string]any{
		"identity":     "charlie",
		"display_name": "Charlie",
		"roles":        []string{rbac.RoleMember},
	}, nil)
	if rec.Code != http.StatusCreated {
		t.Fatalf("create charlie: status=%d body=%s", rec.Code, rec.Body.String())
	}
	var created users.User
	if err := json.Unmarshal(rec.Body.Bytes(), &created); err != nil {
		t.Fatalf("decode created user: %v", err)
	}

	// Place charlie in root LiveKit room.
	rootCh, err := chStore.Get(channel.RootChannelID)
	if err != nil {
		t.Fatalf("get root channel: %v", err)
	}
	rootRoom := rootCh.RoomName()
	rooms.participants[rootRoom] = []livekit.ParticipantSnapshot{{Identity: "charlie", Name: "Charlie"}}

	// Stale If-Match on PATCH returns 409 version_conflict.
	rec = doAdminJSONRequest(t, handler, http.MethodPatch, "/api/v1/admin/users/"+created.ID, adminToken, map[string]any{
		"display_name": "Charlie Renamed",
	}, map[string]string{"If-Match": `"99"`})
	if rec.Code != http.StatusConflict {
		t.Fatalf("expected 409 on stale If-Match, got %d body=%s", rec.Code, rec.Body.String())
	}

	// Deactivate charlie with a secret-looking bearer token in reason (must be redacted in audit!).
	rec = doAdminJSONRequest(t, handler, http.MethodPatch, "/api/v1/admin/users/"+created.ID, adminToken, map[string]any{
		"status": "deactivated",
		"reason": "compromised Bearer secret_jwt_token_value",
	}, map[string]string{"If-Match": `"1"`})
	if rec.Code != http.StatusOK {
		t.Fatalf("deactivate charlie: status=%d body=%s", rec.Code, rec.Body.String())
	}
	var mutResp adminUserMutationResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &mutResp); err != nil {
		t.Fatalf("decode deactivate resp: %v", err)
	}
	if mutResp.Status != users.StatusDeactivated || mutResp.RevokedSessions != 2 || len(mutResp.DisconnectedRooms) != 1 {
		t.Fatalf("unexpected deactivate response: %+v", mutResp)
	}
	expectedRemove := rootRoom + ":charlie"
	if len(rooms.removed) != 1 || rooms.removed[0] != expectedRemove {
		t.Fatalf("expected RemoveParticipant for charlie (%q), got %+v", expectedRemove, rooms.removed)
	}

	// Deactivated user must be rejected on POST /api/v1/channels/{id}/token with 403 user_deactivated.
	tokenRec := doAdminJSONRequest(t, handler, http.MethodPost, "/api/v1/channels/"+channel.RootChannelID+"/token", "", map[string]any{
		"identity":     "charlie",
		"display_name": "Charlie",
	}, nil)
	if tokenRec.Code != http.StatusForbidden || !strings.Contains(tokenRec.Body.String(), "user_deactivated") {
		t.Fatalf("expected 403 user_deactivated for deactivated user, got %d body=%s", tokenRec.Code, tokenRec.Body.String())
	}

	// Delete charlie with stale version -> 409, then valid If-Match -> 200.
	rec = doAdminJSONRequest(t, handler, http.MethodDelete, "/api/v1/admin/users/"+created.ID, adminToken, nil, map[string]string{"If-Match": `"1"`})
	if rec.Code != http.StatusConflict {
		t.Fatalf("expected 409 on stale delete If-Match, got %d body=%s", rec.Code, rec.Body.String())
	}
	rooms.participants[rootRoom] = []livekit.ParticipantSnapshot{{Identity: "charlie", Name: "Charlie"}}
	rec = doAdminJSONRequest(t, handler, http.MethodDelete, "/api/v1/admin/users/"+created.ID, adminToken, nil, map[string]string{"If-Match": `"2"`})
	if rec.Code != http.StatusOK {
		t.Fatalf("delete charlie: status=%d body=%s", rec.Code, rec.Body.String())
	}
	if len(revokedUserIDs) != 2 {
		t.Fatalf("expected session revoker called on deactivate and delete, got %v", revokedUserIDs)
	}

	// Confirm DELETE /api/v1/admin/users/{id}/bio is NOT implemented here (owned by #318).
	bioRec := doAdminJSONRequest(t, handler, http.MethodDelete, "/api/v1/admin/users/"+created.ID+"/bio", adminToken, nil, nil)
	if bioRec.Code != http.StatusNotFound && bioRec.Code != http.StatusMethodNotAllowed {
		t.Fatalf("expected /bio endpoint to be absent (404/405), got %d", bioRec.Code)
	}

	// Confirm audit log recorded redacted deactivation reason (never raw bearer secret).
	page, err := auditStore.Query(context.Background(), audit.Query{Action: "admin.user.deactivate", Limit: 10})
	if err != nil || len(page.Entries) != 1 {
		t.Fatalf("expected 1 deactivate audit entry, got %+v err=%v", page.Entries, err)
	}
	if strings.Contains(page.Entries[0].Reason, "secret_jwt_token_value") {
		t.Fatalf("audit reason leaked secret token: %q", page.Entries[0].Reason)
	}
}

func TestAdminRBACAndRateLimitingEnforcement(t *testing.T) {
	now := time.Date(2026, 12, 24, 15, 0, 0, 0, time.UTC)
	sessStore := adminauth.NewMemorySessionStoreWithClock(func() time.Time { return now })
	if err := sessStore.Create(context.Background(), adminauth.Session{
		ID:         "viewer-sess-id",
		Subject:    "viewer-1",
		Role:       adminauth.RoleViewer,
		AuthMethod: adminauth.AuthMethodSession,
		CSRFToken:  "viewer-csrf",
		CreatedAt:  now,
		ExpiresAt:  now.Add(time.Hour),
	}); err != nil {
		t.Fatalf("create viewer session: %v", err)
	}
	svc, err := adminauth.NewService(adminauth.Options{
		BootstrapToken: "admin-secret-token",
		Store:          sessStore,
		Clock:          func() time.Time { return now },
	})
	if err != nil {
		t.Fatalf("new admin service: %v", err)
	}
	handler, _, _, _, _ := setupRBACUsersTestServer(
		t,
		WithAdminService(svc),
		WithAdminMutationRateLimiter(1, func() time.Time { return now }),
	)

	viewerHeaders := map[string]string{
		"Cookie":       adminauth.SessionCookieName + "=viewer-sess-id",
		"X-CSRF-Token": "viewer-csrf",
	}
	// Viewer can list roles and users, but cannot create a role or user (403).
	if rec := doAdminJSONRequest(t, handler, http.MethodGet, "/api/v1/admin/roles", "", nil, viewerHeaders); rec.Code != http.StatusOK {
		t.Fatalf("viewer list roles failed: %d body=%s", rec.Code, rec.Body.String())
	}
	if rec := doAdminJSONRequest(t, handler, http.MethodPost, "/api/v1/admin/roles", "", map[string]any{
		"id": "custom1", "name": "Custom 1", "rank": 20, "allow": []string{"speak"},
	}, viewerHeaders); rec.Code != http.StatusForbidden {
		t.Fatalf("expected 403 for viewer creating role, got %d", rec.Code)
	}
	if rec := doAdminJSONRequest(t, handler, http.MethodPost, "/api/v1/admin/users", "", map[string]any{
		"identity": "u1",
	}, viewerHeaders); rec.Code != http.StatusForbidden {
		t.Fatalf("expected 403 for viewer creating user, got %d", rec.Code)
	}

	// Admin first mutation succeeds; second within same window hits rate limit (429).
	if rec := doAdminJSONRequest(t, handler, http.MethodPost, "/api/v1/admin/users", "admin-secret-token", map[string]any{
		"identity": "u1",
	}, nil); rec.Code != http.StatusCreated {
		t.Fatalf("admin create user 1 failed: %d body=%s", rec.Code, rec.Body.String())
	}
	rec := doAdminJSONRequest(t, handler, http.MethodPost, "/api/v1/admin/users", "admin-secret-token", map[string]any{
		"identity": "u2",
	}, nil)
	if rec.Code != http.StatusTooManyRequests {
		t.Fatalf("expected 429 rate_limited on second mutation, got %d body=%s", rec.Code, rec.Body.String())
	}
	if rec.Header().Get("Retry-After") == "" {
		t.Fatalf("expected Retry-After header on 429 response")
	}
	_ = acl.PermSpeak
}
