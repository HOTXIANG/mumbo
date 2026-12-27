package api

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	"github.com/mumbo-org/mumbo/server/internal/audit"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/mcp"
)

const testAdminBootstrapToken = "admin-diag-bootstrap-token-value"

func newAdminTestConfig(auditPath string) config.Config {
	return config.Config{
		ListenAddr:          ":0",
		LiveKitURL:          "ws://localhost:7880",
		LiveKitAPIKey:       testAPIKey,
		LiveKitAPISecret:    testAPISecret,
		ServerName:          "Mumbo Diag Test",
		ServerVersion:       "0.1.0",
		ProtocolVersion:     "1",
		TokenTTL:            time.Hour,
		ShutdownTimeout:     5 * time.Second,
		WriteTimeout:        15 * time.Second,
		MCPEnabled:          true,
		MCPPath:             "/mcp",
		MCPAuthToken:        "mcp-secret-token-value",
		MCPAllowDebugTools:  true,
		AdminEnabled:        true,
		AdminListenAddr:     config.DefaultAdminListenAddr,
		AdminBootstrapToken: testAdminBootstrapToken,
		TrustedProxies:      []netip.Prefix{netip.MustParsePrefix("10.0.0.0/8")},
		AuditPath:           auditPath,
	}
}

func doAdminGet(t *testing.T, h http.Handler, path string) *httptest.ResponseRecorder {
	t.Helper()
	req := httptest.NewRequest(http.MethodGet, path, nil)
	req.Header.Set("Authorization", "Bearer "+testAdminBootstrapToken)
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	return rec
}

func TestAdminDiagnosticsAuthAndFailClosed(t *testing.T) {
	paths := []string{
		"/api/v1/admin/audit",
		"/api/v1/admin/events/stream",
		"/api/v1/admin/webhooks/diagnostics",
		"/api/v1/admin/mcp/diagnostics",
	}

	disabled := newTestHandler(t)
	for _, p := range paths {
		rec := doJSON(t, disabled, http.MethodGet, p, nil)
		if rec.Code != http.StatusNotFound {
			t.Fatalf("disabled %s: want 404, got %d", p, rec.Code)
		}
	}

	cfg := newAdminTestConfig("")
	store := channel.NewStore()
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	enabled := NewHandler(cfg, store, minter, minter, nil)
	for _, p := range paths {
		rec := doJSON(t, enabled, http.MethodGet, p, nil)
		if rec.Code != http.StatusUnauthorized {
			t.Fatalf("unauthenticated %s: want 401, got %d", p, rec.Code)
		}
	}
}

func TestAdminAuditEndpointTrustedProxyAndPersistence(t *testing.T) {
	auditPath := filepath.Join(t.TempDir(), "audit.jsonl")
	cfg := newAdminTestConfig(auditPath)
	store := channel.NewStore()
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}

	auditStore, err := audit.NewJSONLStore(auditPath)
	if err != nil {
		t.Fatalf("NewJSONLStore: %v", err)
	}
	h := NewHandlerWithOptions(cfg, store, minter, minter, nil, WithAuditStore(auditStore))

	// Login via trusted proxy records forwarded client IP.
	req := httptest.NewRequest(http.MethodPost, "/api/v1/admin/auth/login", strings.NewReader(`{"token":"`+testAdminBootstrapToken+`"}`))
	req.RemoteAddr = "10.1.2.3:54321"
	req.Header.Set("X-Forwarded-For", "198.51.100.42")
	req.Header.Set("Content-Type", "application/json")
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("trusted proxy login: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}

	// Failed login from untrusted peer ignores spoofed X-Forwarded-For.
	req = httptest.NewRequest(http.MethodPost, "/api/v1/admin/auth/login", strings.NewReader(`{"token":"wrong"}`))
	req.RemoteAddr = "203.0.113.9:12345"
	req.Header.Set("X-Forwarded-For", "198.51.100.99")
	req.Header.Set("Content-Type", "application/json")
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("wrong login: want 401, got %d", rec.Code)
	}

	// Invalid query params return 400.
	for _, bad := range []string{
		"/api/v1/admin/audit?since=not-a-time",
		"/api/v1/admin/audit?until=not-a-time",
		"/api/v1/admin/audit?limit=0",
		"/api/v1/admin/audit?cursor=unknown",
		"/api/v1/admin/audit?since=2026-12-25T00:00:00Z&until=2026-12-24T00:00:00Z",
	} {
		rec = doAdminGet(t, h, bad)
		if rec.Code != http.StatusBadRequest {
			t.Fatalf("GET %s: want 400, got %d (%s)", bad, rec.Code, rec.Body.String())
		}
	}

	if err := auditStore.Close(); err != nil {
		t.Fatalf("Close auditStore: %v", err)
	}

	// Reopen audit store and mount fresh handler to verify persistence.
	reopened, err := audit.NewJSONLStore(auditPath)
	if err != nil {
		t.Fatalf("reopen NewJSONLStore: %v", err)
	}
	defer reopened.Close()
	h2 := NewHandlerWithOptions(cfg, store, minter, minter, nil, WithAuditStore(reopened))

	rec = doAdminGet(t, h2, "/api/v1/admin/audit?action=admin.login&limit=1")
	if rec.Code != http.StatusOK {
		t.Fatalf("GET /api/v1/admin/audit: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}
	var page1 audit.Page
	if err := json.Unmarshal(rec.Body.Bytes(), &page1); err != nil {
		t.Fatalf("decode page1: %v", err)
	}
	if len(page1.Entries) != 1 || page1.NextCursor == "" {
		t.Fatalf("expected 1 entry and next_cursor, got %+v", page1)
	}
	if page1.Entries[0].ClientIP != "203.0.113.9" || page1.Entries[0].Outcome != "denied" {
		t.Fatalf("expected untrusted peer IP 203.0.113.9 denied, got %+v", page1.Entries[0])
	}

	rec = doAdminGet(t, h2, "/api/v1/admin/audit?action=admin.login&limit=1&cursor="+page1.NextCursor)
	if rec.Code != http.StatusOK {
		t.Fatalf("GET page2: want 200, got %d", rec.Code)
	}
	var page2 audit.Page
	if err := json.Unmarshal(rec.Body.Bytes(), &page2); err != nil {
		t.Fatalf("decode page2: %v", err)
	}
	if len(page2.Entries) != 1 || page2.Entries[0].ClientIP != "198.51.100.42" || page2.Entries[0].Outcome != "success" {
		t.Fatalf("expected trusted proxy IP 198.51.100.42 success, got %+v", page2.Entries[0])
	}
	if strings.Contains(rec.Body.String(), testAdminBootstrapToken) {
		t.Fatal("audit response leaked admin bootstrap token")
	}
}

func TestAdminWebhookAndMCPDiagnosticsDedicatedListener(t *testing.T) {
	cfg := newAdminTestConfig("")
	store := channel.NewStore()
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	eventLog := events.NewLog(32)
	mcpPresence := events.NewPresenceStore()
	webhookDiag := NewWebhookDiagnostics()
	mcpServer := mcp.NewMumboServer(cfg, store, minter, eventLog, mcpPresence)
	adminSvc, err := adminauth.NewService(adminauth.Options{
		BootstrapToken: cfg.AdminBootstrapToken,
		TrustedProxies: cfg.TrustedProxies,
		CookiePath:     adminauth.DefaultCookiePath,
	})
	if err != nil {
		t.Fatalf("NewService: %v", err)
	}

	publicHandler := NewHandlerWithOptions(cfg, store, minter, minter, nil,
		WithEventLog(eventLog),
		WithPresenceStore(mcpPresence),
		WithWebhookDiagnostics(webhookDiag),
		WithMCPServer(mcpServer),
		WithSharedAdminRoutes(false),
	)
	adminHandler := NewAdminHandlerWithOptions(cfg, adminSvc, nil,
		WithEventLog(eventLog),
		WithWebhookDiagnostics(webhookDiag),
		WithMCPServer(mcpServer),
	)

	// 1. Valid signed webhook.
	validBody := []byte(`{"event":"room_started","room":{"name":"mumbo-root"}}`)
	if rec := postWebhook(t, publicHandler, validBody); rec.Code != http.StatusOK {
		t.Fatalf("valid webhook: want 200, got %d", rec.Code)
	}
	// 2. Rejected signature with secret header.
	req := httptest.NewRequest(http.MethodPost, "/api/v1/webhooks/livekit", bytes.NewReader(validBody))
	req.Header.Set("Authorization", "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ0ZXN0In0.raw_sig_leak")
	rec := httptest.NewRecorder()
	publicHandler.ServeHTTP(rec, req)
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("bad sig webhook: want 401, got %d", rec.Code)
	}
	// 3. Valid signature with malformed JSON body.
	badBody := []byte(`{"secret":"body-secret-never-leak",`)
	if rec := postWebhook(t, publicHandler, badBody); rec.Code != http.StatusBadRequest {
		t.Fatalf("bad body webhook: want 400, got %d", rec.Code)
	}

	// Query webhook diagnostics via dedicated admin listener.
	rec = doAdminGet(t, adminHandler, "/api/v1/admin/webhooks/diagnostics")
	if rec.Code != http.StatusOK {
		t.Fatalf("GET webhooks/diagnostics: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}
	whBody := rec.Body.String()
	for _, leak := range []string{"raw_sig_leak", "body-secret-never-leak"} {
		if strings.Contains(whBody, leak) {
			t.Fatalf("webhook diagnostics leaked %q: %s", leak, whBody)
		}
	}
	var whSnap WebhookDiagnosticsSnapshot
	if err := json.Unmarshal(rec.Body.Bytes(), &whSnap); err != nil {
		t.Fatalf("decode webhook diagnostics: %v", err)
	}
	if whSnap.Received != 3 || whSnap.Verified != 1 || whSnap.RejectedSignature != 1 || whSnap.RejectedBody != 1 {
		t.Fatalf("unexpected webhook counters: %+v", whSnap)
	}
	if whSnap.EventsByType["room_started"] != 1 {
		t.Fatalf("unexpected events_by_type: %+v", whSnap.EventsByType)
	}
	if len(whSnap.RecentFailures) != 2 || whSnap.RecentFailures[0].Reason != "invalid_body" || whSnap.RecentFailures[1].Reason != "invalid_signature" {
		t.Fatalf("unexpected recent_failures order: %+v", whSnap.RecentFailures)
	}

	// Execute MCP tool call via public /mcp endpoint.
	callBody := []byte(`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"server_info","arguments":{}}}`)
	req = httptest.NewRequest(http.MethodPost, "/mcp", bytes.NewReader(callBody))
	req.Header.Set("Authorization", "Bearer "+cfg.MCPAuthToken)
	req.Header.Set("Content-Type", "application/json")
	rec = httptest.NewRecorder()
	publicHandler.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("POST /mcp server_info: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}

	// Query MCP diagnostics via dedicated admin listener.
	rec = doAdminGet(t, adminHandler, "/api/v1/admin/mcp/diagnostics")
	if rec.Code != http.StatusOK {
		t.Fatalf("GET mcp/diagnostics: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}
	mcpBody := rec.Body.String()
	for _, leak := range []string{cfg.MCPAuthToken, testAPISecret} {
		if strings.Contains(mcpBody, leak) {
			t.Fatalf("mcp diagnostics leaked %q: %s", leak, mcpBody)
		}
	}
	var mcpResp adminMCPDiagnosticsResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &mcpResp); err != nil {
		t.Fatalf("decode mcp diagnostics: %v", err)
	}
	if !mcpResp.Enabled || mcpResp.Endpoint != "/mcp" || !mcpResp.AuthRequired || !mcpResp.DebugTools {
		t.Fatalf("unexpected mcp metadata: %+v", mcpResp)
	}
	if mcpResp.TotalCalls != 1 || mcpResp.TotalErrors != 0 || mcpResp.LastCallAt == nil {
		t.Fatalf("unexpected mcp counters: %+v", mcpResp)
	}
}

func TestAdminEventsSSEReplayFilterAndWriteTimeoutBypass(t *testing.T) {
	cfg := newAdminTestConfig("")
	store := channel.NewStore()
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	eventLog := events.NewLog(16)
	eventLog.Record("alpha", "one", map[string]any{"secret": "never-leak"})
	eventLog.Record("beta", "two", nil)
	eventLog.Record("alpha", "three", nil)

	handler := NewHandlerWithOptions(cfg, store, minter, minter, nil,
		WithEventLog(eventLog),
		WithSSEHeartbeat(50*time.Millisecond),
	)

	// Invalid Last-Event-ID rejected with 400 before SSE upgrade.
	req := httptest.NewRequest(http.MethodGet, "/api/v1/admin/events/stream", nil)
	req.Header.Set("Authorization", "Bearer "+testAdminBootstrapToken)
	req.Header.Set("Last-Event-ID", "abc")
	rec := httptest.NewRecorder()
	handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusBadRequest {
		t.Fatalf("invalid Last-Event-ID: want 400, got %d", rec.Code)
	}

	// Start real HTTP server with an aggressive 80ms WriteTimeout to verify
	// ResponseController.SetWriteDeadline(time.Time{}) keeps SSE alive past it.
	ts := httptest.NewUnstartedServer(handler)
	ts.Config.WriteTimeout = 80 * time.Millisecond
	ts.Start()
	defer ts.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()

	sseReq, err := http.NewRequestWithContext(ctx, http.MethodGet, ts.URL+"/api/v1/admin/events/stream?types=alpha", nil)
	if err != nil {
		t.Fatalf("NewRequestWithContext: %v", err)
	}
	sseReq.Header.Set("Authorization", "Bearer "+testAdminBootstrapToken)
	sseReq.Header.Set("Last-Event-ID", "1")

	resp, err := ts.Client().Do(sseReq)
	if err != nil {
		t.Fatalf("SSE connect: %v", err)
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		t.Fatalf("SSE status: want 200, got %d", resp.StatusCode)
	}
	if ct := resp.Header.Get("Content-Type"); !strings.HasPrefix(ct, "text/event-stream") {
		t.Fatalf("unexpected Content-Type: %q", ct)
	}

	lines := make(chan string, 128)
	readDone := make(chan struct{})
	go func() {
		defer close(readDone)
		scanner := bufio.NewScanner(resp.Body)
		for scanner.Scan() {
			lines <- scanner.Text()
		}
	}()

	waitFor := func(substr string) string {
		t.Helper()
		deadline := time.After(2 * time.Second)
		for {
			select {
			case line := <-lines:
				if strings.Contains(line, substr) {
					return line
				}
			case <-deadline:
				t.Fatalf("timed out waiting for SSE line containing %q", substr)
			}
		}
	}

	// Replayed event #3 ("alpha", "three") must arrive (event #2 "beta" filtered out).
	waitFor(`"summary":"three"`)

	// Survive well past the 80ms WriteTimeout and receive a heartbeat comment.
	time.Sleep(160 * time.Millisecond)
	waitFor(": heartbeat")

	// Live event emitted after WriteTimeout has elapsed must arrive redacted.
	eventLog.Record("alpha", "four", map[string]any{"token": "live-secret-token"})
	liveLine := waitFor(`"summary":"four"`)
	if strings.Contains(liveLine, "live-secret-token") {
		t.Fatalf("SSE live event leaked secret: %s", liveLine)
	}
	if !strings.Contains(liveLine, events.RedactedValue) {
		t.Fatalf("expected redacted token in SSE event: %s", liveLine)
	}

	// Disconnect client cleanly.
	cancel()
	_ = resp.Body.Close()
	select {
	case <-readDone:
	case <-time.After(1 * time.Second):
		t.Fatal("SSE reader did not exit after disconnect")
	}
}

func TestAdminEventsSSEReplayGapAndWebhookFailureBound(t *testing.T) {
	cfg := newAdminTestConfig("")
	store := channel.NewStore()
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	eventLog := events.NewLog(2)
	eventLog.Record("evt", "one", nil)
	eventLog.Record("evt", "two", nil)
	eventLog.Record("evt", "three", nil)
	eventLog.Record("evt", "four", nil)

	diag := NewWebhookDiagnostics()
	for range maxWebhookFailures + 10 {
		diag.recordRejectedSignature("bad Bearer raw-token-value")
	}
	snap := diag.Snapshot()
	if len(snap.RecentFailures) != maxWebhookFailures {
		t.Fatalf("expected bounded failure list of %d, got %d", maxWebhookFailures, len(snap.RecentFailures))
	}
	if strings.Contains(snap.RecentFailures[0].Summary, "raw-token-value") {
		t.Fatalf("expected redacted webhook failure summary, got %q", snap.RecentFailures[0].Summary)
	}

	handler := NewHandlerWithOptions(cfg, store, minter, minter, nil,
		WithEventLog(eventLog),
		WithWebhookDiagnostics(diag),
		WithSSEHeartbeat(50*time.Millisecond),
	)
	ts := httptest.NewServer(handler)
	defer ts.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, ts.URL+"/api/v1/admin/events/stream", nil)
	if err != nil {
		t.Fatalf("NewRequestWithContext: %v", err)
	}
	req.Header.Set("Authorization", "Bearer "+testAdminBootstrapToken)
	req.Header.Set("Last-Event-ID", "1")
	resp, err := ts.Client().Do(req)
	if err != nil {
		t.Fatalf("SSE gap connect: %v", err)
	}
	defer resp.Body.Close()

	scanner := bufio.NewScanner(resp.Body)
	var seenLag, seenFour bool
	for scanner.Scan() {
		line := scanner.Text()
		if strings.Contains(line, `"reason":"replay_gap"`) {
			seenLag = true
		}
		if strings.Contains(line, `"summary":"four"`) {
			seenFour = true
		}
		if seenLag && seenFour {
			break
		}
	}
	cancel()
	if !seenLag || !seenFour {
		t.Fatalf("expected replay_gap lag event and retained event four (lag=%v four=%v)", seenLag, seenFour)
	}
}
