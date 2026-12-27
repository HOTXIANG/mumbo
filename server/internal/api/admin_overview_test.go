package api

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/observability"
	"github.com/mumbo-org/mumbo/server/internal/presence"
)

type staticHealthChecker struct {
	report observability.ReadinessReport
}

func (s staticHealthChecker) Check(_ context.Context) observability.ReadinessReport {
	return s.report
}

func TestReadyzEndpointStatusCodesAndRedaction(t *testing.T) {
	cfg := config.Config{
		ListenAddr:       ":0",
		LiveKitURL:       "ws://user:lkpass@localhost:7880",
		LiveKitAPIKey:    testAPIKey,
		LiveKitAPISecret: testAPISecret,
		ServerName:       "Mumbo Test",
		ServerVersion:    "0.1.0",
		ProtocolVersion:  "1",
		TokenTTL:         time.Hour,
		ShutdownTimeout:  5 * time.Second,
	}
	store := channel.NewStore()
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}

	t.Run("200 when ready", func(t *testing.T) {
		hc := staticHealthChecker{
			report: observability.ReadinessReport{
				Status:    observability.StatusOK,
				Ready:     true,
				CheckedAt: time.Now().UTC(),
				Components: map[string]observability.ComponentHealth{
					"persistence": {Status: observability.StatusOK, Ready: true, LatencyMS: 1},
					"livekit":     {Status: observability.StatusOK, Ready: true, LatencyMS: 2},
					"redis":       {Status: observability.StatusNotConfigured, Ready: true, LatencyMS: 0},
				},
			},
		}
		h := NewHandlerWithOptions(cfg, store, minter, minter, nil, WithHealthChecker(hc))
		rec := doJSON(t, h, http.MethodGet, "/readyz", nil)
		if rec.Code != http.StatusOK {
			t.Fatalf("GET /readyz ready: got %d, want 200 (%s)", rec.Code, rec.Body.String())
		}
		for _, secret := range []string{testAPISecret, "lkpass", "user:lkpass"} {
			if strings.Contains(rec.Body.String(), secret) {
				t.Fatalf("/readyz leaked %q", secret)
			}
		}
	})

	t.Run("503 when degraded or not ready", func(t *testing.T) {
		for _, status := range []string{observability.StatusDegraded, observability.StatusNotReady} {
			hc := staticHealthChecker{
				report: observability.ReadinessReport{
					Status:    status,
					Ready:     false,
					CheckedAt: time.Now().UTC(),
					Components: map[string]observability.ComponentHealth{
						"redis": {Status: status, Ready: false, LatencyMS: 5},
					},
				},
			}
			h := NewHandlerWithOptions(cfg, store, minter, minter, nil, WithHealthChecker(hc))
			rec := doJSON(t, h, http.MethodGet, "/readyz", nil)
			if rec.Code != http.StatusServiceUnavailable {
				t.Fatalf("GET /readyz %s: got %d, want 503", status, rec.Code)
			}
		}
	})

	t.Run("healthz remains unchanged", func(t *testing.T) {
		h := NewHandlerWithOptions(cfg, store, minter, minter, nil)
		rec := doJSON(t, h, http.MethodGet, "/healthz", nil)
		if rec.Code != http.StatusOK || strings.TrimSpace(rec.Body.String()) != `{"status":"ok"}` {
			t.Fatalf("unexpected /healthz response: %d %q", rec.Code, rec.Body.String())
		}
	})
}

func TestAdminOverviewAndMetricsRBAC(t *testing.T) {
	const (
		bootstrapSecret = "admin-bootstrap-secret-value-12345"
		mcpSecret       = "mcp-secret-token-value-12345"
	)
	cfg := config.Config{
		ListenAddr:          ":0",
		LiveKitURL:          "ws://user:lkpass@localhost:7880",
		LiveKitAPIKey:       testAPIKey,
		LiveKitAPISecret:    testAPISecret,
		ServerName:          "Mumbo Test",
		ServerVersion:       "0.2.0",
		ProtocolVersion:     "1",
		TokenTTL:            time.Hour,
		ShutdownTimeout:     5 * time.Second,
		MCPEnabled:          true,
		MCPPath:             "/mcp",
		MCPAuthToken:        mcpSecret,
		MCPAllowDebugTools:  false,
		AdminEnabled:        true,
		AdminBootstrapToken: bootstrapSecret,
	}

	store := channel.NewStore()
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	tracker := presence.NewTracker()
	tracker.HandleWebhookEvent(presence.WebhookEvent{
		Event:       "participant_joined",
		Room:        presence.WebhookRoom{Name: "mumbo-root"},
		Participant: presence.WebhookParticipant{Identity: "alice", Name: "Alice"},
	}, func(roomName string) string { return channel.RootChannelID })

	eventLog := events.NewLog(16)
	eventLog.Record("channel_created", "root", nil)
	eventLog.Record("mcp_tool_call", "list_channels", map[string]any{"is_error": false})
	eventLog.Record("mcp_tool_call", "bad_tool", map[string]any{"is_error": true})

	startedAt := time.Now().UTC().Add(-15 * time.Second)
	metrics := observability.NewMetrics(startedAt)
	hc := staticHealthChecker{
		report: observability.ReadinessReport{
			Status:    observability.StatusOK,
			Ready:     true,
			CheckedAt: time.Now().UTC(),
			Components: map[string]observability.ComponentHealth{
				"persistence": {Status: observability.StatusNotConfigured, Ready: true, LatencyMS: 0},
				"livekit":     {Status: observability.StatusOK, Ready: true, LatencyMS: 3},
				"redis":       {Status: observability.StatusNotConfigured, Ready: true, LatencyMS: 0},
			},
		},
	}

	// Fail-closed when admin disabled: /overview and /metrics return 404.
	disabledCfg := cfg
	disabledCfg.AdminEnabled = false
	disabledHandler := NewHandlerWithOptions(disabledCfg, store, minter, minter, nil, WithMetrics(metrics), WithHealthChecker(hc))
	if rec := doJSON(t, disabledHandler, http.MethodGet, "/api/v1/admin/overview", nil); rec.Code != http.StatusNotFound {
		t.Fatalf("disabled overview: got %d, want 404", rec.Code)
	}
	if rec := doJSON(t, disabledHandler, http.MethodGet, "/metrics", nil); rec.Code != http.StatusNotFound {
		t.Fatalf("disabled metrics: got %d, want 404", rec.Code)
	}

	// Create a viewer session in MemorySessionStore to verify viewer+ RBAC explicitly.
	sessStore := adminauth.NewMemorySessionStore()
	viewerSessionID := "viewer-opaque-session-id"
	if err := sessStore.Create(context.Background(), adminauth.Session{
		ID:         viewerSessionID,
		Subject:    "viewer-user",
		Role:       adminauth.RoleViewer,
		CSRFToken:  "viewer-csrf",
		AuthMethod: adminauth.AuthMethodSession,
		CreatedAt:  time.Now().UTC(),
		ExpiresAt:  time.Now().UTC().Add(time.Hour),
	}); err != nil {
		t.Fatalf("create viewer session: %v", err)
	}
	adminSvc, err := adminauth.NewService(adminauth.Options{
		BootstrapToken: bootstrapSecret,
		Store:          sessStore,
		CookiePath:     adminauth.SharedCookiePath,
	})
	if err != nil {
		t.Fatalf("NewService: %v", err)
	}

	h := NewHandlerWithOptions(
		cfg,
		store,
		minter,
		minter,
		nil,
		WithAdminService(adminSvc),
		WithPresenceTracker(tracker),
		WithEventLog(eventLog),
		WithHealthChecker(hc),
		WithMetrics(metrics),
		WithStartedAt(startedAt),
	)

	// Unauthenticated overview & metrics -> 401.
	if rec := doJSON(t, h, http.MethodGet, "/api/v1/admin/overview", nil); rec.Code != http.StatusUnauthorized {
		t.Fatalf("unauth overview: got %d, want 401", rec.Code)
	}
	if rec := doJSON(t, h, http.MethodGet, "/metrics", nil); rec.Code != http.StatusUnauthorized {
		t.Fatalf("unauth metrics: got %d, want 401", rec.Code)
	}

	// Viewer session can read /api/v1/admin/overview without secret leakage.
	req := httptest.NewRequest(http.MethodGet, "/api/v1/admin/overview", nil)
	req.AddCookie(&http.Cookie{Name: adminauth.SessionCookieName, Value: viewerSessionID})
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("viewer overview: got %d (%s)", rec.Code, rec.Body.String())
	}
	for _, secret := range []string{testAPISecret, mcpSecret, bootstrapSecret, "lkpass", viewerSessionID} {
		if strings.Contains(rec.Body.String(), secret) {
			t.Fatalf("overview leaked %q: %s", secret, rec.Body.String())
		}
	}
	var ov adminOverviewResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &ov); err != nil {
		t.Fatalf("decode overview: %v", err)
	}
	if ov.Server.Version != "0.2.0" || ov.Server.ProtocolVersion != "1" {
		t.Fatalf("unexpected server summary: %+v", ov.Server)
	}
	if ov.UptimeSeconds < 14 {
		t.Fatalf("expected uptime >= 14s, got %d", ov.UptimeSeconds)
	}
	if ov.Runtime.Goroutines <= 0 || ov.Runtime.MemSysBytes == 0 || ov.Runtime.GoVersion == "" {
		t.Fatalf("unexpected runtime stats: %+v", ov.Runtime)
	}
	if ov.Counts.Channels != 1 || ov.Counts.ActiveRooms != 1 || ov.Counts.ActiveParticipants != 1 {
		t.Fatalf("unexpected counts: %+v", ov.Counts)
	}
	if ov.Counts.EventsRecorded != 3 || ov.Counts.EventsBuffered != 3 {
		t.Fatalf("unexpected event counts: %+v", ov.Counts)
	}
	if !ov.MCP.Enabled || ov.MCP.Endpoint != "/mcp" || ov.MCP.DebugTools || !ov.MCP.AuthRequired {
		t.Fatalf("unexpected MCP summary: %+v", ov.MCP)
	}
	if ov.MCP.ToolCalls != 2 || ov.MCP.ToolErrors != 1 {
		t.Fatalf("unexpected MCP tool counts: %+v", ov.MCP)
	}

	// Hit parameterized channel token routes and verify route template cardinality.
	for _, id := range []string{"secret-chan-1", "secret-chan-2"} {
		r := httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+id+"/token", strings.NewReader(`{"identity":"bob"}`))
		r.Header.Set("Content-Type", "application/json")
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
	}

	// Viewer session can read /metrics in Prometheus 0.0.4 format.
	req = httptest.NewRequest(http.MethodGet, "/metrics", nil)
	req.AddCookie(&http.Cookie{Name: adminauth.SessionCookieName, Value: viewerSessionID})
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("viewer metrics: got %d (%s)", rec.Code, rec.Body.String())
	}
	metricsBody := rec.Body.String()
	for _, rawID := range []string{"secret-chan-1", "secret-chan-2"} {
		if strings.Contains(metricsBody, rawID) {
			t.Fatalf("/metrics leaked raw path segment %q", rawID)
		}
	}
	if !strings.Contains(metricsBody, `route="/api/v1/channels/{id}/token"`) {
		t.Fatalf("expected route template label in metrics output:\n%s", metricsBody)
	}
	if !strings.Contains(metricsBody, "mumbo_mcp_tool_calls_total 2") || !strings.Contains(metricsBody, "mumbo_mcp_tool_errors_total 1") {
		t.Fatalf("expected MCP tool counters in metrics output:\n%s", metricsBody)
	}

	// Dedicated admin listener also serves /api/v1/admin/overview and /metrics with shared deps.
	dedicated := NewAdminHandlerWithOptions(
		cfg,
		adminSvc,
		nil,
		WithChannelStore(store),
		WithPresenceTracker(tracker),
		WithHealthChecker(hc),
		WithMetrics(metrics),
		WithEventLog(eventLog),
		WithStartedAt(startedAt),
	)
	req = httptest.NewRequest(http.MethodGet, "/api/v1/admin/overview", nil)
	req.Header.Set("Authorization", "Bearer "+bootstrapSecret)
	rec = httptest.NewRecorder()
	dedicated.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("dedicated admin overview: got %d (%s)", rec.Code, rec.Body.String())
	}
	var dedOV adminOverviewResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &dedOV); err != nil {
		t.Fatalf("decode dedicated overview: %v", err)
	}
	if dedOV.Counts.Channels != 1 || dedOV.Counts.ActiveRooms != 1 || dedOV.Counts.ActiveParticipants != 1 {
		t.Fatalf("unexpected dedicated overview counts: %+v", dedOV.Counts)
	}

	// Dedicated admin handler without WithChannelStore must not clobber the existing metrics snapshot provider.
	_ = NewAdminHandlerWithOptions(cfg, adminSvc, nil, WithMetrics(metrics))

	req = httptest.NewRequest(http.MethodGet, "/metrics", nil)
	req.Header.Set("Authorization", "Bearer "+bootstrapSecret)
	rec = httptest.NewRecorder()
	dedicated.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("dedicated metrics: got %d (%s)", rec.Code, rec.Body.String())
	}
	dedMetrics := rec.Body.String()
	for _, want := range []string{
		"mumbo_channels_total 1",
		"mumbo_active_rooms 1",
		"mumbo_active_participants 1",
	} {
		if !strings.Contains(dedMetrics, want) {
			t.Fatalf("expected dedicated /metrics to contain %q\n%s", want, dedMetrics)
		}
	}
}
