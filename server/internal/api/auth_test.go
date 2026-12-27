package api

import (
	"bytes"
	"encoding/json"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	lkauth "github.com/livekit/protocol/auth"
	"github.com/mumbo-org/mumbo/server/internal/audit"
	"github.com/mumbo-org/mumbo/server/internal/auth"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
)

func newHybridAuthTestServer(
	t *testing.T,
	authMode string,
	passphraseHash string,
) (http.Handler, http.Handler, *events.Log, audit.Store, *bytes.Buffer, string) {
	t.Helper()
	const (
		apiKey     = "devkey"
		apiSecret  = "super-secret-dev-key-at-least-32-bytes"
		adminToken = "test-admin-bootstrap-token-value"
	)
	store := channel.NewStore()
	minter, err := livekit.NewMinter(apiKey, apiSecret, 10*time.Minute)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	evLog := events.NewLog(128)
	auditStore := audit.NewMemoryStore()
	authStore := auth.NewMemoryStore()
	var logBuf bytes.Buffer
	logger := slog.New(slog.NewTextHandler(&logBuf, nil))

	cfg := config.Config{
		ListenAddr:             ":8080",
		LiveKitURL:             "ws://localhost:7880",
		LiveKitAPIKey:          apiKey,
		LiveKitAPISecret:       apiSecret,
		ServerName:             "Mumbo",
		ServerVersion:          "0.1.0",
		ProtocolVersion:        "1",
		TokenTTL:               10 * time.Minute,
		ShutdownTimeout:        5 * time.Second,
		AdminEnabled:           true,
		AdminBootstrapToken:    adminToken,
		AuthMode:               authMode,
		InstancePassphraseHash: passphraseHash,
		AuthAccessTokenTTL:     15 * time.Minute,
		AuthRefreshTokenTTL:    24 * time.Hour,
		AuthAllowLocalAccounts: true,
		AuthRateLimitPerMin:    60,
	}

	mainHandler := NewHandlerWithOptions(cfg, store, minter, minter, logger,
		WithEventLog(evLog),
		WithAuditStore(auditStore),
		WithAuthStore(authStore),
	)
	dedicatedAdmin := NewAdminHandlerWithOptions(cfg, nil, logger,
		WithEventLog(evLog),
		WithAuditStore(auditStore),
		WithAuthStore(authStore),
	)
	return mainHandler, dedicatedAdmin, evLog, auditStore, &logBuf, adminToken
}

func doJSONWithBearer(t *testing.T, h http.Handler, method, path, bearer string, body any) *httptest.ResponseRecorder {
	t.Helper()
	var buf bytes.Buffer
	if body != nil {
		if err := json.NewEncoder(&buf).Encode(body); err != nil {
			t.Fatalf("encode request body: %v", err)
		}
	}
	req := httptest.NewRequest(method, path, &buf)
	req.Header.Set("Content-Type", "application/json")
	if bearer != "" {
		req.Header.Set("Authorization", "Bearer "+bearer)
	}
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	return rec
}

func TestHybridAuthLifecycleTokenBindingAndRedaction(t *testing.T) {
	h, _, evLog, _, logBuf, _ := newHybridAuthTestServer(t, string(auth.AuthModeOptional), "")

	// 1. Backward-compatible guest channel token still works in optional mode.
	guestRec := doJSON(t, h, http.MethodPost, "/api/v1/channels/root/token", map[string]any{
		"identity":     "legacy-guest",
		"display_name": "Legacy Guest",
	})
	if guestRec.Code != http.StatusOK {
		t.Fatalf("legacy guest token expected 200, got %d: %s", guestRec.Code, guestRec.Body.String())
	}

	// 2. Create auth session.
	sessRec := doJSON(t, h, http.MethodPost, "/api/v1/auth/session", map[string]any{
		"mode":         "guest",
		"display_name": "Alice Display",
	})
	if sessRec.Code != http.StatusCreated {
		t.Fatalf("auth session expected 201, got %d: %s", sessRec.Code, sessRec.Body.String())
	}
	if sessRec.Header().Get("Cache-Control") != "no-store" {
		t.Fatal("expected Cache-Control: no-store on /api/v1/auth/session")
	}
	var sess auth.SessionResult
	if err := json.Unmarshal(sessRec.Body.Bytes(), &sess); err != nil {
		t.Fatalf("decode session response: %v", err)
	}

	// 3. /api/v1/auth/me returns stable user_id.
	meRec := doJSONWithBearer(t, h, http.MethodGet, "/api/v1/auth/me", sess.AccessToken, nil)
	if meRec.Code != http.StatusOK {
		t.Fatalf("auth/me expected 200, got %d: %s", meRec.Code, meRec.Body.String())
	}
	var me auth.MeResult
	if err := json.Unmarshal(meRec.Body.Bytes(), &me); err != nil {
		t.Fatalf("decode me: %v", err)
	}
	if me.User.ID != sess.User.ID {
		t.Fatalf("expected user_id %q, got %q", sess.User.ID, me.User.ID)
	}

	// 4. Channel token and token/refresh bind JWT identity (sub) strictly to stable user_id,
	// even if caller supplies a different spoofed identity in body.
	tokRec := doJSONWithBearer(t, h, http.MethodPost, "/api/v1/channels/root/token", sess.AccessToken, map[string]any{
		"identity":     "spoofed-identity",
		"display_name": "Alice Renamed",
	})
	if tokRec.Code != http.StatusOK {
		t.Fatalf("authenticated channel token expected 200, got %d: %s", tokRec.Code, tokRec.Body.String())
	}
	var tokResp joinTokenResponse
	if err := json.Unmarshal(tokRec.Body.Bytes(), &tokResp); err != nil {
		t.Fatalf("decode join token: %v", err)
	}
	if tokResp.Identity != sess.User.ID {
		t.Fatalf("expected response identity bound to %q, got %q", sess.User.ID, tokResp.Identity)
	}
	if tokResp.DisplayName != "Alice Renamed" {
		t.Fatalf("expected mutable display_name Alice Renamed, got %q", tokResp.DisplayName)
	}
	verifier, err := lkauth.ParseAPIToken(tokResp.Token)
	if err != nil {
		t.Fatalf("ParseAPIToken: %v", err)
	}
	_, claims, err := verifier.Verify("super-secret-dev-key-at-least-32-bytes")
	if err != nil {
		t.Fatalf("Verify JWT: %v", err)
	}
	if claims.Identity != sess.User.ID {
		t.Fatalf("expected JWT sub=%q, got %q", sess.User.ID, claims.Identity)
	}

	// Token refresh also binds JWT identity to user_id.
	refTokRec := doJSONWithBearer(t, h, http.MethodPost, "/api/v1/channels/root/token/refresh", sess.AccessToken, map[string]any{
		"identity": "spoofed-again",
	})
	if refTokRec.Code != http.StatusOK {
		t.Fatalf("authenticated token/refresh expected 200, got %d: %s", refTokRec.Code, refTokRec.Body.String())
	}
	var refTokResp joinTokenResponse
	_ = json.Unmarshal(refTokRec.Body.Bytes(), &refTokResp)
	if refTokResp.Identity != sess.User.ID {
		t.Fatalf("expected refreshed identity %q, got %q", sess.User.ID, refTokResp.Identity)
	}

	// 5. Refresh rotation works and reusing consumed refresh token revokes family.
	rotRec := doJSON(t, h, http.MethodPost, "/api/v1/auth/refresh", map[string]any{
		"refresh_token": sess.RefreshToken,
	})
	if rotRec.Code != http.StatusOK {
		t.Fatalf("auth/refresh expected 200, got %d: %s", rotRec.Code, rotRec.Body.String())
	}
	var rot auth.SessionResult
	_ = json.Unmarshal(rotRec.Body.Bytes(), &rot)

	reuseRec := doJSON(t, h, http.MethodPost, "/api/v1/auth/refresh", map[string]any{
		"refresh_token": sess.RefreshToken,
	})
	if reuseRec.Code != http.StatusUnauthorized {
		t.Fatalf("reused refresh token expected 401, got %d: %s", reuseRec.Code, reuseRec.Body.String())
	}
	var errEnv errorEnvelope
	_ = json.Unmarshal(reuseRec.Body.Bytes(), &errEnv)
	if errEnv.Error.Code != "refresh_token_reused" {
		t.Fatalf("expected error.code=refresh_token_reused, got %q", errEnv.Error.Code)
	}
	afterRevokeMe := doJSONWithBearer(t, h, http.MethodGet, "/api/v1/auth/me", rot.AccessToken, nil)
	if afterRevokeMe.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 after family revocation, got %d", afterRevokeMe.Code)
	}

	// 6. Logout revokes active session family cleanly.
	sess2Rec := doJSON(t, h, http.MethodPost, "/api/v1/auth/session", map[string]any{"display_name": "Bob"})
	var sess2 auth.SessionResult
	_ = json.Unmarshal(sess2Rec.Body.Bytes(), &sess2)
	logoutRec := doJSONWithBearer(t, h, http.MethodPost, "/api/v1/auth/logout", sess2.AccessToken, nil)
	if logoutRec.Code != http.StatusNoContent {
		t.Fatalf("logout expected 204, got %d", logoutRec.Code)
	}
	if rec := doJSONWithBearer(t, h, http.MethodGet, "/api/v1/auth/me", sess2.AccessToken, nil); rec.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 after logout, got %d", rec.Code)
	}

	// 7. Zero secrets leaked into logs or events.Log.
	secrets := []string{
		sess.AccessToken,
		sess.RefreshToken,
		rot.AccessToken,
		rot.RefreshToken,
		sess2.AccessToken,
		sess2.RefreshToken,
		tokResp.Token,
		refTokResp.Token,
	}
	for _, secret := range secrets {
		if strings.Contains(logBuf.String(), secret) {
			t.Fatal("server logs leaked raw auth token or JWT")
		}
		for _, ev := range evLog.List("", 0) {
			raw, _ := json.Marshal(ev)
			if strings.Contains(string(raw), secret) {
				t.Fatalf("events.Log leaked raw secret: %s", string(raw))
			}
		}
	}
}

func TestPassphraseModeAndAdminInviteCRUD(t *testing.T) {
	const rawPassphrase = "very-secret-instance-passphrase"
	passHash, err := auth.HashPassword(rawPassphrase)
	if err != nil {
		t.Fatalf("HashPassword: %v", err)
	}
	h, dedicatedAdmin, evLog, _, logBuf, adminToken := newHybridAuthTestServer(t, string(auth.AuthModePassphrase), passHash)

	// /api/v1/status reports allow_anonymous=false.
	statusRec := doJSON(t, h, http.MethodGet, "/api/v1/status", nil)
	var status map[string]any
	_ = json.Unmarshal(statusRec.Body.Bytes(), &status)
	if status["allow_anonymous"] != false {
		t.Fatalf("expected allow_anonymous=false in passphrase mode, got %+v", status)
	}

	// Unauthenticated channel token request rejected.
	unauthTok := doJSON(t, h, http.MethodPost, "/api/v1/channels/root/token", map[string]any{"identity": "anon"})
	if unauthTok.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 auth_required in passphrase mode, got %d: %s", unauthTok.Code, unauthTok.Body.String())
	}

	// /api/v1/admin/config must redact instance_passphrase_hash.
	cfgRec := doJSONWithBearer(t, h, http.MethodGet, "/api/v1/admin/config", adminToken, nil)
	if cfgRec.Code != http.StatusOK {
		t.Fatalf("admin config expected 200, got %d", cfgRec.Code)
	}
	if strings.Contains(cfgRec.Body.String(), passHash) || strings.Contains(cfgRec.Body.String(), rawPassphrase) {
		t.Fatal("admin config leaked passphrase or hash")
	}

	// Create one-time invite via admin endpoint.
	createRec := doJSONWithBearer(t, h, http.MethodPost, "/api/v1/admin/invites", adminToken, map[string]any{
		"label":    "VIP Guest",
		"max_uses": 1,
	})
	if createRec.Code != http.StatusCreated {
		t.Fatalf("create invite expected 201, got %d: %s", createRec.Code, createRec.Body.String())
	}
	var created auth.CreateInviteResult
	if err := json.Unmarshal(createRec.Body.Bytes(), &created); err != nil {
		t.Fatalf("decode create invite: %v", err)
	}
	if created.Code == "" || created.Invite.ID == "" {
		t.Fatalf("expected non-empty invite code and id: %+v", created)
	}

	// Dedicated admin listener sees the same invite store without exposing raw code.
	listRec := doJSONWithBearer(t, dedicatedAdmin, http.MethodGet, "/api/v1/admin/invites", adminToken, nil)
	if listRec.Code != http.StatusOK {
		t.Fatalf("dedicated admin list invites expected 200, got %d: %s", listRec.Code, listRec.Body.String())
	}
	if strings.Contains(listRec.Body.String(), created.Code) {
		t.Fatal("admin invite list leaked plaintext invite code")
	}

	// Update invite via PATCH with If-Match optimistic locking.
	patchReq := httptest.NewRequest(http.MethodPatch, "/api/v1/admin/invites/"+created.Invite.ID, strings.NewReader(`{"label":"Updated VIP","max_uses":2}`))
	patchReq.Header.Set("Content-Type", "application/json")
	patchReq.Header.Set("Authorization", "Bearer "+adminToken)
	patchReq.Header.Set("If-Match", `"1"`)
	patchRec := httptest.NewRecorder()
	h.ServeHTTP(patchRec, patchReq)
	if patchRec.Code != http.StatusOK {
		t.Fatalf("patch invite expected 200, got %d: %s", patchRec.Code, patchRec.Body.String())
	}

	// Wrong passphrase denied; valid invite succeeds.
	if rec := doJSON(t, h, http.MethodPost, "/api/v1/auth/session", map[string]any{"mode": "passphrase", "passphrase": "nope"}); rec.Code != http.StatusForbidden {
		t.Fatalf("wrong passphrase expected 403, got %d", rec.Code)
	}
	invSessRec := doJSON(t, h, http.MethodPost, "/api/v1/auth/session", map[string]any{"invite_code": created.Code, "display_name": "Guest"})
	if invSessRec.Code != http.StatusCreated {
		t.Fatalf("invite session expected 201, got %d: %s", invSessRec.Code, invSessRec.Body.String())
	}

	// Revoke and delete invite.
	revokeRec := doJSONWithBearer(t, h, http.MethodPost, "/api/v1/admin/invites/"+created.Invite.ID+"/revoke", adminToken, nil)
	if revokeRec.Code != http.StatusOK {
		t.Fatalf("revoke invite expected 200, got %d: %s", revokeRec.Code, revokeRec.Body.String())
	}
	afterRevoke := doJSON(t, h, http.MethodPost, "/api/v1/auth/session", map[string]any{"invite_code": created.Code})
	if afterRevoke.Code != http.StatusForbidden {
		t.Fatalf("revoked invite expected 403, got %d", afterRevoke.Code)
	}
	delRec := doJSONWithBearer(t, h, http.MethodDelete, "/api/v1/admin/invites/"+created.Invite.ID, adminToken, nil)
	if delRec.Code != http.StatusNoContent {
		t.Fatalf("delete invite expected 204, got %d", delRec.Code)
	}

	// Check redaction across logs and event buffer.
	for _, secret := range []string{rawPassphrase, passHash, created.Code, adminToken} {
		if strings.Contains(logBuf.String(), secret) {
			t.Fatal("logs leaked sensitive auth/invite secret")
		}
		for _, ev := range evLog.List("", 0) {
			raw, _ := json.Marshal(ev)
			if strings.Contains(string(raw), secret) {
				t.Fatalf("events.Log leaked sensitive auth/invite secret: %s", string(raw))
			}
		}
	}
}
