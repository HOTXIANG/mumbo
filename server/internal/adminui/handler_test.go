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

func assertSecurityHeaders(t *testing.T, rec *httptest.ResponseRecorder) {
	t.Helper()
	wants := map[string]string{
		"Content-Security-Policy": ContentSecurityPolicy,
		"X-Content-Type-Options":  "nosniff",
		"X-Frame-Options":         "DENY",
		"Referrer-Policy":         "no-referrer",
		"Permissions-Policy":      PermissionsPolicy,
	}
	for k, want := range wants {
		if got := rec.Header().Get(k); got != want {
			t.Errorf("header %s: got %q, want %q", k, got, want)
		}
	}
	if got := rec.Header().Get("Access-Control-Allow-Origin"); got == "*" {
		t.Errorf("unexpected wildcard CORS header Access-Control-Allow-Origin: %q", got)
	}
}

func TestHandlerSecurityHeadersCachingAndSPAFallback(t *testing.T) {
	fsys := fstest.MapFS{
		"index.html":                  &fstest.MapFile{Data: []byte("<!doctype html><html><body>Mumbo Admin</body></html>")},
		"assets/index-AbCd1234.js":    &fstest.MapFile{Data: []byte("console.log('admin');")},
		"assets/index-EfGh5678.css":   &fstest.MapFile{Data: []byte("body{color:black}")},
		"logo.svg":                    &fstest.MapFile{Data: []byte("<svg></svg>")},
		"subdir/nested-file-noext":    &fstest.MapFile{Data: []byte("nested")},
		"nested/index.html":           &fstest.MapFile{Data: []byte("nested index")},
		"assets/font-12345678.woff2":  &fstest.MapFile{Data: []byte("woff2data")},
		"runtime-config-87654321.css": &fstest.MapFile{Data: []byte("html{}")},
	}
	h := NewHandlerWithFS(fsys)

	// Root serves index.html with no-store.
	req := httptest.NewRequest(http.MethodGet, "/", nil)
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("GET /: got %d, want 200", rec.Code)
	}
	assertSecurityHeaders(t, rec)
	if got := rec.Header().Get("Cache-Control"); got != CacheControlNoStore {
		t.Fatalf("GET / Cache-Control: got %q, want %q", got, CacheControlNoStore)
	}
	if !strings.Contains(rec.Header().Get("Content-Type"), "text/html") {
		t.Fatalf("GET / Content-Type: got %q", rec.Header().Get("Content-Type"))
	}
	if !strings.Contains(rec.Body.String(), "Mumbo Admin") {
		t.Fatalf("unexpected body: %q", rec.Body.String())
	}

	// Direct /index.html also serves no-store.
	req = httptest.NewRequest(http.MethodGet, "/index.html", nil)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || rec.Header().Get("Cache-Control") != CacheControlNoStore {
		t.Fatalf("GET /index.html: code=%d cache=%q", rec.Code, rec.Header().Get("Cache-Control"))
	}
	assertSecurityHeaders(t, rec)

	// Hashed asset serves immutable cache header.
	req = httptest.NewRequest(http.MethodGet, "/assets/index-AbCd1234.js", nil)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("GET hashed js: got %d, want 200", rec.Code)
	}
	assertSecurityHeaders(t, rec)
	if got := rec.Header().Get("Cache-Control"); got != CacheControlImmutable {
		t.Fatalf("hashed js Cache-Control: got %q, want %q", got, CacheControlImmutable)
	}
	if !strings.Contains(rec.Header().Get("Content-Type"), "javascript") {
		t.Fatalf("hashed js Content-Type: got %q", rec.Header().Get("Content-Type"))
	}

	// Non-hashed root asset uses no-cache revalidation.
	req = httptest.NewRequest(http.MethodGet, "/logo.svg", nil)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || rec.Header().Get("Cache-Control") != CacheControlRevalidate {
		t.Fatalf("GET /logo.svg: code=%d cache=%q", rec.Code, rec.Header().Get("Cache-Control"))
	}
	assertSecurityHeaders(t, rec)

	// SPA route fallback works for GET without extension.
	req = httptest.NewRequest(http.MethodGet, "/dashboard/rooms", nil)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), "Mumbo Admin") {
		t.Fatalf("GET SPA route: code=%d body=%q", rec.Code, rec.Body.String())
	}
	if rec.Header().Get("Cache-Control") != CacheControlNoStore {
		t.Fatalf("SPA fallback Cache-Control: got %q, want %q", rec.Header().Get("Cache-Control"), CacheControlNoStore)
	}
	assertSecurityHeaders(t, rec)

	// Missing asset or path with extension never falls back to index.html.
	for _, missing := range []string{"/assets/missing-12345678.js", "/missing.css", "/favicon.ico"} {
		req = httptest.NewRequest(http.MethodGet, missing, nil)
		rec = httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		if rec.Code != http.StatusNotFound {
			t.Errorf("GET %s: got %d, want 404", missing, rec.Code)
		}
		assertSecurityHeaders(t, rec)
	}

	// Reserved API/MCP/ops paths never fall back to index.html.
	for _, reserved := range []string{"/api", "/api/v1/admin/overview", "/api/v1/missing", "/mcp", "/mcp/sse", "/metrics", "/readyz", "/healthz"} {
		for _, method := range []string{http.MethodGet, http.MethodPost} {
			req = httptest.NewRequest(method, reserved, nil)
			rec = httptest.NewRecorder()
			h.ServeHTTP(rec, req)
			if rec.Code != http.StatusNotFound {
				t.Errorf("%s %s: got %d, want 404", method, reserved, rec.Code)
			}
			assertSecurityHeaders(t, rec)
		}
	}

	// Non-GET methods never trigger SPA fallback.
	for _, method := range []string{http.MethodPost, http.MethodPut, http.MethodDelete, http.MethodPatch} {
		req = httptest.NewRequest(method, "/dashboard", nil)
		rec = httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		if rec.Code != http.StatusMethodNotAllowed {
			t.Errorf("%s /dashboard: got %d, want 405", method, rec.Code)
		}
		if strings.Contains(rec.Body.String(), "Mumbo Admin") {
			t.Errorf("%s /dashboard must not return index.html", method)
		}
		assertSecurityHeaders(t, rec)
	}
	// HEAD on SPA route does not trigger GET-only SPA fallback.
	req = httptest.NewRequest(http.MethodHead, "/dashboard", nil)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusMethodNotAllowed {
		t.Fatalf("HEAD /dashboard: got %d, want 405", rec.Code)
	}
	assertSecurityHeaders(t, rec)
}

func TestHandlerDiskOverrideBlocksTraversalAndSymlinkEscape(t *testing.T) {
	outerDir := t.TempDir()
	secretFile := filepath.Join(outerDir, "secret.txt")
	if err := os.WriteFile(secretFile, []byte("top-secret-value"), 0o600); err != nil {
		t.Fatalf("write secret: %v", err)
	}

	uiDir := filepath.Join(outerDir, "ui")
	if err := os.MkdirAll(filepath.Join(uiDir, "assets"), 0o755); err != nil {
		t.Fatalf("mkdir ui/assets: %v", err)
	}
	if err := os.WriteFile(filepath.Join(uiDir, "index.html"), []byte("<!doctype html>Disk UI"), 0o644); err != nil {
		t.Fatalf("write index.html: %v", err)
	}
	if err := os.WriteFile(filepath.Join(uiDir, "assets", "app-12345678.js"), []byte("export const ok = true;"), 0o644); err != nil {
		t.Fatalf("write asset: %v", err)
	}
	escapeLink := filepath.Join(uiDir, "leak.txt")
	if err := os.Symlink(secretFile, escapeLink); err != nil {
		t.Fatalf("symlink: %v", err)
	}

	h := NewHandler(uiDir)

	// Valid disk override files work with strict headers.
	req := httptest.NewRequest(http.MethodGet, "/", nil)
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), "Disk UI") {
		t.Fatalf("GET / disk override: code=%d body=%q", rec.Code, rec.Body.String())
	}
	assertSecurityHeaders(t, rec)

	req = httptest.NewRequest(http.MethodGet, "/assets/app-12345678.js", nil)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || rec.Header().Get("Cache-Control") != CacheControlImmutable {
		t.Fatalf("GET disk asset: code=%d cache=%q", rec.Code, rec.Header().Get("Cache-Control"))
	}
	assertSecurityHeaders(t, rec)

	// Directory request does not list directory contents.
	req = httptest.NewRequest(http.MethodGet, "/assets/", nil)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusNotFound {
		t.Fatalf("GET /assets/: got %d, want 404", rec.Code)
	}
	assertSecurityHeaders(t, rec)

	// Traversal payloads rejected with 400 and never leak secret content.
	traversalPaths := []string{
		"/../secret.txt",
		"/assets/../../secret.txt",
		"/%2e%2e/secret.txt",
		"/%2E%2E/secret.txt",
		"/assets/%2e%2e%2f%2e%2e%2fsecret.txt",
		"/..\\secret.txt",
		"/%5csecret.txt",
		"/assets/foo%00.js",
	}
	for _, p := range traversalPaths {
		req = httptest.NewRequest(http.MethodGet, p, nil)
		rec = httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		if rec.Code != http.StatusBadRequest {
			t.Errorf("GET %s: got %d, want 400", p, rec.Code)
		}
		if strings.Contains(rec.Body.String(), "top-secret-value") {
			t.Errorf("GET %s leaked secret content", p)
		}
		assertSecurityHeaders(t, rec)
	}

	// Symlink escaping uiDir rejected with 400 and never leaks secret content.
	req = httptest.NewRequest(http.MethodGet, "/leak.txt", nil)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusBadRequest {
		t.Fatalf("GET /leak.txt symlink escape: got %d, want 400", rec.Code)
	}
	if strings.Contains(rec.Body.String(), "top-secret-value") {
		t.Fatal("GET /leak.txt leaked secret content")
	}
	assertSecurityHeaders(t, rec)
}

func TestHandlerStubOrEmbeddedMatchesBuildTag(t *testing.T) {
	h := NewHandler("")
	req := httptest.NewRequest(http.MethodGet, "/", nil)
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	assertSecurityHeaders(t, rec)

	if Embedded() {
		if rec.Code != http.StatusOK {
			t.Fatalf("embedded build GET /: got %d, want 200 (%s)", rec.Code, rec.Body.String())
		}
		if rec.Header().Get("Cache-Control") != CacheControlNoStore {
			t.Fatalf("embedded build GET / Cache-Control: got %q, want %q", rec.Header().Get("Cache-Control"), CacheControlNoStore)
		}
		if !strings.Contains(rec.Header().Get("Content-Type"), "text/html") {
			t.Fatalf("embedded build GET / Content-Type: got %q", rec.Header().Get("Content-Type"))
		}
	} else {
		if rec.Code != http.StatusNotFound {
			t.Fatalf("stub build GET /: got %d, want 404", rec.Code)
		}
	}
}
