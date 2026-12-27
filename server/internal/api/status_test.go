package api

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/policy"
	"github.com/mumbo-org/mumbo/server/internal/presence"
)

type mockParticipantInspectorRoomManager struct {
	mockModerationRoomManager
	stats map[string]*livekit.ParticipantStatsSnapshot
	err   error
}

func (m *mockParticipantInspectorRoomManager) GetParticipant(_ context.Context, roomName, identity string) (*livekit.ParticipantStatsSnapshot, error) {
	if m.err != nil {
		return nil, m.err
	}
	snap, ok := m.stats[roomName+"/"+identity]
	if !ok {
		return nil, livekit.ErrParticipantNotFound
	}
	cp := *snap
	cp.Tracks = append([]livekit.TrackStatsSnapshot(nil), snap.Tracks...)
	return &cp, nil
}

func TestPublicStatusProbeBehaviorAndRateLimit(t *testing.T) {
	store := channel.NewStore()
	if _, err := store.Create(channel.CreateRequest{
		ParentID: channel.RootChannelID,
		Name:     "Lounge",
		MaxUsers: 10,
	}); err != nil {
		t.Fatalf("create lounge: %v", err)
	}
	tracker := presence.NewTracker()
	tracker.ApplyWebhookEvent("participant_joined", "mumbo-root", "alice", "Alice")
	pol := policy.NewMemoryStore()

	cfg := config.Config{
		ListenAddr:            ":0",
		LiveKitURL:            "ws://127.0.0.1:7880",
		LiveKitAPIKey:         testAPIKey,
		LiveKitAPISecret:      testAPISecret,
		ServerName:            "Mumbo Status Test",
		ServerVersion:         "0.2.0",
		ProtocolVersion:       "1",
		TokenTTL:              time.Hour,
		PublicStatsEnabled:    true,
		StatusExposeCounts:    true,
		StatusRateLimitPerMin: 2,
	}
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}

	now := time.Date(2026, 12, 24, 19, 30, 0, 0, time.UTC)
	h := NewHandlerWithOptions(
		cfg, store, minter, minter, nil,
		WithPresenceTracker(tracker),
		WithPolicyStore(pol),
		WithStatusRateLimiter(2, func() time.Time { return now }),
	)

	// 1. Public stats enabled -> includes active_users and zero sensitive fields.
	req := httptest.NewRequest(http.MethodGet, "/api/v1/status", nil)
	req.RemoteAddr = "203.0.113.10:5555"
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("GET /api/v1/status: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}
	if rec.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("expected Cache-Control: no-store, got %q", rec.Header().Get("Cache-Control"))
	}
	body := rec.Body.String()
	for _, forbidden := range []string{testAPISecret, testAPIKey, "alice", "livekit_url", "203.0.113.10", "127.0.0.1"} {
		if strings.Contains(body, forbidden) {
			t.Fatalf("status response leaked sensitive value %q: %s", forbidden, body)
		}
	}
	var payload map[string]any
	if err := json.Unmarshal(rec.Body.Bytes(), &payload); err != nil {
		t.Fatalf("decode status json: %v", err)
	}
	if payload["status"] != "ok" || payload["version"] != "0.2.0" {
		t.Fatalf("unexpected status payload: %+v", payload)
	}
	if payload["channel_count"] != float64(2) || payload["active_users"] != float64(1) || payload["max_users"] != float64(0) || payload["allow_anonymous"] != true {
		t.Fatalf("unexpected counts/flags in status payload: %+v", payload)
	}
	if _, err := time.Parse(time.RFC3339, payload["server_time"].(string)); err != nil {
		t.Fatalf("invalid server_time: %v", err)
	}

	// 2. Allowlist enforce -> allow_anonymous=false.
	if _, err := pol.SetAllowlistMode(context.Background(), policy.SetAllowlistModeInput{Mode: policy.AllowlistModeEnforce}); err != nil {
		t.Fatalf("SetAllowlistMode: %v", err)
	}
	req2 := httptest.NewRequest(http.MethodGet, "/api/v1/status", nil)
	req2.RemoteAddr = "203.0.113.10:5556"
	rec2 := httptest.NewRecorder()
	h.ServeHTTP(rec2, req2)
	if rec2.Code != http.StatusOK {
		t.Fatalf("second GET /api/v1/status: want 200, got %d", rec2.Code)
	}
	var payload2 map[string]any
	_ = json.Unmarshal(rec2.Body.Bytes(), &payload2)
	if payload2["allow_anonymous"] != false {
		t.Fatalf("expected allow_anonymous=false under enforce mode, got %+v", payload2)
	}

	// 3. Third request within window hits rate limit -> 429 with Retry-After.
	req3 := httptest.NewRequest(http.MethodGet, "/api/v1/status", nil)
	req3.RemoteAddr = "203.0.113.10:5557"
	rec3 := httptest.NewRecorder()
	h.ServeHTTP(rec3, req3)
	if rec3.Code != http.StatusTooManyRequests {
		t.Fatalf("third GET /api/v1/status: want 429, got %d", rec3.Code)
	}
	if rec3.Header().Get("Retry-After") == "" {
		t.Fatal("expected Retry-After header on 429")
	}
	if rec3.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("expected Cache-Control: no-store on 429, got %q", rec3.Header().Get("Cache-Control"))
	}

	// 4. Disabled public stats omits active_users entirely and aggregates bounded max_users.
	boundedStore := channel.NewStore()
	root, _ := boundedStore.Get(channel.RootChannelID)
	boundedStore.Update(root.ID, channel.UpdateRequest{MaxUsers: ptrInt(5)})
	_, _ = boundedStore.Create(channel.CreateRequest{ParentID: channel.RootChannelID, Name: "A", MaxUsers: 12})
	cfgHidden := cfg
	cfgHidden.PublicStatsEnabled = false
	cfgHidden.StatusExposeCounts = true
	cfgHidden.StatusRateLimitPerMin = 0
	hHidden := NewHandlerWithOptions(cfgHidden, boundedStore, minter, minter, nil, WithPresenceTracker(tracker))
	recHidden := httptest.NewRecorder()
	hHidden.ServeHTTP(recHidden, httptest.NewRequest(http.MethodGet, "/api/v1/status", nil))
	if recHidden.Code != http.StatusOK {
		t.Fatalf("hidden GET /api/v1/status: want 200, got %d", recHidden.Code)
	}
	var hiddenPayload map[string]any
	_ = json.Unmarshal(recHidden.Body.Bytes(), &hiddenPayload)
	if _, exists := hiddenPayload["active_users"]; exists {
		t.Fatalf("expected active_users to be omitted when MUMBO_PUBLIC_STATS_ENABLED=false, got %+v", hiddenPayload)
	}
	if hiddenPayload["max_users"] != float64(17) {
		t.Fatalf("expected aggregated max_users=17, got %+v", hiddenPayload)
	}

	// 5. MUMBO_STATUS_EXPOSE_COUNTS=false omits both active_users and max_users even when PublicStatsEnabled=true.
	cfgNoCounts := cfg
	cfgNoCounts.PublicStatsEnabled = true
	cfgNoCounts.StatusExposeCounts = false
	cfgNoCounts.StatusRateLimitPerMin = 0
	hNoCounts := NewHandlerWithOptions(cfgNoCounts, boundedStore, minter, minter, nil, WithPresenceTracker(tracker))
	recNoCounts := httptest.NewRecorder()
	hNoCounts.ServeHTTP(recNoCounts, httptest.NewRequest(http.MethodGet, "/api/v1/status", nil))
	if recNoCounts.Code != http.StatusOK {
		t.Fatalf("no-counts GET /api/v1/status: want 200, got %d", recNoCounts.Code)
	}
	var noCountsPayload map[string]any
	if err := json.Unmarshal(recNoCounts.Body.Bytes(), &noCountsPayload); err != nil {
		t.Fatalf("decode no-counts json: %v", err)
	}
	if _, exists := noCountsPayload["active_users"]; exists {
		t.Fatalf("expected active_users to be omitted when MUMBO_STATUS_EXPOSE_COUNTS=false, got %+v", noCountsPayload)
	}
	if _, exists := noCountsPayload["max_users"]; exists {
		t.Fatalf("expected max_users to be omitted when MUMBO_STATUS_EXPOSE_COUNTS=false, got %+v", noCountsPayload)
	}
	if noCountsPayload["channel_count"] != float64(2) {
		t.Fatalf("expected channel_count=2 when counts hidden, got %+v", noCountsPayload)
	}
}

func TestAdminParticipantStatsRBACAndRedaction(t *testing.T) {
	store := channel.NewStore()
	cfg := config.Config{
		ListenAddr:          ":0",
		LiveKitURL:          "ws://127.0.0.1:7880",
		LiveKitAPIKey:       testAPIKey,
		LiveKitAPISecret:    testAPISecret,
		ServerName:          "Mumbo Stats Test",
		ServerVersion:       "0.1.0",
		ProtocolVersion:     "1",
		TokenTTL:            time.Hour,
		AdminEnabled:        true,
		AdminBootstrapToken: "test-bootstrap-token-218",
	}
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	sessStore := &roleSessionStore{sessions: map[string]adminauth.Session{
		"viewer-sess": {ID: "viewer-sess", Subject: "viewer-op", Role: adminauth.RoleViewer, AuthMethod: adminauth.AuthMethodSession, ExpiresAt: time.Now().Add(time.Hour)},
		"mod-sess":    {ID: "mod-sess", Subject: "mod-op", Role: adminauth.RoleModerator, AuthMethod: adminauth.AuthMethodSession, ExpiresAt: time.Now().Add(time.Hour)},
		"admin-sess":  {ID: "admin-sess", Subject: "admin-op", Role: adminauth.RoleAdmin, AuthMethod: adminauth.AuthMethodSession, ExpiresAt: time.Now().Add(time.Hour)},
	}}
	adminSvc, err := adminauth.NewService(adminauth.Options{
		BootstrapToken: cfg.AdminBootstrapToken,
		Store:          sessStore,
		CookiePath:     adminauth.SharedCookiePath,
	})
	if err != nil {
		t.Fatalf("adminauth.NewService: %v", err)
	}

	rooms := &mockParticipantInspectorRoomManager{
		stats: map[string]*livekit.ParticipantStatsSnapshot{
			"mumbo-root/alice": {
				Identity:    "alice",
				Name:        "Alice",
				SID:         "PA_alice",
				RoomName:    "mumbo-root",
				State:       "active",
				JoinedAt:    time.Date(2026, 12, 24, 19, 0, 0, 0, time.UTC),
				IsPublisher: true,
				Region:      "ap-northeast-1",
				Permission: livekit.ParticipantStatsPermission{
					CanPublish:     true,
					CanSubscribe:   true,
					CanPublishData: true,
				},
				Tracks: []livekit.TrackStatsSnapshot{
					{
						SID:       "TR_mic_1",
						Type:      "audio",
						Source:    "microphone",
						MimeType:  "audio/opus",
						Muted:     false,
						Simulcast: false,
					},
				},
			},
		},
	}

	var logBuf bytes.Buffer
	logger := slog.New(slog.NewTextHandler(&logBuf, nil))
	h := NewHandlerWithOptions(
		cfg, store, minter, minter, logger,
		WithAdminService(adminSvc),
		WithRoomManager(rooms),
	)

	const path = "/api/v1/admin/rooms/mumbo-root/participants/alice/stats"

	// Unauthenticated -> 401
	if rec := doAdminRequest(t, h, http.MethodGet, path, "", "", nil); rec.Code != http.StatusUnauthorized {
		t.Fatalf("unauthenticated: want 401, got %d", rec.Code)
	}
	// Viewer -> 403
	if rec := doAdminRequest(t, h, http.MethodGet, path, "viewer-sess", "", nil); rec.Code != http.StatusForbidden {
		t.Fatalf("viewer: want 403, got %d", rec.Code)
	}
	// Moderator -> 200 without region
	modRec := doAdminRequest(t, h, http.MethodGet, path, "mod-sess", "", nil)
	if modRec.Code != http.StatusOK {
		t.Fatalf("moderator: want 200, got %d (%s)", modRec.Code, modRec.Body.String())
	}
	if strings.Contains(modRec.Body.String(), "ap-northeast-1") {
		t.Fatalf("moderator response must hide region: %s", modRec.Body.String())
	}
	var modStats livekit.ParticipantStatsSnapshot
	if err := json.Unmarshal(modRec.Body.Bytes(), &modStats); err != nil {
		t.Fatalf("decode mod stats: %v", err)
	}
	if modStats.SID != "PA_alice" || len(modStats.Tracks) != 1 || modStats.Tracks[0].Source != "microphone" {
		t.Fatalf("unexpected moderator stats payload: %+v", modStats)
	}

	// Admin -> 200 with region
	adminRec := doAdminRequest(t, h, http.MethodGet, path, "admin-sess", "", nil)
	if adminRec.Code != http.StatusOK {
		t.Fatalf("admin: want 200, got %d (%s)", adminRec.Code, adminRec.Body.String())
	}
	var adminStats livekit.ParticipantStatsSnapshot
	if err := json.Unmarshal(adminRec.Body.Bytes(), &adminStats); err != nil {
		t.Fatalf("decode admin stats: %v", err)
	}
	if adminStats.Region != "ap-northeast-1" {
		t.Fatalf("expected admin region ap-northeast-1, got %+v", adminStats)
	}

	// Missing participant / room -> 404
	if rec := doAdminRequest(t, h, http.MethodGet, "/api/v1/admin/rooms/mumbo-root/participants/missing/stats", "admin-sess", "", nil); rec.Code != http.StatusNotFound {
		t.Fatalf("missing participant: want 404, got %d", rec.Code)
	}
	rooms.err = livekit.ErrRoomNotFound
	if rec := doAdminRequest(t, h, http.MethodGet, path, "admin-sess", "", nil); rec.Code != http.StatusNotFound {
		t.Fatalf("missing room: want 404, got %d", rec.Code)
	}
	rooms.err = errors.New("sfu timeout")
	if rec := doAdminRequest(t, h, http.MethodGet, path, "admin-sess", "", nil); rec.Code != http.StatusBadGateway {
		t.Fatalf("sfu error: want 502, got %d", rec.Code)
	}

	// Ensure logs never record region or secrets.
	logs := logBuf.String()
	for _, sensitive := range []string{"ap-northeast-1", testAPISecret, "test-bootstrap-token-218"} {
		if strings.Contains(logs, sensitive) {
			t.Fatalf("logs leaked sensitive value %q: %s", sensitive, logs)
		}
	}
}

func ptrInt(v int) *int { return &v }
