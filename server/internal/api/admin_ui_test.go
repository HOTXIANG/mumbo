package api

import (
	"bytes"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/HOTXIANG/mumbo/server/internal/adminui"
	"github.com/HOTXIANG/mumbo/server/internal/channel"
	"github.com/HOTXIANG/mumbo/server/internal/config"
	"github.com/HOTXIANG/mumbo/server/internal/livekit"
)

func TestAdminUIMountFailClosedAndNoShadowing(t *testing.T) {
	uiDir := t.TempDir()
	if err := os.MkdirAll(filepath.Join(uiDir, "assets"), 0o755); err != nil {
		t.Fatalf("mkdir assets: %v", err)
	}
	if err := os.WriteFile(filepath.Join(uiDir, "index.html"), []byte("<!doctype html><html><body>Admin UI</body></html>"), 0o644); err != nil {
		t.Fatalf("write index.html: %v", err)
	}
	if err := os.WriteFile(filepath.Join(uiDir, "assets", "index-12345678.js"), []byte("console.log('ok');"), 0o644); err != nil {
		t.Fatalf("write asset: %v", err)
	}

	baseCfg := config.Config{
		ListenAddr:          ":0",
		LiveKitURL:          "ws://localhost:7880",
		LiveKitAPIKey:       testAPIKey,
		LiveKitAPISecret:    testAPISecret,
		ServerName:          "Mumbo Test",
		ServerVersion:       "0.1.0",
		ProtocolVersion:     "1",
		TokenTTL:            time.Hour,
		ShutdownTimeout:     5 * time.Second,
		MCPEnabled:          true,
		MCPPath:             "/mcp",
		AdminEnabled:        false,
		AdminListenAddr:     config.DefaultAdminListenAddr,
		AdminMountPath:      "/admin",
		AdminUIDir:          uiDir,
		AdminBootstrapToken: "bootstrap-secret",
	}

	store := channel.NewStore()
	minter, err := livekit.NewMinter(baseCfg.LiveKitAPIKey, baseCfg.LiveKitAPISecret, baseCfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}

	// Fail-closed when MUMBO_ADMIN_ENABLED=false even if mount path & UI dir are configured.
	disabledHandler := NewHandler(baseCfg, store, minter, minter, nil)
	for _, path := range []string{"/admin", "/admin/", "/admin/assets/index-12345678.js"} {
		rec := doJSON(t, disabledHandler, http.MethodGet, path, nil)
		if rec.Code != http.StatusNotFound {
			t.Fatalf("disabled %s: got %d, want 404", path, rec.Code)
		}
	}

	// Enabled opt-in mount at /admin serves UI with hardening headers and never shadows /api/v1/* or /mcp.
	enabledCfg := baseCfg
	enabledCfg.AdminEnabled = true
	h := NewHandler(enabledCfg, store, minter, minter, nil)

	// /admin redirects to /admin/ so relative ./assets/ URLs resolve cleanly.
	rec := doJSON(t, h, http.MethodGet, "/admin", nil)
	if rec.Code != http.StatusTemporaryRedirect || rec.Header().Get("Location") != "/admin/" {
		t.Fatalf("GET /admin: code=%d location=%q", rec.Code, rec.Header().Get("Location"))
	}
	if rec.Header().Get("Content-Security-Policy") != adminui.ContentSecurityPolicy {
		t.Fatalf("missing CSP on /admin redirect")
	}

	// /admin/ serves index.html with no-store and strict headers.
	rec = doJSON(t, h, http.MethodGet, "/admin/", nil)
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), "Admin UI") {
		t.Fatalf("GET /admin/: code=%d body=%q", rec.Code, rec.Body.String())
	}
	if rec.Header().Get("Cache-Control") != adminui.CacheControlNoStore {
		t.Fatalf("GET /admin/ Cache-Control: got %q, want %q", rec.Header().Get("Cache-Control"), adminui.CacheControlNoStore)
	}
	if rec.Header().Get("X-Frame-Options") != "DENY" || rec.Header().Get("X-Content-Type-Options") != "nosniff" {
		t.Fatalf("missing hardening headers on /admin/")
	}
	if rec.Header().Get("Referrer-Policy") != "no-referrer" || rec.Header().Get("Permissions-Policy") != adminui.PermissionsPolicy {
		t.Fatalf("missing referrer/permissions headers on /admin/")
	}
	if rec.Header().Get("Access-Control-Allow-Origin") == "*" {
		t.Fatalf("unexpected wildcard CORS header")
	}

	// Hashed asset under /admin/assets/ gets immutable caching.
	rec = doJSON(t, h, http.MethodGet, "/admin/assets/index-12345678.js", nil)
	if rec.Code != http.StatusOK || rec.Header().Get("Cache-Control") != adminui.CacheControlImmutable {
		t.Fatalf("GET /admin/assets: code=%d cache=%q", rec.Code, rec.Header().Get("Cache-Control"))
	}

	// Main API and MCP endpoints remain unshadowed.
	if rec := doJSON(t, h, http.MethodGet, "/api/v1/server", nil); rec.Code != http.StatusOK {
		t.Fatalf("GET /api/v1/server: got %d, want 200", rec.Code)
	}
	if rec := doJSON(t, h, http.MethodGet, "/api/v1/does-not-exist", nil); rec.Code != http.StatusNotFound || strings.Contains(rec.Body.String(), "Admin UI") {
		t.Fatalf("GET /api/v1/does-not-exist: got %d (%q), want 404", rec.Code, rec.Body.String())
	}
	initBody := []byte(`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"test","version":"1.0"}}}`)
	req := httptest.NewRequest(http.MethodPost, "/mcp", bytes.NewReader(initBody))
	req.Header.Set("Content-Type", "application/json")
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || rec.Header().Get("Mcp-Session-Id") == "" {
		t.Fatalf("POST /mcp: got %d (%s)", rec.Code, rec.Body.String())
	}

	// /api/v1/admin/* endpoints carry strict security headers and no-store without wildcard CORS.
	req = httptest.NewRequest(http.MethodGet, "/api/v1/admin/config", nil)
	req.Header.Set("Authorization", "Bearer "+enabledCfg.AdminBootstrapToken)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("GET /api/v1/admin/config: got %d (%s)", rec.Code, rec.Body.String())
	}
	if rec.Header().Get("Cache-Control") != adminui.CacheControlNoStore {
		t.Fatalf("admin config Cache-Control: got %q, want no-store", rec.Header().Get("Cache-Control"))
	}
	if rec.Header().Get("Content-Security-Policy") != adminui.ContentSecurityPolicy {
		t.Fatalf("admin config CSP mismatch: got %q", rec.Header().Get("Content-Security-Policy"))
	}
	if rec.Header().Get("Access-Control-Allow-Origin") == "*" {
		t.Fatalf("admin config must not emit wildcard CORS")
	}

	// Dedicated admin listener also serves admin UI at / and does not shadow /api/v1/* or /mcp.
	dedicated := NewAdminHandlerWithOptions(enabledCfg, nil, nil)
	if dedicated == nil {
		t.Fatal("expected non-nil dedicated admin handler")
	}
	rec = doJSON(t, dedicated, http.MethodGet, "/", nil)
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), "Admin UI") {
		t.Fatalf("dedicated GET /: code=%d body=%q", rec.Code, rec.Body.String())
	}
	if rec.Header().Get("Content-Security-Policy") != adminui.ContentSecurityPolicy {
		t.Fatalf("dedicated GET / missing CSP")
	}
	for _, reserved := range []string{"/api/v1/missing", "/mcp"} {
		rec = doJSON(t, dedicated, http.MethodGet, reserved, nil)
		if rec.Code != http.StatusNotFound || strings.Contains(rec.Body.String(), "Admin UI") {
			t.Fatalf("dedicated GET %s: code=%d body=%q, want 404", reserved, rec.Code, rec.Body.String())
		}
	}
}
