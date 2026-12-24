//go:build adminui

package adminui

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestEmbeddedAssetsServed(t *testing.T) {
	if !HasEmbedded() {
		t.Fatal("expected HasEmbedded() == true when built with -tags adminui")
	}

	h, err := NewHandler(Options{})
	if err != nil {
		t.Fatalf("NewHandler embedded: %v", err)
	}

	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/", nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("GET / embedded: want 200, got %d", rec.Code)
	}
	assertSecurityHeaders(t, rec)
	if got := rec.Header().Get("Cache-Control"); got != CacheControlNoStore {
		t.Fatalf("GET / Cache-Control = %q, want no-store", got)
	}
	body := rec.Body.String()
	if !strings.Contains(body, "<!doctype html>") && !strings.Contains(body, "<div id=\"app\">") {
		t.Fatalf("unexpected embedded index.html: %s", body)
	}
	if strings.Contains(body, "http://") || strings.Contains(body, "https://") {
		t.Fatalf("embedded index.html contains external URL: %s", body)
	}
}
