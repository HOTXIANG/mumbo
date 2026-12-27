package api

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/policy"
)

func newPolicyTestEnv(t *testing.T, policyStore policy.Store, opts ...Option) (
	http.Handler,
	http.Handler,
	map[adminauth.Role]*http.Cookie,
	map[adminauth.Role]string,
) {
	t.Helper()
	now := time.Date(2026, 12, 24, 12, 0, 0, 0, time.UTC)
	sessions := adminauth.NewMemorySessionStoreWithClock(func() time.Time { return now })

	roleCookies := make(map[adminauth.Role]*http.Cookie)
	roleCSRFs := make(map[adminauth.Role]string)
	for _, role := range []adminauth.Role{adminauth.RoleViewer, adminauth.RoleModerator, adminauth.RoleAdmin} {
		id := "sess-" + string(role)
		csrf := "csrf-" + string(role)
		err := sessions.Create(context.Background(), adminauth.Session{
			ID:         id,
			Subject:    "user-" + string(role),
			Role:       role,
			CSRFToken:  csrf,
			AuthMethod: adminauth.AuthMethodSession,
			CreatedAt:  now,
			ExpiresAt:  now.Add(time.Hour),
		})
		if err != nil {
			t.Fatalf("create session %s: %v", role, err)
		}
		roleCookies[role] = &http.Cookie{Name: adminauth.SessionCookieName, Value: id}
		roleCSRFs[role] = csrf
	}

	cfg := config.Config{
		ListenAddr:          ":0",
		LiveKitURL:          "ws://localhost:7880",
		LiveKitAPIKey:       testAPIKey,
		LiveKitAPISecret:    testAPISecret,
		ServerName:          "Mumbo Policy Test",
		ServerVersion:       "0.1.0",
		ProtocolVersion:     "1",
		TokenTTL:            time.Hour,
		ShutdownTimeout:     5 * time.Second,
		AdminEnabled:        true,
		AdminListenAddr:     config.DefaultAdminListenAddr,
		AdminBootstrapToken: "bootstrap-policy-secret",
		TrustedProxies:      []netip.Prefix{netip.MustParsePrefix("10.0.0.0/8")},
	}
	adminSvc, err := adminauth.NewService(adminauth.Options{
		BootstrapToken: cfg.AdminBootstrapToken,
		Store:          sessions,
		TrustedProxies: cfg.TrustedProxies,
		CookiePath:     adminauth.SharedCookiePath,
		Clock:          func() time.Time { return now },
	})
	if err != nil {
		t.Fatalf("adminauth.NewService: %v", err)
	}

	store := channel.NewStore()
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("livekit.NewMinter: %v", err)
	}

	baseOpts := append([]Option{
		WithAdminService(adminSvc),
		WithPolicyStore(policyStore),
	}, opts...)
	shared := NewHandlerWithOptions(cfg, store, minter, minter, nil, baseOpts...)
	dedicated := NewAdminHandlerWithOptions(cfg, adminSvc, nil, WithPolicyStore(policyStore))
	return shared, dedicated, roleCookies, roleCSRFs
}

func doAuthedJSON(
	t *testing.T,
	h http.Handler,
	method string,
	path string,
	cookie *http.Cookie,
	csrf string,
	body any,
	headers map[string]string,
) *httptest.ResponseRecorder {
	t.Helper()
	var buf bytes.Buffer
	if body != nil {
		if err := json.NewEncoder(&buf).Encode(body); err != nil {
			t.Fatalf("encode body: %v", err)
		}
	}
	req := httptest.NewRequest(method, path, &buf)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if cookie != nil {
		req.AddCookie(cookie)
	}
	if csrf != "" {
		req.Header.Set(adminauth.CSRFHeaderName, csrf)
	}
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	return rec
}

func TestAdminPolicyRoutesFailClosedWhenDisabled(t *testing.T) {
	h := newTestHandler(t)
	for _, tc := range []struct {
		method string
		path   string
	}{
		{http.MethodGet, "/api/v1/admin/bans"},
		{http.MethodPost, "/api/v1/admin/bans"},
		{http.MethodGet, "/api/v1/admin/bans/b1"},
		{http.MethodPatch, "/api/v1/admin/bans/b1"},
		{http.MethodDelete, "/api/v1/admin/bans/b1"},
		{http.MethodGet, "/api/v1/admin/allowlist"},
		{http.MethodPut, "/api/v1/admin/allowlist"},
		{http.MethodPost, "/api/v1/admin/allowlist/alice"},
		{http.MethodDelete, "/api/v1/admin/allowlist/alice"},
	} {
		rec := doJSON(t, h, tc.method, tc.path, nil)
		if rec.Code != http.StatusNotFound {
			t.Errorf("%s %s with admin disabled: got %d, want 404", tc.method, tc.path, rec.Code)
		}
	}
}

func TestAdminPolicyRBACMaskingOptimisticLockAndHooks(t *testing.T) {
	now := time.Date(2026, 12, 24, 12, 0, 0, 0, time.UTC)
	policyPath := filepath.Join(t.TempDir(), "policy.json")
	pStore, err := policy.NewFileStore(policyPath, policy.WithClock(func() time.Time { return now }))
	if err != nil {
		t.Fatalf("NewFileStore: %v", err)
	}

	var (
		mu             sync.Mutex
		kickedBans     []policy.Ban
		recordedAudits []PolicyAuditEvent
	)
	disconnectHook := func(_ context.Context, ban policy.Ban) (int, error) {
		mu.Lock()
		defer mu.Unlock()
		kickedBans = append(kickedBans, ban)
		return 2, nil
	}
	auditHook := func(_ context.Context, ev PolicyAuditEvent) {
		mu.Lock()
		defer mu.Unlock()
		recordedAudits = append(recordedAudits, ev)
	}

	h, dedicated, cookies, csrfs := newPolicyTestEnv(
		t,
		pStore,
		WithDisconnectHook(disconnectHook),
		WithPolicyAuditHook(auditHook),
	)

	// Malformed IPv6, wildcard prefixes, and short IPv4-mapped IPv6 prefixes rejected with 400.
	for _, badIP := range []string{
		"2001:db8::/129",
		"2001:db8::1%eth0",
		"fe80::1::2",
		"not-an-ip",
		"0.0.0.0/0",
		"::/0",
		"192.0.2.1/0",
		"::ffff:0:0/96",
		"::ffff:192.0.2.1/80",
	} {
		rec := doAuthedJSON(t, h, http.MethodPost, "/api/v1/admin/bans", cookies[adminauth.RoleAdmin], csrfs[adminauth.RoleAdmin], map[string]any{
			"ip_cidr": badIP,
			"reason":  "bad input test",
		}, nil)
		if rec.Code != http.StatusBadRequest {
			t.Fatalf("bad ip_cidr %q: got %d (%s), want 400", badIP, rec.Code, rec.Body.String())
		}
		if !strings.Contains(rec.Body.String(), `"invalid_ip_cidr"`) {
			t.Fatalf("expected invalid_ip_cidr code for %q, got %s", badIP, rec.Body.String())
		}
	}

	// Admin creates an IPv6 CIDR ban with disconnect_active=true.
	exp := now.Add(time.Hour)
	rec := doAuthedJSON(t, h, http.MethodPost, "/api/v1/admin/bans", cookies[adminauth.RoleAdmin], csrfs[adminauth.RoleAdmin], map[string]any{
		"ip_cidr":           "2001:db8:abcd::42/64",
		"reason":            "spam",
		"expires_at":        exp,
		"disconnect_active": true,
	}, nil)
	if rec.Code != http.StatusCreated {
		t.Fatalf("admin create IPv6 ban: got %d (%s), want 201", rec.Code, rec.Body.String())
	}
	if rec.Header().Get("ETag") != `"1"` {
		t.Fatalf("expected ETag \"1\", got %q", rec.Header().Get("ETag"))
	}
	var ipBanResp createBanResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &ipBanResp); err != nil {
		t.Fatalf("decode ban response: %v", err)
	}
	if ipBanResp.IPCIDR != "2001:db8:abcd::/64" || ipBanResp.DisconnectedCount == nil || *ipBanResp.DisconnectedCount != 2 {
		t.Fatalf("unexpected create response: %+v", ipBanResp)
	}

	// Disconnect hook was called once.
	mu.Lock()
	if len(kickedBans) != 1 || kickedBans[0].ID != ipBanResp.ID {
		mu.Unlock()
		t.Fatalf("expected disconnect hook for %s, got %+v", ipBanResp.ID, kickedBans)
	}
	mu.Unlock()

	// Viewer sees masked IP/CIDR on GET list and GET by id; cannot mutate.
	rec = doAuthedJSON(t, h, http.MethodGet, "/api/v1/admin/bans", cookies[adminauth.RoleViewer], "", nil, nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("viewer GET bans: got %d", rec.Code)
	}
	if strings.Contains(rec.Body.String(), "2001:db8:abcd::/64") || !strings.Contains(rec.Body.String(), "2001:db8::*/64") {
		t.Fatalf("viewer response did not mask IPv6 CIDR properly: %s", rec.Body.String())
	}
	rec = doAuthedJSON(t, h, http.MethodGet, "/api/v1/admin/bans/"+ipBanResp.ID, cookies[adminauth.RoleViewer], "", nil, nil)
	if rec.Code != http.StatusOK || strings.Contains(rec.Body.String(), "2001:db8:abcd::/64") {
		t.Fatalf("viewer GET ban by id leaked IP: %d %s", rec.Code, rec.Body.String())
	}
	if rec := doAuthedJSON(t, h, http.MethodPost, "/api/v1/admin/bans", cookies[adminauth.RoleViewer], csrfs[adminauth.RoleViewer], map[string]any{
		"identity": "spammer",
	}, nil); rec.Code != http.StatusForbidden {
		t.Fatalf("viewer POST ban: got %d, want 403", rec.Code)
	}

	// Moderator sees masked IP, cannot create/modify/delete IP bans, CAN manage identity bans.
	rec = doAuthedJSON(t, h, http.MethodGet, "/api/v1/admin/bans", cookies[adminauth.RoleModerator], "", nil, nil)
	if rec.Code != http.StatusOK || strings.Contains(rec.Body.String(), "2001:db8:abcd::/64") {
		t.Fatalf("moderator GET bans leaked unmasked IP: %d %s", rec.Code, rec.Body.String())
	}
	if rec := doAuthedJSON(t, h, http.MethodPost, "/api/v1/admin/bans", cookies[adminauth.RoleModerator], csrfs[adminauth.RoleModerator], map[string]any{
		"ip_cidr": "192.0.2.1/32",
	}, nil); rec.Code != http.StatusForbidden {
		t.Fatalf("moderator POST IP ban: got %d, want 403", rec.Code)
	}
	if rec := doAuthedJSON(t, h, http.MethodDelete, "/api/v1/admin/bans/"+ipBanResp.ID, cookies[adminauth.RoleModerator], csrfs[adminauth.RoleModerator], nil, nil); rec.Code != http.StatusForbidden {
		t.Fatalf("moderator DELETE IP ban: got %d, want 403", rec.Code)
	}
	if rec := doAuthedJSON(t, h, http.MethodPut, "/api/v1/admin/allowlist", cookies[adminauth.RoleModerator], csrfs[adminauth.RoleModerator], map[string]any{
		"mode": "enforce",
	}, nil); rec.Code != http.StatusForbidden {
		t.Fatalf("moderator PUT allowlist mode: got %d, want 403", rec.Code)
	}

	rec = doAuthedJSON(t, h, http.MethodPost, "/api/v1/admin/bans", cookies[adminauth.RoleModerator], csrfs[adminauth.RoleModerator], map[string]any{
		"identity": "troll",
		"reason":   "harassment",
	}, nil)
	if rec.Code != http.StatusCreated {
		t.Fatalf("moderator create identity ban: got %d (%s), want 201", rec.Code, rec.Body.String())
	}
	var idBan policy.Ban
	if err := json.Unmarshal(rec.Body.Bytes(), &idBan); err != nil {
		t.Fatalf("decode id ban: %v", err)
	}

	// PATCH with weak ETag returns 400 (strong ETags only per RFC 9110).
	rec = doAuthedJSON(t, h, http.MethodPatch, "/api/v1/admin/bans/"+ipBanResp.ID, cookies[adminauth.RoleAdmin], csrfs[adminauth.RoleAdmin], map[string]any{
		"reason": "weak etag test",
	}, map[string]string{"If-Match": `W/"1"`})
	if rec.Code != http.StatusBadRequest {
		t.Fatalf("weak If-Match PATCH: got %d (%s), want 400", rec.Code, rec.Body.String())
	}

	// PATCH with stale If-Match returns 409.
	rec = doAuthedJSON(t, h, http.MethodPatch, "/api/v1/admin/bans/"+ipBanResp.ID, cookies[adminauth.RoleAdmin], csrfs[adminauth.RoleAdmin], map[string]any{
		"reason": "updated",
	}, map[string]string{"If-Match": `"99"`})
	if rec.Code != http.StatusConflict {
		t.Fatalf("stale If-Match PATCH: got %d (%s), want 409", rec.Code, rec.Body.String())
	}

	// PATCH clears expires_at with explicit null and bumps version to 2.
	rec = doAuthedJSON(t, h, http.MethodPatch, "/api/v1/admin/bans/"+ipBanResp.ID, cookies[adminauth.RoleAdmin], csrfs[adminauth.RoleAdmin], map[string]any{
		"reason":     "permanent",
		"expires_at": nil,
		"version":    1,
	}, nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("valid PATCH: got %d (%s), want 200", rec.Code, rec.Body.String())
	}
	if rec.Header().Get("ETag") != `"2"` {
		t.Fatalf("expected updated ETag \"2\", got %q", rec.Header().Get("ETag"))
	}
	var patched policy.Ban
	if err := json.Unmarshal(rec.Body.Bytes(), &patched); err != nil {
		t.Fatalf("decode patched ban: %v", err)
	}
	if patched.ExpiresAt != nil || patched.Reason != "permanent" || patched.Version != 2 {
		t.Fatalf("unexpected patched ban: %+v", patched)
	}

	// DELETE with stale version returns 409; valid version returns 204.
	if rec := doAuthedJSON(t, h, http.MethodDelete, "/api/v1/admin/bans/"+idBan.ID+"?version=99", cookies[adminauth.RoleModerator], csrfs[adminauth.RoleModerator], nil, nil); rec.Code != http.StatusConflict {
		t.Fatalf("stale DELETE: got %d, want 409", rec.Code)
	}
	if rec := doAuthedJSON(t, h, http.MethodDelete, "/api/v1/admin/bans/"+idBan.ID, cookies[adminauth.RoleModerator], csrfs[adminauth.RoleModerator], nil, map[string]string{"If-Match": `"1"`}); rec.Code != http.StatusNoContent {
		t.Fatalf("valid DELETE: got %d (%s), want 204", rec.Code, rec.Body.String())
	}

	// Dedicated admin listener shares the same policy store.
	rec = doAuthedJSON(t, dedicated, http.MethodGet, "/api/v1/admin/bans", cookies[adminauth.RoleAdmin], "", nil, nil)
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), "2001:db8:abcd::/64") {
		t.Fatalf("dedicated admin GET bans missing shared ban: %d %s", rec.Code, rec.Body.String())
	}

	// Audit hook never received raw unmasked IPv6 CIDR.
	mu.Lock()
	auditJSON, _ := json.Marshal(recordedAudits)
	auditCount := len(recordedAudits)
	mu.Unlock()
	if auditCount == 0 {
		t.Fatal("expected policy audit events to be emitted")
	}
	if strings.Contains(string(auditJSON), "2001:db8:abcd::/64") {
		t.Fatalf("audit event leaked unmasked IPv6 CIDR: %s", string(auditJSON))
	}
}

func TestTokenMintEnforcementTrustedProxiesAndAllowlist(t *testing.T) {
	now := time.Date(2026, 12, 24, 12, 0, 0, 0, time.UTC)
	pStore := policy.NewMemoryStore(policy.WithClock(func() time.Time { return now }))
	h, _, cookies, csrfs := newPolicyTestEnv(t, pStore)

	// Admin creates an IPv4 CIDR ban for 203.0.113.0/24.
	if rec := doAuthedJSON(t, h, http.MethodPost, "/api/v1/admin/bans", cookies[adminauth.RoleAdmin], csrfs[adminauth.RoleAdmin], map[string]any{
		"ip_cidr": "203.0.113.0/24",
		"reason":  "subnet ban",
	}, nil); rec.Code != http.StatusCreated {
		t.Fatalf("create IPv4 ban: got %d (%s)", rec.Code, rec.Body.String())
	}

	mint := func(remoteAddr, xff, identity string) *httptest.ResponseRecorder {
		body, _ := json.Marshal(map[string]string{"identity": identity})
		req := httptest.NewRequest(http.MethodPost, "/api/v1/channels/root/token", bytes.NewReader(body))
		req.Header.Set("Content-Type", "application/json")
		req.RemoteAddr = remoteAddr
		if xff != "" {
			req.Header.Set("X-Forwarded-For", xff)
		}
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		return rec
	}

	// Untrusted proxy spoofing X-Forwarded-For cannot trigger/bypass IP checks.
	if rec := mint("198.51.100.5:4321", "203.0.113.9", "alice"); rec.Code != http.StatusOK {
		t.Fatalf("untrusted peer with spoofed banned XFF should be allowed: got %d (%s)", rec.Code, rec.Body.String())
	}

	// Trusted proxy (10.0.0.0/8) forwarding a banned IPv4 client is rejected with 403 banned.
	rec := mint("10.1.2.3:4321", "203.0.113.9", "alice")
	if rec.Code != http.StatusForbidden || !strings.Contains(rec.Body.String(), `"banned"`) {
		t.Fatalf("trusted proxy forwarding banned client: got %d (%s), want 403 banned", rec.Code, rec.Body.String())
	}
	if strings.Contains(rec.Body.String(), "203.0.113.0/24") {
		t.Fatalf("token denial leaked banned CIDR to client: %s", rec.Body.String())
	}

	// Enable allowlist enforcement.
	rec = doAuthedJSON(t, h, http.MethodPut, "/api/v1/admin/allowlist", cookies[adminauth.RoleAdmin], csrfs[adminauth.RoleAdmin], map[string]any{
		"mode": "enforce",
	}, nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("enable allowlist: got %d (%s)", rec.Code, rec.Body.String())
	}

	// Unlisted user gets 403 not_allowlisted.
	rec = mint("198.51.100.5:4321", "", "bob")
	if rec.Code != http.StatusForbidden || !strings.Contains(rec.Body.String(), `"not_allowlisted"`) {
		t.Fatalf("unlisted user with enforce mode: got %d (%s), want 403 not_allowlisted", rec.Code, rec.Body.String())
	}

	// Add alice to allowlist -> 201 created, update -> 200 ok.
	rec = doAuthedJSON(t, h, http.MethodPost, "/api/v1/admin/allowlist/alice", cookies[adminauth.RoleAdmin], csrfs[adminauth.RoleAdmin], map[string]any{
		"note": "trusted operator",
	}, nil)
	if rec.Code != http.StatusCreated {
		t.Fatalf("create allowlist entry: got %d (%s), want 201", rec.Code, rec.Body.String())
	}
	rec = doAuthedJSON(t, h, http.MethodPost, "/api/v1/admin/allowlist/alice", cookies[adminauth.RoleAdmin], csrfs[adminauth.RoleAdmin], map[string]any{
		"note":    "updated note",
		"version": 1,
	}, nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("update allowlist entry: got %d (%s), want 200", rec.Code, rec.Body.String())
	}

	// Allowlisted user succeeds from clean IP.
	if rec := mint("198.51.100.5:4321", "", "alice"); rec.Code != http.StatusOK {
		t.Fatalf("allowlisted alice: got %d (%s), want 200", rec.Code, rec.Body.String())
	}

	// Delete allowlist entry -> alice blocked again.
	if rec := doAuthedJSON(t, h, http.MethodDelete, "/api/v1/admin/allowlist/alice", cookies[adminauth.RoleAdmin], csrfs[adminauth.RoleAdmin], nil, map[string]string{"If-Match": `"2"`}); rec.Code != http.StatusNoContent {
		t.Fatalf("delete allowlist entry: got %d (%s), want 204", rec.Code, rec.Body.String())
	}
	if rec := mint("198.51.100.5:4321", "", "alice"); rec.Code != http.StatusForbidden {
		t.Fatalf("removed alice should be blocked: got %d", rec.Code)
	}

	// Toggle allowlist back off -> bob succeeds.
	if rec := doAuthedJSON(t, h, http.MethodPut, "/api/v1/admin/allowlist", cookies[adminauth.RoleAdmin], csrfs[adminauth.RoleAdmin], map[string]any{
		"mode": "off",
	}, nil); rec.Code != http.StatusOK {
		t.Fatalf("disable allowlist: got %d (%s)", rec.Code, rec.Body.String())
	}
	if rec := mint("198.51.100.5:4321", "", "bob"); rec.Code != http.StatusOK {
		t.Fatalf("bob with allowlist off: got %d (%s), want 200", rec.Code, rec.Body.String())
	}
}
