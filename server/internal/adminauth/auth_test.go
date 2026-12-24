package adminauth

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strings"
	"testing"
	"time"
)

const testBootstrapToken = "bootstrap-secret-token-for-unit-tests-only"

func TestRoleAllowsMatrix(t *testing.T) {
	cases := []struct {
		role     Role
		required Role
		want     bool
	}{
		{RoleViewer, RoleViewer, true},
		{RoleViewer, RoleModerator, false},
		{RoleViewer, RoleAdmin, false},
		{RoleModerator, RoleViewer, true},
		{RoleModerator, RoleModerator, true},
		{RoleModerator, RoleAdmin, false},
		{RoleAdmin, RoleViewer, true},
		{RoleAdmin, RoleModerator, true},
		{RoleAdmin, RoleAdmin, true},
		{Role("unknown"), RoleViewer, false},
		{RoleAdmin, Role("unknown"), false},
	}

	for _, tc := range cases {
		if got := tc.role.Allows(tc.required); got != tc.want {
			t.Errorf("Role(%q).Allows(%q) = %v, want %v", tc.role, tc.required, got, tc.want)
		}
	}
}

func TestNewServiceRejectsEmptyToken(t *testing.T) {
	if _, err := NewService(Options{BootstrapToken: "   "}); err == nil {
		t.Fatal("expected error for empty bootstrap token")
	}
}

func TestConstantTimeTokenAndBearerChecks(t *testing.T) {
	if !ConstantTimeTokenEqual("abc123", "abc123") {
		t.Fatal("expected equal tokens to match")
	}
	if ConstantTimeTokenEqual("abc123", "abc124") {
		t.Fatal("expected different tokens not to match")
	}
	if ConstantTimeTokenEqual("abc", "abcdef") {
		t.Fatal("expected different-length tokens not to match")
	}
	if ConstantTimeTokenEqual("", "") {
		t.Fatal("expected empty tokens not to match")
	}
	if !CheckBearerToken("Bearer "+testBootstrapToken, testBootstrapToken) {
		t.Fatal("expected valid bearer token to match")
	}
	if !CheckBearerToken("bearer   "+testBootstrapToken, testBootstrapToken) {
		t.Fatal("expected case-insensitive bearer scheme to match")
	}
	if CheckBearerToken("Basic "+testBootstrapToken, testBootstrapToken) {
		t.Fatal("expected non-bearer scheme to fail")
	}
	if CheckBearerToken("Bearer wrong", testBootstrapToken) {
		t.Fatal("expected wrong bearer token to fail")
	}
}

func TestMemorySessionStoreLifecycleAndExpiry(t *testing.T) {
	now := time.Date(2026, 12, 24, 12, 0, 0, 0, time.UTC)
	store := NewMemorySessionStoreWithClock(func() time.Time { return now })
	ctx := context.Background()

	sess := Session{
		ID:         "opaque-session-id-123",
		Subject:    DefaultSubject,
		Role:       RoleModerator,
		CSRFToken:  "csrf-token-456",
		AuthMethod: AuthMethodSession,
		CreatedAt:  now,
		ExpiresAt:  now.Add(10 * time.Minute),
	}
	if err := store.Create(ctx, sess); err != nil {
		t.Fatalf("Create: %v", err)
	}

	got, ok, err := store.Get(ctx, sess.ID)
	if err != nil || !ok {
		t.Fatalf("Get: ok=%v err=%v", ok, err)
	}
	if got.ID != "" {
		t.Fatal("expected stored session copy not to retain raw session ID")
	}
	if got.Role != RoleModerator || got.CSRFToken != sess.CSRFToken {
		t.Fatalf("unexpected session: %+v", got)
	}

	// Advance clock past expiry.
	now = now.Add(11 * time.Minute)
	if _, ok, err := store.Get(ctx, sess.ID); err != nil || ok {
		t.Fatalf("expected expired session not to be returned: ok=%v err=%v", ok, err)
	}

	// Re-create and delete.
	sess.ExpiresAt = now.Add(time.Hour)
	if err := store.Create(ctx, sess); err != nil {
		t.Fatalf("Create again: %v", err)
	}
	if err := store.Delete(ctx, sess.ID); err != nil {
		t.Fatalf("Delete: %v", err)
	}
	if _, ok, err := store.Get(ctx, sess.ID); err != nil || ok {
		t.Fatalf("expected deleted session not to be returned: ok=%v err=%v", ok, err)
	}
}

func TestIsAllowedOrigin(t *testing.T) {
	cases := []struct {
		origin string
		host   string
		want   bool
	}{
		{"", "example.com", true},
		{"http://localhost:8090", "127.0.0.1:8090", true},
		{"http://127.0.0.1:5173", "127.0.0.1:8090", true},
		{"http://[::1]:8090", "127.0.0.1:8090", true},
		{"https://admin.example.com", "admin.example.com", true},
		{"https://evil.example.com", "admin.example.com", false},
		{"javascript://localhost", "localhost", false},
		{"null", "127.0.0.1:8090", false},
	}
	for _, tc := range cases {
		if got := IsAllowedOrigin(tc.origin, tc.host); got != tc.want {
			t.Errorf("IsAllowedOrigin(%q, %q) = %v, want %v", tc.origin, tc.host, got, tc.want)
		}
	}
}

func TestClientIPTrustedProxies(t *testing.T) {
	trusted := []netip.Prefix{
		netip.MustParsePrefix("10.0.0.0/8"),
		netip.MustParsePrefix("2001:db8::/32"),
	}

	// Untrusted peer: ignore X-Forwarded-For and X-Real-IP.
	req := httptest.NewRequest(http.MethodPost, "/api/v1/admin/auth/login", nil)
	req.RemoteAddr = "198.51.100.10:54321"
	req.Header.Set("X-Forwarded-For", "203.0.113.9")
	req.Header.Set("X-Real-IP", "203.0.113.8")
	if got := ClientIP(req, trusted); got != "198.51.100.10" {
		t.Fatalf("untrusted peer: got %q, want 198.51.100.10", got)
	}

	// Trusted peer with spoofed left XFF entry: right-to-left stops at first untrusted hop.
	req = httptest.NewRequest(http.MethodPost, "/api/v1/admin/auth/login", nil)
	req.RemoteAddr = "10.0.0.5:443"
	req.Header.Set("X-Forwarded-For", "203.0.113.1, 198.51.100.42, 10.0.1.9")
	if got := ClientIP(req, trusted); got != "198.51.100.42" {
		t.Fatalf("trusted peer XFF: got %q, want 198.51.100.42", got)
	}

	// Trusted IPv6 peer falling back to X-Real-IP.
	req = httptest.NewRequest(http.MethodPost, "/api/v1/admin/auth/login", nil)
	req.RemoteAddr = "[2001:db8::1]:1234"
	req.Header.Set("X-Real-IP", "203.0.113.77")
	if got := ClientIP(req, trusted); got != "203.0.113.77" {
		t.Fatalf("trusted IPv6 peer X-Real-IP: got %q, want 203.0.113.77", got)
	}

	// IPv4-mapped IPv6 remote peer matching IPv4 CIDR.
	req = httptest.NewRequest(http.MethodPost, "/api/v1/admin/auth/login", nil)
	req.RemoteAddr = "[::ffff:10.1.2.3]:8080"
	req.Header.Set("X-Real-IP", "203.0.113.55")
	if got := ClientIP(req, trusted); got != "203.0.113.55" {
		t.Fatalf("IPv4-mapped trusted peer: got %q, want 203.0.113.55", got)
	}
}

func TestLoginRateLimiter(t *testing.T) {
	now := time.Date(2026, 12, 24, 12, 0, 0, 0, time.UTC)
	limiter := NewLoginRateLimiter(2, time.Minute, func() time.Time { return now })

	if ok, _ := limiter.Allow("192.0.2.1"); !ok {
		t.Fatal("attempt 1 should succeed")
	}
	if ok, _ := limiter.Allow("192.0.2.1"); !ok {
		t.Fatal("attempt 2 should succeed")
	}
	ok, retryAfter := limiter.Allow("192.0.2.1")
	if ok || retryAfter <= 0 {
		t.Fatalf("attempt 3 should be limited: ok=%v retryAfter=%v", ok, retryAfter)
	}
	// Separate IP is unaffected.
	if ok, _ := limiter.Allow("192.0.2.2"); !ok {
		t.Fatal("other IP should succeed")
	}
	// Window rolls over.
	now = now.Add(61 * time.Second)
	if ok, _ := limiter.Allow("192.0.2.1"); !ok {
		t.Fatal("attempt after window expiry should succeed")
	}
}

func TestRequireRoleRBACAndCSRFMatrix(t *testing.T) {
	now := time.Date(2026, 12, 24, 12, 0, 0, 0, time.UTC)
	store := NewMemorySessionStoreWithClock(func() time.Time { return now })
	svc, err := NewService(Options{
		BootstrapToken: testBootstrapToken,
		Store:          store,
		CookiePath:     SharedCookiePath,
		Clock:          func() time.Time { return now },
	})
	if err != nil {
		t.Fatalf("NewService: %v", err)
	}

	ctx := context.Background()
	sessions := map[Role]Session{
		RoleViewer: {
			ID: "sess-viewer", Subject: "v1", Role: RoleViewer, CSRFToken: "csrf-viewer",
			AuthMethod: AuthMethodSession, CreatedAt: now, ExpiresAt: now.Add(time.Hour),
		},
		RoleModerator: {
			ID: "sess-mod", Subject: "m1", Role: RoleModerator, CSRFToken: "csrf-mod",
			AuthMethod: AuthMethodSession, CreatedAt: now, ExpiresAt: now.Add(time.Hour),
		},
		RoleAdmin: {
			ID: "sess-admin", Subject: "a1", Role: RoleAdmin, CSRFToken: "csrf-admin",
			AuthMethod: AuthMethodSession, CreatedAt: now, ExpiresAt: now.Add(time.Hour),
		},
	}
	for _, sess := range sessions {
		if err := store.Create(ctx, sess); err != nil {
			t.Fatalf("store.Create(%s): %v", sess.Role, err)
		}
	}

	okHandler := http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
	})

	// Unauthenticated -> 401.
	req := httptest.NewRequest(http.MethodGet, "/test", nil)
	rec := httptest.NewRecorder()
	svc.RequireRole(RoleViewer, okHandler).ServeHTTP(rec, req)
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("unauthenticated: got %d, want 401", rec.Code)
	}

	// Bad Authorization header must not fall through to valid cookie.
	req = httptest.NewRequest(http.MethodGet, "/test", nil)
	req.Header.Set("Authorization", "Bearer wrong")
	req.AddCookie(&http.Cookie{Name: SessionCookieName, Value: "sess-admin"})
	rec = httptest.NewRecorder()
	svc.RequireRole(RoleViewer, okHandler).ServeHTTP(rec, req)
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("invalid bearer with valid cookie: got %d, want 401", rec.Code)
	}

	// RBAC matrix across GET requests.
	matrix := []struct {
		role     Role
		required Role
		wantCode int
	}{
		{RoleViewer, RoleViewer, http.StatusOK},
		{RoleViewer, RoleModerator, http.StatusForbidden},
		{RoleViewer, RoleAdmin, http.StatusForbidden},
		{RoleModerator, RoleViewer, http.StatusOK},
		{RoleModerator, RoleModerator, http.StatusOK},
		{RoleModerator, RoleAdmin, http.StatusForbidden},
		{RoleAdmin, RoleViewer, http.StatusOK},
		{RoleAdmin, RoleModerator, http.StatusOK},
		{RoleAdmin, RoleAdmin, http.StatusOK},
	}
	for _, tc := range matrix {
		req := httptest.NewRequest(http.MethodGet, "/test", nil)
		req.AddCookie(&http.Cookie{Name: SessionCookieName, Value: sessions[tc.role].ID})
		rec := httptest.NewRecorder()
		svc.RequireRole(tc.required, okHandler).ServeHTTP(rec, req)
		if rec.Code != tc.wantCode {
			t.Errorf("role=%s required=%s: got %d, want %d", tc.role, tc.required, rec.Code, tc.wantCode)
		}
	}

	// Mutating cookie request without CSRF -> 403 invalid_csrf_token.
	req = httptest.NewRequest(http.MethodPost, "/test", nil)
	req.AddCookie(&http.Cookie{Name: SessionCookieName, Value: "sess-admin"})
	rec = httptest.NewRecorder()
	svc.RequireRole(RoleAdmin, okHandler).ServeHTTP(rec, req)
	if rec.Code != http.StatusForbidden || !strings.Contains(rec.Body.String(), "invalid_csrf_token") {
		t.Fatalf("missing CSRF: got %d (%s)", rec.Code, rec.Body.String())
	}

	// Mutating cookie request with disallowed Origin -> 403 forbidden_origin.
	req = httptest.NewRequest(http.MethodPost, "/test", nil)
	req.AddCookie(&http.Cookie{Name: SessionCookieName, Value: "sess-admin"})
	req.Header.Set("Origin", "https://evil.example.com")
	req.Header.Set(CSRFHeaderName, "csrf-admin")
	rec = httptest.NewRecorder()
	svc.RequireRole(RoleAdmin, okHandler).ServeHTTP(rec, req)
	if rec.Code != http.StatusForbidden || !strings.Contains(rec.Body.String(), "forbidden_origin") {
		t.Fatalf("disallowed Origin: got %d (%s)", rec.Code, rec.Body.String())
	}

	// Mutating cookie request with valid CSRF and Origin -> 200.
	req = httptest.NewRequest(http.MethodPost, "/test", nil)
	req.AddCookie(&http.Cookie{Name: SessionCookieName, Value: "sess-admin"})
	req.Header.Set("Origin", "http://127.0.0.1:8090")
	req.Header.Set(CSRFHeaderName, "csrf-admin")
	rec = httptest.NewRecorder()
	svc.RequireRole(RoleAdmin, okHandler).ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("valid cookie+CSRF+Origin: got %d (%s)", rec.Code, rec.Body.String())
	}

	// Bearer mutating request bypasses CSRF check -> 200.
	req = httptest.NewRequest(http.MethodPost, "/test", nil)
	req.Header.Set("Authorization", "Bearer "+testBootstrapToken)
	rec = httptest.NewRecorder()
	svc.RequireRole(RoleAdmin, okHandler).ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("bearer POST: got %d (%s)", rec.Code, rec.Body.String())
	}

	// Login rate limiting returns RateLimitError.
	limitedSvc, _ := NewService(Options{
		BootstrapToken: testBootstrapToken,
		Limiter:        NewLoginRateLimiter(1, time.Minute, func() time.Time { return now }),
		Clock:          func() time.Time { return now },
	})
	loginReq := httptest.NewRequest(http.MethodPost, "/api/v1/admin/auth/login", nil)
	loginReq.RemoteAddr = "198.51.100.5:1234"
	if _, err := limitedSvc.Login(ctx, loginReq, "wrong"); !errors.Is(err, ErrInvalidCredentials) {
		t.Fatalf("first bad login: got %v, want ErrInvalidCredentials", err)
	}
	if _, err := limitedSvc.Login(ctx, loginReq, testBootstrapToken); !errors.Is(err, ErrRateLimited) {
		t.Fatalf("second login should be rate limited: got %v", err)
	}
}
