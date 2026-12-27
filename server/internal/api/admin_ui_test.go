package api

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"testing/fstest"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	"github.com/mumbo-org/mumbo/server/internal/adminui"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
)

func testAdminUIHandler(t *testing.T) http.Handler {
	t.Helper()
	fsys := fstest.MapFS{
		"index.html":               {Data: []byte(`<!doctype html><html><body>Mumbo Ops</body></html>`)},
		"assets/index-1234abcd.js": {Data: []byte(`console.log("ok");`)},
	}
	h, err := adminui.NewHandler(adminui.Options{FS: fsys})
	if err != nil {
		t.Fatalf("adminui.NewHandler: %v", err)
	}
	return h
}

func assertAdminHardeningHeaders(t *testing.T, rec *httptest.ResponseRecorder) {
	t.Helper()
	want := map[string]string{
		"Content-Security-Policy": adminui.ContentSecurityPolicy,
		"X-Content-Type-Options":  "nosniff",
		"X-Frame-Options":         "DENY",
		"Referrer-Policy":         "no-referrer",
		"Permissions-Policy":      "camera=(), microphone=(), geolocation=()",
	}
	for k, v := range want {
		if got := rec.Header().Get(k); got != v {
			t.Errorf("header %s = %q, want %q", k, got, v)
		}
	}
	if cors := rec.Header().Get("Access-Control-Allow-Origin"); cors != "" {
		t.Errorf("expected empty Access-Control-Allow-Origin, got %q", cors)
	}
}

func TestAdminUIMountPathDoesNotShadowAPIOrMCP(t *testing.T) {
	const bootstrap = "admin-ui-mount-test-secret"
	cfg := config.Config{
		ListenAddr:          ":0",
		LiveKitURL:          "ws://localhost:7880",
		LiveKitAPIKey:       testAPIKey,
		LiveKitAPISecret:    testAPISecret,
		ServerName:          "Mumbo Mount Test",
		ServerVersion:       "0.1.0",
		ProtocolVersion:     "1",
		TokenTTL:            time.Hour,
		ShutdownTimeout:     5 * time.Second,
		MCPEnabled:          true,
		MCPPath:             "/mcp",
		AdminEnabled:        true,
		AdminListenAddr:     "",
		AdminMountPath:      "/admin",
		AdminBootstrapToken: bootstrap,
	}
	store := channel.NewStore()
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	h := NewHandlerWithOptions(cfg, store, minter, minter, nil,
		WithAdminUIHandler(testAdminUIHandler(t)),
	)

	// /admin redirects to /admin/ so relative ./assets/* resolves correctly.
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/admin", nil))
	if rec.Code != http.StatusTemporaryRedirect || rec.Header().Get("Location") != "/admin/" {
		t.Fatalf("GET /admin: code=%d location=%q", rec.Code, rec.Header().Get("Location"))
	}
	assertAdminHardeningHeaders(t, rec)

	// /admin/ and SPA subpath serve index.html with no-store.
	for _, p := range []string{"/admin/", "/admin/channels"} {
		rec = httptest.NewRecorder()
		h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, p, nil))
		if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), "Mumbo Ops") {
			t.Fatalf("GET %s: code=%d body=%q", p, rec.Code, rec.Body.String())
		}
		if rec.Header().Get("Cache-Control") != adminui.CacheControlNoStore {
			t.Fatalf("GET %s Cache-Control = %q, want no-store", p, rec.Header().Get("Cache-Control"))
		}
		assertAdminHardeningHeaders(t, rec)
	}

	// Hashed asset under /admin/assets/* gets immutable cache header.
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/admin/assets/index-1234abcd.js", nil))
	if rec.Code != http.StatusOK || rec.Header().Get("Cache-Control") != adminui.CacheControlImmutable {
		t.Fatalf("GET hashed asset: code=%d cache=%q", rec.Code, rec.Header().Get("Cache-Control"))
	}
	assertAdminHardeningHeaders(t, rec)

	// Public API, MCP, and health endpoints remain unshadowed.
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/api/v1/server", nil))
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), "Mumbo Mount Test") {
		t.Fatalf("GET /api/v1/server shadowed: code=%d body=%q", rec.Code, rec.Body.String())
	}

	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/healthz", nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("GET /healthz shadowed: code=%d", rec.Code)
	}

	mcpReq := httptest.NewRequest(http.MethodPost, "/mcp", strings.NewReader(`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}`))
	asDirectLocalRequest(mcpReq)
	mcpReq.Header.Set("Content-Type", "application/json")
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, mcpReq)
	if rec.Code != http.StatusOK {
		t.Fatalf("POST /mcp shadowed: code=%d body=%q", rec.Code, rec.Body.String())
	}

	// Admin API returns strict hardening headers + no-store + no wildcard CORS.
	apiReq := httptest.NewRequest(http.MethodGet, "/api/v1/admin/auth/me", nil)
	apiReq.Header.Set("Authorization", "Bearer "+bootstrap)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, apiReq)
	if rec.Code != http.StatusOK {
		t.Fatalf("GET /api/v1/admin/auth/me: code=%d body=%q", rec.Code, rec.Body.String())
	}
	if rec.Header().Get("Cache-Control") != adminui.CacheControlNoStore {
		t.Fatalf("admin API Cache-Control = %q, want no-store", rec.Header().Get("Cache-Control"))
	}
	assertAdminHardeningHeaders(t, rec)

	// Non-GET on SPA subpath does not fall back to index.html.
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/admin/channels", nil))
	if rec.Code != http.StatusMethodNotAllowed {
		t.Fatalf("POST /admin/channels: want 405, got %d", rec.Code)
	}
}

func TestDedicatedAdminListenerServesUIAndAPI(t *testing.T) {
	const bootstrap = "dedicated-admin-ui-secret"
	cfg := config.Config{
		ListenAddr:          ":8080",
		LiveKitURL:          "ws://localhost:7880",
		LiveKitAPIKey:       testAPIKey,
		LiveKitAPISecret:    testAPISecret,
		ServerName:          "Mumbo Dedicated",
		ServerVersion:       "0.1.0",
		ProtocolVersion:     "1",
		TokenTTL:            time.Hour,
		ShutdownTimeout:     5 * time.Second,
		AdminEnabled:        true,
		AdminListenAddr:     config.DefaultAdminListenAddr,
		AdminBootstrapToken: bootstrap,
	}
	svc, err := adminauth.NewService(adminauth.Options{
		BootstrapToken: bootstrap,
		CookiePath:     adminauth.DefaultCookiePath,
	})
	if err != nil {
		t.Fatalf("adminauth.NewService: %v", err)
	}
	h := NewAdminHandlerWithOptions(cfg, svc, nil, WithAdminUIHandler(testAdminUIHandler(t)))

	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/", nil))
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), "Mumbo Ops") {
		t.Fatalf("GET /: code=%d body=%q", rec.Code, rec.Body.String())
	}
	assertAdminHardeningHeaders(t, rec)

	req := httptest.NewRequest(http.MethodGet, "/api/v1/admin/auth/me", nil)
	req.Header.Set("Authorization", "Bearer "+bootstrap)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("GET /api/v1/admin/auth/me: code=%d body=%q", rec.Code, rec.Body.String())
	}
	assertAdminHardeningHeaders(t, rec)
}
