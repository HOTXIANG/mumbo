package api

import (
	"errors"
	"go/ast"
	"go/parser"
	"go/token"
	"net/http"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/observability"
	"github.com/mumbo-org/mumbo/server/internal/presence"
)

func TestMountedRoutesMatchPrometheusAllowlist(t *testing.T) {
	files, err := filepath.Glob("*.go")
	if err != nil {
		t.Fatalf("glob *.go: %v", err)
	}
	fset := token.NewFileSet()
	checked := 0
	for _, file := range files {
		if strings.HasSuffix(file, "_test.go") {
			continue
		}
		node, err := parser.ParseFile(fset, file, nil, 0)
		if err != nil {
			t.Fatalf("parse %s: %v", file, err)
		}
		ast.Inspect(node, func(n ast.Node) bool {
			call, ok := n.(*ast.CallExpr)
			if !ok || len(call.Args) == 0 {
				return true
			}
			sel, ok := call.Fun.(*ast.SelectorExpr)
			if !ok || (sel.Sel.Name != "Handle" && sel.Sel.Name != "HandleFunc") {
				return true
			}
			lit, ok := call.Args[0].(*ast.BasicLit)
			if !ok || lit.Kind != token.STRING {
				return true
			}
			pattern, err := strconv.Unquote(lit.Value)
			if err != nil {
				return true
			}
			// Exclude SPA catch-all mount root.
			if pattern == "/" {
				return true
			}
			checked++
			_, wantRoute, hasMethod := strings.Cut(pattern, " ")
			if !hasMethod {
				wantRoute = pattern
			}
			got := observability.NormalizeRoutePattern(pattern)
			if got != wantRoute {
				pos := fset.Position(lit.Pos())
				t.Errorf("%s:%d: route pattern %q normalized to %q, want %q (update observability.allowedRouteTemplates)",
					pos.Filename, pos.Line, pattern, got, wantRoute)
			}
			return true
		})
	}
	if checked == 0 {
		t.Fatal("expected to inspect mounted route patterns, found 0")
	}
}

func TestHTTPMetricsEmitExactRouteTemplatesAndModerationActions(t *testing.T) {
	store := channel.NewStore()
	teamCh, err := store.Create(channel.CreateRequest{
		ParentID: channel.RootChannelID,
		Name:     "Team",
		MaxUsers: 10,
	})
	if err != nil {
		t.Fatalf("create team channel: %v", err)
	}

	cfg := config.Config{
		ListenAddr:          ":0",
		LiveKitURL:          "ws://localhost:7880",
		LiveKitAPIKey:       testAPIKey,
		LiveKitAPISecret:    testAPISecret,
		ServerName:          "Mumbo Test",
		ServerVersion:       "0.1.0",
		ProtocolVersion:     "1",
		TokenTTL:            2 * time.Hour,
		MCPEnabled:          true,
		MCPPath:             "/mcp",
		AdminEnabled:        true,
		AdminBootstrapToken: "test-bootstrap-token-120",
	}
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}

	sessStore := &roleSessionStore{sessions: map[string]adminauth.Session{
		"admin-sess": {
			ID:         "admin-sess",
			Subject:    "admin-op",
			Role:       adminauth.RoleAdmin,
			AuthMethod: adminauth.AuthMethodSession,
			CSRFToken:  "admin-csrf",
			ExpiresAt:  time.Now().Add(time.Hour),
		},
	}}
	adminSvc, err := adminauth.NewService(adminauth.Options{
		BootstrapToken: cfg.AdminBootstrapToken,
		Store:          sessStore,
		CookiePath:     adminauth.SharedCookiePath,
	})
	if err != nil {
		t.Fatalf("adminauth.NewService: %v", err)
	}

	mockRooms := &mockModerationRoomManager{
		rooms: []livekit.RoomSnapshot{
			{Name: "mumbo-root", NumParticipants: 1},
		},
		participants: map[string][]livekit.ParticipantSnapshot{
			"mumbo-root": {
				{
					Identity:    "alice",
					Name:        "Alice",
					IsMuted:     false,
					AudioTracks: []livekit.TrackSnapshot{{SID: "TR_audio_1", Muted: false}},
				},
			},
		},
	}
	tracker := presence.NewTracker()
	tracker.ApplyWebhookEvent("participant_joined", "mumbo-root", "alice", "Alice")
	metrics := observability.NewMetrics(time.Now().UTC())

	h := NewHandlerWithOptions(
		cfg, store, minter, minter, nil,
		WithAdminService(adminSvc),
		WithRoomManager(mockRooms),
		WithPresenceTracker(tracker),
		WithMetrics(metrics),
	)

	// 1. Exercise representative public and admin routes (avoiding high-cardinality collapse to "other").
	routeRequests := []struct {
		method    string
		path      string
		wantRoute string
	}{
		{http.MethodGet, "/healthz", "/healthz"},
		{http.MethodGet, "/api/v1/server", "/api/v1/server"},
		{http.MethodGet, "/api/v1/channels", "/api/v1/channels"},
		{http.MethodGet, "/api/v1/channels/root", "/api/v1/channels/{id}"},
		{http.MethodGet, "/api/v1/admin/overview", "/api/v1/admin/overview"},
		{http.MethodGet, "/api/v1/admin/rooms", "/api/v1/admin/rooms"},
		{http.MethodGet, "/api/v1/admin/rooms/mumbo-root/participants", "/api/v1/admin/rooms/{roomName}/participants"},
		{http.MethodGet, "/api/v1/admin/bans", "/api/v1/admin/bans"},
		{http.MethodGet, "/api/v1/admin/bans/ban-123", "/api/v1/admin/bans/{id}"},
		{http.MethodGet, "/api/v1/admin/allowlist", "/api/v1/admin/allowlist"},
		{http.MethodDelete, "/api/v1/admin/allowlist/alice", "/api/v1/admin/allowlist/{identity}"},
		{http.MethodGet, "/api/v1/admin/webhooks/diagnostics", "/api/v1/admin/webhooks/diagnostics"},
		{http.MethodGet, "/api/v1/admin/mcp/diagnostics", "/api/v1/admin/mcp/diagnostics"},
		{http.MethodGet, "/api/v1/admin/channels/root/agents", "/api/v1/admin/channels/{id}/agents"},
		{http.MethodDelete, "/api/v1/admin/channels/root/agents/disp-1", "/api/v1/admin/channels/{id}/agents/{dispatchId}"},
		{http.MethodPost, "/api/v1/admin/channels/root/token", "/api/v1/admin/channels/{id}/token"},
		{http.MethodGet, "/api/v1/admin/egress", "/api/v1/admin/egress"},
		{http.MethodPost, "/api/v1/admin/rooms/mumbo-root/egress/start", "/api/v1/admin/rooms/{roomName}/egress/start"},
		{http.MethodPost, "/api/v1/admin/egress/EG_1/stop", "/api/v1/admin/egress/{egressID}/stop"},
		{http.MethodGet, "/api/v1/admin/ingress", "/api/v1/admin/ingress"},
		{http.MethodDelete, "/api/v1/admin/ingress/IN_1", "/api/v1/admin/ingress/{ingressID}"},
	}
	for _, rr := range routeRequests {
		_ = doAdminRequest(t, h, rr.method, rr.path, "admin-sess", "admin-csrf", nil)
	}

	// 2. Exercise successful moderation handlers for every action label.
	// Mute & unmute.
	if rec := doAdminRequest(t, h, http.MethodPost, "/api/v1/admin/rooms/mumbo-root/participants/alice/mute", "admin-sess", "admin-csrf", map[string]any{"muted": true}); rec.Code != http.StatusOK {
		t.Fatalf("mute: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}
	if rec := doAdminRequest(t, h, http.MethodPost, "/api/v1/admin/rooms/mumbo-root/participants/alice/mute", "admin-sess", "admin-csrf", map[string]any{"muted": false}); rec.Code != http.StatusOK {
		t.Fatalf("unmute: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}
	// Deafen & undeafen.
	if rec := doAdminRequest(t, h, http.MethodPost, "/api/v1/admin/rooms/mumbo-root/participants/alice/deafen", "admin-sess", "admin-csrf", map[string]any{"deafened": true}); rec.Code != http.StatusOK {
		t.Fatalf("deafen: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}
	if rec := doAdminRequest(t, h, http.MethodPost, "/api/v1/admin/rooms/mumbo-root/participants/alice/deafen", "admin-sess", "admin-csrf", map[string]any{"deafened": false}); rec.Code != http.StatusOK {
		t.Fatalf("undeafen: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}
	// Update room metadata.
	if rec := doAdminRequest(t, h, http.MethodPut, "/api/v1/admin/rooms/mumbo-root/metadata", "admin-sess", "admin-csrf", map[string]any{"metadata": `{"topic":"sync"}`}); rec.Code != http.StatusOK {
		t.Fatalf("metadata: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}
	// Update subscriptions.
	if rec := doAdminRequest(t, h, http.MethodPost, "/api/v1/admin/rooms/mumbo-root/participants/alice/subscriptions", "admin-sess", "admin-csrf", map[string]any{"track_sids": []string{"TR_audio_1"}, "subscribe": false}); rec.Code != http.StatusOK {
		t.Fatalf("subscriptions: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}
	// Move (SFU path).
	if rec := doAdminRequest(t, h, http.MethodPost, "/api/v1/admin/rooms/mumbo-root/participants/alice/move", "admin-sess", "admin-csrf", map[string]any{"target_channel_id": teamCh.ID}); rec.Code != http.StatusOK {
		t.Fatalf("move SFU: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}
	// Move (rpc_switch fallback path).
	mockRooms.moveErr = livekit.ErrUnsupportedRPC
	mockRooms.rpcResp = `{"accepted":true}`
	if rec := doAdminRequest(t, h, http.MethodPost, "/api/v1/admin/rooms/mumbo-root/participants/alice/move", "admin-sess", "admin-csrf", map[string]any{"target_channel_id": teamCh.ID}); rec.Code != http.StatusOK {
		t.Fatalf("move rpc_switch: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}
	// Failed kick must NOT increment moderation counter.
	mockRooms.removeErr = errors.New("sfu down")
	if rec := doAdminRequest(t, h, http.MethodPost, "/api/v1/admin/rooms/mumbo-root/participants/alice/kick", "admin-sess", "admin-csrf", nil); rec.Code != http.StatusBadGateway {
		t.Fatalf("failed kick: want 502, got %d (%s)", rec.Code, rec.Body.String())
	}
	// Successful kick.
	mockRooms.removeErr = nil
	if rec := doAdminRequest(t, h, http.MethodPost, "/api/v1/admin/rooms/mumbo-root/participants/alice/kick", "admin-sess", "admin-csrf", nil); rec.Code != http.StatusOK {
		t.Fatalf("kick: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}

	// Render Prometheus text output and assert exact labels & counts.
	body := string(metrics.Render())
	if strings.Contains(body, `route="other"`) {
		t.Fatalf("unexpected route=\"other\" in metrics output:\n%s", body)
	}
	for _, rr := range routeRequests {
		needle := `mumbo_http_requests_total{method="` + rr.method + `",route="` + rr.wantRoute + `",`
		if !strings.Contains(body, needle) {
			t.Errorf("expected metrics output to contain %q\n--- body ---\n%s", needle, body)
		}
	}
	for _, modRoute := range []struct {
		method string
		route  string
	}{
		{http.MethodPost, "/api/v1/admin/rooms/{roomName}/participants/{identity}/kick"},
		{http.MethodPost, "/api/v1/admin/rooms/{roomName}/participants/{identity}/mute"},
		{http.MethodPost, "/api/v1/admin/rooms/{roomName}/participants/{identity}/deafen"},
		{http.MethodPost, "/api/v1/admin/rooms/{roomName}/participants/{identity}/move"},
		{http.MethodPut, "/api/v1/admin/rooms/{roomName}/metadata"},
		{http.MethodPost, "/api/v1/admin/rooms/{roomName}/participants/{identity}/subscriptions"},
	} {
		needle := `mumbo_http_requests_total{method="` + modRoute.method + `",route="` + modRoute.route + `",`
		if !strings.Contains(body, needle) {
			t.Errorf("expected metrics output to contain %q", needle)
		}
	}

	wantModCounts := []string{
		`mumbo_moderation_actions_total{action="kick"} 1`,
		`mumbo_moderation_actions_total{action="mute"} 1`,
		`mumbo_moderation_actions_total{action="unmute"} 1`,
		`mumbo_moderation_actions_total{action="deafen"} 1`,
		`mumbo_moderation_actions_total{action="undeafen"} 1`,
		`mumbo_moderation_actions_total{action="move"} 2`,
		`mumbo_moderation_actions_total{action="update_metadata"} 1`,
		`mumbo_moderation_actions_total{action="update_subscriptions"} 1`,
	}
	for _, want := range wantModCounts {
		if !strings.Contains(body, want) {
			t.Errorf("expected metrics output to contain %q\n--- body ---\n%s", want, body)
		}
	}
}
