package adminui

import (
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"testing/fstest"
)

func newTestFS() fstest.MapFS {
	return fstest.MapFS{
		"index.html": {
			Data: []byte(`<!doctype html><html><head><title>Mumbo Admin</title></head><body><div id="app"></div></body></html>`),
		},
		"assets/index-AbCd1234.js": {
			Data: []byte(`console.log("admin");`),
		},
		"assets/theme-9f0a1b2c.css": {
			Data: []byte(`body { color: inherit; }`),
		},
		"favicon.ico": {
			Data: []byte{0, 0, 1, 0},
		},
	}
}

func assertSecurityHeaders(t *testing.T, rec *httptest.ResponseRecorder) {
	t.Helper()
	want := map[string]string{
		"Content-Security-Policy": ContentSecurityPolicy,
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
		t.Errorf("expected no Access-Control-Allow-Origin header, got %q", cors)
	}
}

func TestHandlerSecurityHeadersAndCaching(t *testing.T) {
	h, err := NewHandler(Options{FS: newTestFS()})
	if err != nil {
		t.Fatalf("NewHandler: %v", err)
	}

	// Root index.html gets no-store + security headers.
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/", nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("GET /: want 200, got %d", rec.Code)
	}
	assertSecurityHeaders(t, rec)
	if got := rec.Header().Get("Cache-Control"); got != "no-store" {
		t.Fatalf("GET / Cache-Control = %q, want no-store", got)
	}
	if !strings.Contains(rec.Body.String(), "Mumbo Admin") {
		t.Fatalf("GET / body missing index.html content: %s", rec.Body.String())
	}

	// Direct /index.html also gets no-store.
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/index.html", nil))
	if rec.Code != http.StatusOK || rec.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("GET /index.html: code=%d cache=%q", rec.Code, rec.Header().Get("Cache-Control"))
	}
	assertSecurityHeaders(t, rec)

	// Hashed JS asset gets immutable cache header and JS content type.
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/assets/index-AbCd1234.js", nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("GET hashed JS: want 200, got %d", rec.Code)
	}
	assertSecurityHeaders(t, rec)
	if got := rec.Header().Get("Cache-Control"); got != "public, max-age=31536000, immutable" {
		t.Fatalf("hashed JS Cache-Control = %q, want immutable", got)
	}
	if ct := rec.Header().Get("Content-Type"); !strings.Contains(ct, "javascript") {
		t.Fatalf("hashed JS Content-Type = %q", ct)
	}

	// Hashed CSS asset gets immutable cache header.
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/assets/theme-9f0a1b2c.css", nil))
	if rec.Code != http.StatusOK || rec.Header().Get("Cache-Control") != "public, max-age=31536000, immutable" {
		t.Fatalf("hashed CSS: code=%d cache=%q", rec.Code, rec.Header().Get("Cache-Control"))
	}
	assertSecurityHeaders(t, rec)

	// Unhashed static asset does not get immutable.
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/favicon.ico", nil))
	if rec.Code != http.StatusOK || rec.Header().Get("Cache-Control") != "no-cache" {
		t.Fatalf("favicon: code=%d cache=%q", rec.Code, rec.Header().Get("Cache-Control"))
	}
}

func TestHandlerSPAFallbackAndNonShadowing(t *testing.T) {
	h, err := NewHandler(Options{FS: newTestFS()})
	if err != nil {
		t.Fatalf("NewHandler: %v", err)
	}

	// SPA route GET falls back to index.html with no-store.
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/channels/settings", nil))
	if rec.Code != http.StatusOK || rec.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("SPA fallback GET: code=%d cache=%q", rec.Code, rec.Header().Get("Cache-Control"))
	}
	if !strings.Contains(rec.Body.String(), "Mumbo Admin") {
		t.Fatalf("expected index.html body on SPA route")
	}

	// Reserved API, MCP, and probe routes are never shadowed by SPA fallback.
	for _, reserved := range []string{
		"/api",
		"/api/v1/server",
		"/api/v1/admin/config",
		"/mcp",
		"/mcp/sub",
		"/healthz",
		"/readyz",
		"/metrics",
	} {
		rec = httptest.NewRecorder()
		h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, reserved, nil))
		if rec.Code != http.StatusNotFound {
			t.Errorf("reserved path %s: want 404, got %d", reserved, rec.Code)
		}
		assertSecurityHeaders(t, rec)
	}

	// Missing asset or file-like path returns 404 instead of index.html.
	for _, missing := range []string{"/assets/missing-123456.js", "/missing.png"} {
		rec = httptest.NewRecorder()
		h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, missing, nil))
		if rec.Code != http.StatusNotFound {
			t.Errorf("missing asset %s: want 404, got %d", missing, rec.Code)
		}
	}

	// Non-GET requests never receive SPA fallback.
	for _, method := range []string{http.MethodPost, http.MethodPut, http.MethodDelete, http.MethodPatch} {
		rec = httptest.NewRecorder()
		h.ServeHTTP(rec, httptest.NewRequest(method, "/channels", nil))
		if rec.Code != http.StatusMethodNotAllowed {
			t.Errorf("%s /channels: want 405, got %d", method, rec.Code)
		}
	}

	// HEAD on unknown SPA route does not return SPA fallback.
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodHead, "/channels", nil))
	if rec.Code != http.StatusNotFound {
		t.Errorf("HEAD /channels: want 404, got %d", rec.Code)
	}
}

func TestHandlerPathTraversalAndDiskOverride(t *testing.T) {
	parent := t.TempDir()
	uiDir := filepath.Join(parent, "ui")
	if err := os.MkdirAll(filepath.Join(uiDir, "assets"), 0o755); err != nil {
		t.Fatalf("mkdir uiDir: %v", err)
	}
	if err := os.WriteFile(filepath.Join(uiDir, "index.html"), []byte(`<html>disk-override</html>`), 0o600); err != nil {
		t.Fatalf("write index.html: %v", err)
	}
	if err := os.WriteFile(filepath.Join(uiDir, "assets", "app-1234abcd.js"), []byte(`export const ok = true;`), 0o600); err != nil {
		t.Fatalf("write asset: %v", err)
	}
	secretFile := filepath.Join(parent, "secret.txt")
	if err := os.WriteFile(secretFile, []byte("TOP-SECRET"), 0o600); err != nil {
		t.Fatalf("write secret.txt: %v", err)
	}
	// Symlink inside uiDir pointing outside uiDir must be rejected.
	if err := os.Symlink(secretFile, filepath.Join(uiDir, "escape.txt")); err != nil {
		t.Fatalf("symlink escape.txt: %v", err)
	}

	h, err := NewHandler(Options{UIDir: uiDir})
	if err != nil {
		t.Fatalf("NewHandler UIDir: %v", err)
	}

	// Valid disk override files serve properly.
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/", nil))
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), "disk-override") {
		t.Fatalf("disk override /: code=%d body=%q", rec.Code, rec.Body.String())
	}
	assertSecurityHeaders(t, rec)

	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/assets/app-1234abcd.js", nil))
	if rec.Code != http.StatusOK || rec.Header().Get("Cache-Control") != CacheControlImmutable {
		t.Fatalf("disk override asset: code=%d cache=%q", rec.Code, rec.Header().Get("Cache-Control"))
	}

	// Traversal attempts are rejected with 400 and never leak secret content.
	traversalPaths := []string{
		"/../secret.txt",
		"/assets/../../secret.txt",
		"/%2e%2e/secret.txt",
		"/assets/%2e%2e/%2e%2e/secret.txt",
		"/..%2fsecret.txt",
		"/..%5csecret.txt",
		"/%2e./secret.txt",
	}
	for _, tp := range traversalPaths {
		req := httptest.NewRequest(http.MethodGet, "http://127.0.0.1:8090"+tp, nil)
		rec = httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		if rec.Code != http.StatusBadRequest {
			t.Errorf("traversal %s: want 400, got %d (body=%q)", tp, rec.Code, rec.Body.String())
		}
		if strings.Contains(rec.Body.String(), "TOP-SECRET") {
			t.Fatalf("traversal %s leaked secret file", tp)
		}
		assertSecurityHeaders(t, rec)
	}

	// Symlink escape is rejected with 404 and never leaks secret content.
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/escape.txt", nil))
	if rec.Code != http.StatusNotFound || strings.Contains(rec.Body.String(), "TOP-SECRET") {
		t.Fatalf("symlink escape: code=%d body=%q", rec.Code, rec.Body.String())
	}

	// Non-existent UIDir fails closed on handler construction.
	if _, err := NewHandler(Options{UIDir: filepath.Join(parent, "does-not-exist")}); err == nil {
		t.Fatal("expected error for non-existent MUMBO_ADMIN_UI_DIR")
	}
}
