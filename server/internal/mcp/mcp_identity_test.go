package mcp

import (
	"context"
	"encoding/json"
	"strings"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/acl"
	"github.com/mumbo-org/mumbo/server/internal/audit"
	"github.com/mumbo-org/mumbo/server/internal/auth"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/profile"
	"github.com/mumbo-org/mumbo/server/internal/rbac"
	"github.com/mumbo-org/mumbo/server/internal/users"
)

func newIdentityTestServer(t *testing.T, allowAdmin bool) (*Server, *channel.Store, *events.Log, *audit.MemoryStore, *profile.MemoryProfileStore, *profile.MemoryAvatarStorage, *[]string, string) {
	t.Helper()
	passHash, err := auth.HashPassword("super-instance-passphrase")
	if err != nil {
		t.Fatalf("HashPassword: %v", err)
	}
	cfg := config.Config{
		LiveKitURL:             "ws://127.0.0.1:7880",
		LiveKitAPIKey:          "devkey",
		LiveKitAPISecret:       "super-lk-secret-identity",
		ServerName:             "Mumbo Identity",
		ServerVersion:          "0.1.0",
		ProtocolVersion:        "1",
		TokenTTL:               time.Hour,
		MCPEnabled:             true,
		MCPPath:                "/mcp",
		MCPAllowDebugTools:     false,
		MCPAllowAdminTools:     allowAdmin,
		AuthMode:               string(auth.AuthModePassphrase),
		InstancePassphraseHash: passHash,
		AuthAllowLocalAccounts: true,
	}
	store := channel.NewStore()
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	eventLog := events.NewLog(256)
	auditStore := audit.NewMemoryStore()
	rbacStore := rbac.NewMemoryStore()
	userStore := users.NewMemoryStore()
	profileStore := profile.NewMemoryProfileStore()
	avatarStorage := profile.NewMemoryAvatarStorage(profile.DefaultMaxAvatarBytes)
	authSvc, err := auth.NewService(auth.Options{
		Store:                  auth.NewMemoryStore(),
		Mode:                   auth.AuthModePassphrase,
		InstancePassphraseHash: passHash,
		AllowLocalAccounts:     true,
	})
	if err != nil {
		t.Fatalf("auth.NewService: %v", err)
	}

	var revokedCalls []string
	revoker := users.SessionRevokerFunc(func(_ context.Context, userID, identity string) (int, error) {
		revokedCalls = append(revokedCalls, userID+":"+identity)
		return 3, nil
	})

	srv := NewMumboServer(cfg, store, minter, eventLog, events.NewPresenceStore())
	srv.SetDependencies(Dependencies{
		Audit:          auditStore,
		RBAC:           rbacStore,
		Users:          userStore,
		SessionRevoker: revoker,
		Profiles:       profileStore,
		Avatars:        avatarStorage,
		Auth:           authSvc,
	})
	return srv, store, eventLog, auditStore, profileStore, avatarStorage, &revokedCalls, passHash
}

func TestIdentityCoreTools(t *testing.T) {
	srv, _, _, _, profileStore, avatarStorage, _, passHash := newIdentityTestServer(t, false)
	ctx := context.Background()

	// Seed profile and avatar (1x1 minimal PNG header bytes).
	pngBytes := []byte{0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D}
	meta, err := avatarStorage.Put(ctx, "alice", pngBytes, "image/png")
	if err != nil {
		t.Fatalf("avatar Put: %v", err)
	}
	if _, err := profileStore.SetAvatarMeta(ctx, "alice", meta); err != nil {
		t.Fatalf("SetAvatarMeta: %v", err)
	}
	name := "Alice"
	bio := "Hello Mumbo"
	if _, err := profileStore.Patch(ctx, "alice", profile.PatchInput{DisplayName: &name, Bio: &bio}); err != nil {
		t.Fatalf("profile Patch: %v", err)
	}

	profRes := callToolJSON(t, srv, "get_user_profile", map[string]any{"user_id": "alice"})
	if profRes.IsError {
		t.Fatalf("get_user_profile failed: %+v", profRes)
	}
	var prof profile.Profile
	if err := json.Unmarshal([]byte(profRes.Content[0].Text), &prof); err != nil {
		t.Fatalf("decode profile: %v", err)
	}
	if prof.UserID != "alice" || prof.DisplayName != "Alice" || prof.Bio != "Hello Mumbo" || !prof.HasAvatar || prof.AvatarETag == "" {
		t.Fatalf("unexpected profile: %+v", prof)
	}

	authRes := callToolJSON(t, srv, "get_auth_status", map[string]any{})
	if authRes.IsError {
		t.Fatalf("get_auth_status failed: %+v", authRes)
	}
	authText := authRes.Content[0].Text
	if strings.Contains(authText, passHash) || strings.Contains(authText, "super-instance-passphrase") || strings.Contains(authText, "super-lk-secret-identity") {
		t.Fatalf("get_auth_status leaked secret: %s", authText)
	}
	var status struct {
		Mode                    string `json:"mode"`
		HasInstancePassphrase   bool   `json:"has_instance_passphrase"`
		RequiresSessionForToken bool   `json:"requires_session_for_token"`
		AllowLocalAccounts      bool   `json:"allow_local_accounts"`
	}
	if err := json.Unmarshal([]byte(authText), &status); err != nil {
		t.Fatalf("decode auth status: %v", err)
	}
	if status.Mode != "passphrase" || !status.HasInstancePassphrase || !status.RequiresSessionForToken || !status.AllowLocalAccounts {
		t.Fatalf("unexpected auth status: %+v", status)
	}
}

func TestIdentityAdminRBACUsersProfilesInvitesAndRedaction(t *testing.T) {
	srv, store, eventLog, auditStore, profileStore, avatarStorage, revokedCalls, passHash := newIdentityTestServer(t, true)
	ctx := context.Background()

	// Create child channel for role override inheritance test.
	child, err := store.Create(channel.CreateRequest{Name: "Ops Room", ParentID: channel.RootChannelID})
	if err != nil {
		t.Fatalf("create child channel: %v", err)
	}

	// --- RBAC (7 tools) ---
	listRolesRes := callToolJSON(t, srv, "list_roles", map[string]any{})
	if listRolesRes.IsError || !strings.Contains(listRolesRes.Content[0].Text, `"owner"`) {
		t.Fatalf("list_roles failed: %+v", listRolesRes)
	}
	getRoleRes := callToolJSON(t, srv, "get_role", map[string]any{"role_id": "moderator"})
	if getRoleRes.IsError || !strings.Contains(getRoleRes.Content[0].Text, `"moderator"`) {
		t.Fatalf("get_role failed: %+v", getRoleRes)
	}
	createRoleRes := callToolJSON(t, srv, "create_role", map[string]any{
		"id":          "dj",
		"name":        "DJ",
		"description": "Music room host",
		"rank":        50,
		"allow":       []string{string(acl.PermSpeak), string(acl.PermEnter)},
	})
	if createRoleRes.IsError {
		t.Fatalf("create_role failed: %+v", createRoleRes)
	}
	var createdRole rbac.Role
	_ = json.Unmarshal([]byte(createRoleRes.Content[0].Text), &createdRole)
	updRoleRes := callToolJSON(t, srv, "update_role", map[string]any{
		"role_id":          "dj",
		"name":             "Lead DJ",
		"expected_version": createdRole.Version,
	})
	if updRoleRes.IsError || !strings.Contains(updRoleRes.Content[0].Text, "Lead DJ") {
		t.Fatalf("update_role failed: %+v", updRoleRes)
	}
	// System role deletion must fail.
	if res := callToolJSON(t, srv, "delete_role", map[string]any{"role_id": "owner"}); !res.IsError {
		t.Fatalf("expected system role deletion to fail")
	}
	// Set inherited override on root and verify child inherits it.
	setOvRoot := callToolJSON(t, srv, "set_channel_role_overrides", map[string]any{
		"channel_id":     channel.RootChannelID,
		"inherit_parent": true,
		"overrides": []map[string]any{
			{
				"role_id":             "dj",
				"inherit_to_children": true,
				"allow":               []string{string(acl.PermScreenShare)},
			},
		},
	})
	if setOvRoot.IsError {
		t.Fatalf("set_channel_role_overrides failed: %+v", setOvRoot)
	}
	getOvChild := callToolJSON(t, srv, "get_channel_role_overrides", map[string]any{"channel_id": child.ID})
	if getOvChild.IsError || !strings.Contains(getOvChild.Content[0].Text, `"source_channel_id": "root"`) {
		t.Fatalf("expected inherited override from root, got %+v", getOvChild)
	}

	// --- Users (5 tools) + SessionRevoker ---
	createUserRes := callToolJSON(t, srv, "create_user", map[string]any{
		"id":           "u_alice",
		"identity":     "alice",
		"display_name": "Alice",
		"roles":        []string{"dj"},
	})
	if createUserRes.IsError {
		t.Fatalf("create_user failed: %+v", createUserRes)
	}
	if res := callToolJSON(t, srv, "list_users", map[string]any{"role": "dj", "status": "active"}); res.IsError || !strings.Contains(res.Content[0].Text, "u_alice") {
		t.Fatalf("list_users failed: %+v", res)
	}
	if res := callToolJSON(t, srv, "get_user", map[string]any{"user_id": "u_alice"}); res.IsError || !strings.Contains(res.Content[0].Text, "u_alice") {
		t.Fatalf("get_user failed: %+v", res)
	}
	// Deactivating update_user must invoke SessionRevoker.
	deactRes := callToolJSON(t, srv, "update_user", map[string]any{
		"user_id": "u_alice",
		"status":  "deactivated",
		"reason":  "policy review",
	})
	if deactRes.IsError || !strings.Contains(deactRes.Content[0].Text, `"revoked_sessions": 3`) {
		t.Fatalf("update_user deactivate failed: %+v", deactRes)
	}
	if len(*revokedCalls) != 1 || (*revokedCalls)[0] != "u_alice:alice" {
		t.Fatalf("expected SessionRevoker call on deactivation, got %+v", *revokedCalls)
	}
	// delete_user must invoke SessionRevoker.
	delUserRes := callToolJSON(t, srv, "delete_user", map[string]any{"user_id": "u_alice", "reason": "cleanup"})
	if delUserRes.IsError || !strings.Contains(delUserRes.Content[0].Text, `"revoked_sessions": 3`) {
		t.Fatalf("delete_user failed: %+v", delUserRes)
	}
	if len(*revokedCalls) != 2 || (*revokedCalls)[1] != "u_alice:alice" {
		t.Fatalf("expected SessionRevoker call on delete, got %+v", *revokedCalls)
	}
	// Now custom role can be deleted.
	if res := callToolJSON(t, srv, "delete_role", map[string]any{"role_id": "dj"}); res.IsError {
		t.Fatalf("delete_role failed: %+v", res)
	}

	// --- Profile / Avatar Moderation (3 tools) + bio redaction ---
	secretOldBio := "ULTRA_SENSITIVE_OLD_BIO_987654"
	updProf := callToolJSON(t, srv, "update_user_profile", map[string]any{
		"user_id":      "bob",
		"display_name": "Bob Mod",
		"bio":          secretOldBio,
	})
	if updProf.IsError || !strings.Contains(updProf.Content[0].Text, "Bob Mod") {
		t.Fatalf("update_user_profile failed: %+v", updProf)
	}
	pngBytes := []byte{0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02, 0x03, 0x04}
	meta, err := avatarStorage.Put(ctx, "bob", pngBytes, "image/png")
	if err != nil {
		t.Fatalf("avatar Put: %v", err)
	}
	if _, err := profileStore.SetAvatarMeta(ctx, "bob", meta); err != nil {
		t.Fatalf("SetAvatarMeta: %v", err)
	}
	delAvatar := callToolJSON(t, srv, "delete_user_avatar", map[string]any{"user_id": "bob", "reason": "moderation"})
	if delAvatar.IsError || !strings.Contains(delAvatar.Content[0].Text, `"has_avatar": false`) {
		t.Fatalf("delete_user_avatar failed: %+v", delAvatar)
	}
	resetBio := callToolJSON(t, srv, "reset_user_bio", map[string]any{"user_id": "bob", "reason": "moderation"})
	if resetBio.IsError || !strings.Contains(resetBio.Content[0].Text, `"had_bio": true`) {
		t.Fatalf("reset_user_bio failed: %+v", resetBio)
	}

	// --- Invites (6 tools) + plaintext code redaction ---
	future := time.Now().UTC().Add(24 * time.Hour).Format(time.RFC3339)
	createInvGlobal := callToolJSON(t, srv, "create_invite", map[string]any{
		"label":      "global-beta",
		"note":       "beta cohort",
		"max_uses":   5,
		"expires_at": future,
	})
	if createInvGlobal.IsError {
		t.Fatalf("create_invite global failed: %+v", createInvGlobal)
	}
	var invGlobalRes auth.CreateInviteResult
	if err := json.Unmarshal([]byte(createInvGlobal.Content[0].Text), &invGlobalRes); err != nil {
		t.Fatalf("decode global invite: %v", err)
	}
	if invGlobalRes.Code == "" {
		t.Fatalf("expected plaintext code in direct create_invite response")
	}
	createInvChan := callToolJSON(t, srv, "create_invite", map[string]any{
		"label":      "ops-invite",
		"channel_id": child.ID,
		"max_uses":   2,
	})
	if createInvChan.IsError {
		t.Fatalf("create_invite channel failed: %+v", createInvChan)
	}
	var invChanRes auth.CreateInviteResult
	_ = json.Unmarshal([]byte(createInvChan.Content[0].Text), &invChanRes)

	listByChannel := callToolJSON(t, srv, "list_invites", map[string]any{"channel_id": child.ID})
	if listByChannel.IsError || !strings.Contains(listByChannel.Content[0].Text, invChanRes.Invite.ID) || strings.Contains(listByChannel.Content[0].Text, invGlobalRes.Invite.ID) {
		t.Fatalf("list_invites channel filter mismatch: %+v", listByChannel)
	}
	getInv := callToolJSON(t, srv, "get_invite", map[string]any{"invite_id": invGlobalRes.Invite.ID})
	if getInv.IsError || !strings.Contains(getInv.Content[0].Text, invGlobalRes.Invite.ID) {
		t.Fatalf("get_invite failed: %+v", getInv)
	}
	updInv := callToolJSON(t, srv, "update_invite", map[string]any{
		"invite_id":        invGlobalRes.Invite.ID,
		"label":            "global-beta-v2",
		"clear_expires_at": true,
		"expected_version": invGlobalRes.Invite.Version,
	})
	if updInv.IsError || !strings.Contains(updInv.Content[0].Text, "global-beta-v2") {
		t.Fatalf("update_invite failed: %+v", updInv)
	}
	revInv := callToolJSON(t, srv, "revoke_invite", map[string]any{"invite_id": invGlobalRes.Invite.ID})
	if revInv.IsError || !strings.Contains(revInv.Content[0].Text, `"active": false`) {
		t.Fatalf("revoke_invite failed: %+v", revInv)
	}
	listNoRevoked := callToolJSON(t, srv, "list_invites", map[string]any{"include_revoked": false})
	if listNoRevoked.IsError || strings.Contains(listNoRevoked.Content[0].Text, invGlobalRes.Invite.ID) {
		t.Fatalf("expected revoked invite excluded when include_revoked=false: %+v", listNoRevoked)
	}

	// Read all 3 new admin resources and verify strict redaction.
	forbidden := []string{invGlobalRes.Code, invChanRes.Code, secretOldBio, passHash, "super-instance-passphrase", "super-lk-secret-identity"}
	for _, uri := range []string{"mumbo://server/rbac", "mumbo://server/users", "mumbo://server/invites"} {
		rr, ok := callRPC(t, srv, `{"jsonrpc":"2.0","id":42,"method":"resources/read","params":{"uri":"`+uri+`"}}`)
		if !ok || rr.Error != nil {
			t.Fatalf("resources/read(%s) failed: %+v", uri, rr)
		}
		raw, _ := json.Marshal(rr.Result)
		for _, secret := range forbidden {
			if secret != "" && strings.Contains(string(raw), secret) {
				t.Fatalf("resource %s leaked forbidden value!", uri)
			}
		}
	}

	// Delete invite after reading mumbo://server/invites.
	if res := callToolJSON(t, srv, "delete_invite", map[string]any{"invite_id": invGlobalRes.Invite.ID}); res.IsError {
		t.Fatalf("delete_invite failed: %+v", res)
	}

	// Verify event log and audit log contain zero plaintext invite codes, old bio text, or secrets.
	evRaw, _ := json.Marshal(eventLog.List("", 256))
	auditPage, err := auditStore.Query(ctx, audit.Query{Limit: 200})
	if err != nil {
		t.Fatalf("audit Query: %v", err)
	}
	auditRaw, _ := json.Marshal(auditPage)
	for _, secret := range forbidden {
		if secret != "" && strings.Contains(string(evRaw), secret) {
			t.Fatalf("event log leaked forbidden value!")
		}
		if secret != "" && strings.Contains(string(auditRaw), secret) {
			t.Fatalf("audit log leaked forbidden value!")
		}
	}
}

func TestIdentityAdminResourcesDegradeCleanlyWhenStoresNil(t *testing.T) {
	cfg := config.Config{
		LiveKitURL:         "ws://127.0.0.1:7880",
		LiveKitAPIKey:      "devkey",
		LiveKitAPISecret:   "secret",
		ServerName:         "Mumbo Nil",
		ServerVersion:      "0.1.0",
		ProtocolVersion:    "1",
		TokenTTL:           time.Hour,
		MCPEnabled:         true,
		MCPPath:            "/mcp",
		MCPAllowAdminTools: true,
	}
	minter, _ := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	srv := NewMumboServer(cfg, channel.NewStore(), minter, events.NewLog(16), events.NewPresenceStore())
	for _, uri := range []string{"mumbo://server/rbac", "mumbo://server/users", "mumbo://server/invites"} {
		rr, ok := callRPC(t, srv, `{"jsonrpc":"2.0","id":7,"method":"resources/read","params":{"uri":"`+uri+`"}}`)
		if !ok || rr.Error != nil {
			t.Fatalf("resources/read(%s) with nil stores failed: %+v", uri, rr)
		}
	}
}
