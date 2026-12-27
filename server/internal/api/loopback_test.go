package api

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/livekit/protocol/auth"
	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/presence"
)

type recordingLoopbackRoomManager struct {
	fakeRoomManager
	mu      sync.Mutex
	rooms   []livekit.RoomSnapshot
	deleted []string
}

func (r *recordingLoopbackRoomManager) ListRooms(_ context.Context) ([]livekit.RoomSnapshot, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	out := make([]livekit.RoomSnapshot, len(r.rooms))
	copy(out, r.rooms)
	return out, nil
}

func (r *recordingLoopbackRoomManager) DeleteRoom(_ context.Context, roomName string) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.deleted = append(r.deleted, roomName)
	return nil
}

func (r *recordingLoopbackRoomManager) deletedRooms() []string {
	r.mu.Lock()
	defer r.mu.Unlock()
	out := make([]string, len(r.deleted))
	copy(out, r.deleted)
	return out
}

func decodeJWTPayloadMap(t *testing.T, rawJWT string) map[string]any {
	t.Helper()
	parts := strings.Split(rawJWT, ".")
	if len(parts) != 3 {
		t.Fatalf("expected 3 JWT segments, got %d", len(parts))
	}
	raw, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		t.Fatalf("decode JWT payload: %v", err)
	}
	var claims map[string]any
	if err := json.Unmarshal(raw, &claims); err != nil {
		t.Fatalf("unmarshal JWT claims: %v", err)
	}
	return claims
}

func newLoopbackTestHandler(t *testing.T, enabled bool, rateLimit int, nowFn func() time.Time) (http.Handler, *channel.Store, *presence.Tracker, *events.Log, *recordingLoopbackRoomManager, *bytes.Buffer) {
	t.Helper()
	store := channel.NewStore()
	tracker := presence.NewTracker()
	eventLog := events.NewLog(events.DefaultLogCapacity)
	rooms := &recordingLoopbackRoomManager{}
	var logBuf bytes.Buffer
	logger := slog.New(slog.NewTextHandler(&logBuf, &slog.HandlerOptions{Level: slog.LevelDebug}))

	cfg := config.Config{
		ListenAddr:            ":0",
		LiveKitURL:            "ws://127.0.0.1:7880",
		LiveKitAPIKey:         testAPIKey,
		LiveKitAPISecret:      testAPISecret,
		ServerName:            "Mumbo Loopback Test",
		ServerVersion:         "0.1.0",
		ProtocolVersion:       "1",
		TokenTTL:              2 * time.Hour,
		MCPEnabled:            true,
		MCPPath:               "/mcp",
		MCPAllowDebugTools:    true,
		MCPAllowAdminTools:    true,
		PublicStatsEnabled:    true,
		StatusExposeCounts:    true,
		ServerLoopbackEnabled: enabled,
		AdminEnabled:          true,
		AdminBootstrapToken:   "test-loopback-admin-token",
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
	})
	if err != nil {
		t.Fatalf("adminauth.NewService: %v", err)
	}

	h := NewHandlerWithOptions(
		cfg, store, minter, minter, logger,
		WithRoomManager(rooms),
		WithPresenceTracker(tracker),
		WithEventLog(eventLog),
		WithAdminService(adminSvc),
		WithLoopbackRateLimiter(rateLimit, nowFn),
	)
	return h, store, tracker, eventLog, rooms, &logBuf
}

func TestLoopbackDisabledFailClosedAndAdvertised(t *testing.T) {
	h, _, _, _, _, _ := newLoopbackTestHandler(t, false, 10, nil)

	for _, path := range []string{"/api/v1/server", "/api/v1/status"} {
		rec := doJSON(t, h, http.MethodGet, path, nil)
		if rec.Code != http.StatusOK {
			t.Fatalf("GET %s: want 200, got %d (%s)", path, rec.Code, rec.Body.String())
		}
		var payload map[string]any
		if err := json.Unmarshal(rec.Body.Bytes(), &payload); err != nil {
			t.Fatalf("decode %s: %v", path, err)
		}
		if payload["server_loopback_enabled"] != false {
			t.Fatalf("GET %s: expected server_loopback_enabled=false, got %v", path, payload["server_loopback_enabled"])
		}
	}

	rec := doJSON(t, h, http.MethodPost, "/api/v1/loopback/session", map[string]any{
		"identity": "alice",
	})
	if rec.Code != http.StatusForbidden {
		t.Fatalf("POST /api/v1/loopback/session when disabled: want 403, got %d (%s)", rec.Code, rec.Body.String())
	}
	var env errorEnvelope
	if err := json.Unmarshal(rec.Body.Bytes(), &env); err != nil {
		t.Fatalf("decode error envelope: %v", err)
	}
	if env.Error.Code != "loopback_disabled" {
		t.Fatalf("expected error code loopback_disabled, got %q", env.Error.Code)
	}

	// Idempotent DELETE still succeeds with 204 when disabled.
	delRec := doJSON(t, h, http.MethodDelete, "/api/v1/loopback/session/lb-missing", nil)
	if delRec.Code != http.StatusNoContent {
		t.Fatalf("DELETE when disabled: want 204, got %d", delRec.Code)
	}
}

func TestLoopbackSessionLifecycleGrantsProfileAndDelete(t *testing.T) {
	now := time.Date(2026, 12, 24, 21, 0, 0, 0, time.UTC)
	clock := newFakeClock(now)
	h, store, _, eventLog, rooms, logBuf := newLoopbackTestHandler(t, true, 10, clock.Now)

	hifi, err := store.Create(channel.CreateRequest{
		ParentID:     channel.RootChannelID,
		Name:         "Studio",
		AudioProfile: string(channel.AudioProfileMusicHiFi),
	})
	if err != nil {
		t.Fatalf("create hifi channel: %v", err)
	}

	// Capability advertised as true.
	for _, path := range []string{"/api/v1/server", "/api/v1/status"} {
		rec := doJSON(t, h, http.MethodGet, path, nil)
		if rec.Code != http.StatusOK {
			t.Fatalf("GET %s: want 200, got %d", path, rec.Code)
		}
		var payload map[string]any
		if err := json.Unmarshal(rec.Body.Bytes(), &payload); err != nil {
			t.Fatalf("decode %s: %v", path, err)
		}
		if payload["server_loopback_enabled"] != true {
			t.Fatalf("GET %s: expected server_loopback_enabled=true, got %v", path, payload["server_loopback_enabled"])
		}
	}

	// Create with valid channel_id -> resolves music_hifi profile.
	rec := doJSON(t, h, http.MethodPost, "/api/v1/loopback/session", map[string]any{
		"identity":     "alice",
		"display_name": "Alice",
		"channel_id":   hifi.ID,
	})
	if rec.Code != http.StatusCreated {
		t.Fatalf("POST /api/v1/loopback/session: want 201, got %d (%s)", rec.Code, rec.Body.String())
	}
	if rec.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("expected Cache-Control: no-store, got %q", rec.Header().Get("Cache-Control"))
	}

	var resp loopbackSessionResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &resp); err != nil {
		t.Fatalf("decode loopback session response: %v", err)
	}
	if resp.SessionID == "" || !livekit.IsLoopbackRoom(resp.RoomName) {
		t.Fatalf("unexpected session/room: session=%q room=%q", resp.SessionID, resp.RoomName)
	}
	if resp.URL != "ws://127.0.0.1:7880" {
		t.Fatalf("unexpected url: %q", resp.URL)
	}
	if resp.AudioProfile != channel.AudioProfileMusicHiFi {
		t.Fatalf("expected audio_profile music_hifi, got %q", resp.AudioProfile)
	}
	if resp.TokenTTLSeconds < 300 || resp.TokenTTLSeconds > 600 {
		t.Fatalf("expected token_ttl_seconds in [300, 600], got %d", resp.TokenTTLSeconds)
	}
	if resp.PublisherIdentity == "" || resp.SubscriberIdentity == "" || resp.PublisherIdentity == resp.SubscriberIdentity {
		t.Fatalf("invalid identities: pub=%q sub=%q", resp.PublisherIdentity, resp.SubscriberIdentity)
	}

	pubClaims := decodeJWTPayloadMap(t, resp.PublisherToken)
	pubVideo := pubClaims["video"].(map[string]any)
	if pubVideo["room"] != resp.RoomName || pubVideo["roomJoin"] != true ||
		pubVideo["canPublish"] != true || pubVideo["canSubscribe"] != false ||
		pubVideo["canPublishData"] != false || pubVideo["hidden"] != true {
		t.Fatalf("unexpected publisher video grant: %+v", pubVideo)
	}
	subClaims := decodeJWTPayloadMap(t, resp.SubscriberToken)
	subVideo := subClaims["video"].(map[string]any)
	if subVideo["room"] != resp.RoomName || subVideo["roomJoin"] != true ||
		subVideo["canPublish"] != false || subVideo["canSubscribe"] != true ||
		subVideo["canPublishData"] != false || subVideo["hidden"] != true {
		t.Fatalf("unexpected subscriber video grant: %+v", subVideo)
	}
	if pubClaims["sub"] != resp.PublisherIdentity || subClaims["sub"] != resp.SubscriberIdentity {
		t.Fatalf("JWT subjects mismatch: pub=%v/%s sub=%v/%s", pubClaims["sub"], resp.PublisherIdentity, subClaims["sub"], resp.SubscriberIdentity)
	}

	// Default audio_profile when channel_id is omitted or nonexistent.
	for _, cid := range []string{"", "nonexistent-channel"} {
		body := map[string]any{"identity": "bob"}
		if cid != "" {
			body["channel_id"] = cid
		}
		r2 := doJSON(t, h, http.MethodPost, "/api/v1/loopback/session", body)
		if r2.Code != http.StatusCreated {
			t.Fatalf("channel_id=%q: want 201, got %d (%s)", cid, r2.Code, r2.Body.String())
		}
		var resp2 loopbackSessionResponse
		if err := json.Unmarshal(r2.Body.Bytes(), &resp2); err != nil {
			t.Fatalf("decode resp2: %v", err)
		}
		if resp2.AudioProfile != channel.AudioProfileVoice {
			t.Fatalf("channel_id=%q: expected voice default, got %q", cid, resp2.AudioProfile)
		}
	}

	// First DELETE removes the ephemeral LiveKit room and returns 204.
	del1 := doJSON(t, h, http.MethodDelete, "/api/v1/loopback/session/"+resp.SessionID, nil)
	if del1.Code != http.StatusNoContent {
		t.Fatalf("first DELETE: want 204, got %d", del1.Code)
	}
	deleted := rooms.deletedRooms()
	if len(deleted) != 1 || deleted[0] != resp.RoomName {
		t.Fatalf("expected DeleteRoom(%q), got %v", resp.RoomName, deleted)
	}

	// Repeated DELETE is idempotent and does not call DeleteRoom again.
	del2 := doJSON(t, h, http.MethodDelete, "/api/v1/loopback/session/"+resp.SessionID, nil)
	if del2.Code != http.StatusNoContent {
		t.Fatalf("second DELETE: want 204, got %d", del2.Code)
	}
	if len(rooms.deletedRooms()) != 1 {
		t.Fatalf("expected no duplicate DeleteRoom call, got %v", rooms.deletedRooms())
	}

	// Expired session DELETE returns 204 cleanly.
	r3 := doJSON(t, h, http.MethodPost, "/api/v1/loopback/session", map[string]any{"identity": "carol"})
	var resp3 loopbackSessionResponse
	_ = json.Unmarshal(r3.Body.Bytes(), &resp3)
	clock.Advance(10 * time.Minute)
	del3 := doJSON(t, h, http.MethodDelete, "/api/v1/loopback/session/"+resp3.SessionID, nil)
	if del3.Code != http.StatusNoContent {
		t.Fatalf("expired DELETE: want 204, got %d", del3.Code)
	}

	// Verify event ring buffer and logs never contain raw tokens, secret, or mumbo-loopback-.
	eventsRaw, err := json.Marshal(eventLog.List("", 100))
	if err != nil {
		t.Fatalf("marshal events: %v", err)
	}
	combined := string(eventsRaw) + "\n" + logBuf.String()
	for _, secret := range []string{resp.PublisherToken, resp.SubscriberToken, testAPISecret, livekit.LoopbackRoomPrefix, resp.RoomName} {
		if strings.Contains(combined, secret) {
			t.Fatalf("redaction breach: found %q in events/logs:\n%s", secret, combined)
		}
	}
}

func TestLoopbackRateLimitByIPAndIdentity(t *testing.T) {
	clock := newFakeClock(time.Date(2026, 12, 24, 21, 0, 0, 0, time.UTC))
	h, _, _, _, _, _ := newLoopbackTestHandler(t, true, 2, clock.Now)

	// Per-identity limit across distinct client IPs.
	for i, ip := range []string{"198.51.100.1:1001", "198.51.100.2:1002"} {
		body, _ := json.Marshal(map[string]any{"identity": "alice"})
		req := httptest.NewRequest(http.MethodPost, "/api/v1/loopback/session", bytes.NewReader(body))
		req.Header.Set("Content-Type", "application/json")
		req.RemoteAddr = ip
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		if rec.Code != http.StatusCreated {
			t.Fatalf("req %d: want 201, got %d (%s)", i, rec.Code, rec.Body.String())
		}
	}
	body, _ := json.Marshal(map[string]any{"identity": "ALICE"})
	req := httptest.NewRequest(http.MethodPost, "/api/v1/loopback/session", bytes.NewReader(body))
	req.Header.Set("Content-Type", "application/json")
	req.RemoteAddr = "198.51.100.3:1003"
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusTooManyRequests {
		t.Fatalf("third identity req: want 429, got %d (%s)", rec.Code, rec.Body.String())
	}
	if rec.Header().Get("Retry-After") == "" {
		t.Fatal("expected Retry-After header on 429")
	}

	// Per-IP limit across distinct identities.
	for i, id := range []string{"u1", "u2"} {
		b, _ := json.Marshal(map[string]any{"identity": id})
		r := httptest.NewRequest(http.MethodPost, "/api/v1/loopback/session", bytes.NewReader(b))
		r.Header.Set("Content-Type", "application/json")
		r.RemoteAddr = "203.0.113.55:2000"
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		if w.Code != http.StatusCreated {
			t.Fatalf("ip req %d: want 201, got %d (%s)", i, w.Code, w.Body.String())
		}
	}
	b3, _ := json.Marshal(map[string]any{"identity": "u3"})
	r3 := httptest.NewRequest(http.MethodPost, "/api/v1/loopback/session", bytes.NewReader(b3))
	r3.Header.Set("Content-Type", "application/json")
	r3.RemoteAddr = "203.0.113.55:2000"
	w3 := httptest.NewRecorder()
	h.ServeHTTP(w3, r3)
	if w3.Code != http.StatusTooManyRequests {
		t.Fatalf("third IP req: want 429, got %d (%s)", w3.Code, w3.Body.String())
	}
}

func TestLoopbackPrivacyFilteringAcrossHTTPAdminSSEAndMCP(t *testing.T) {
	h, _, tracker, eventLog, rooms, logBuf := newLoopbackTestHandler(t, true, 10, nil)
	loopbackRoom := livekit.LoopbackRoomPrefix + "deadbeef0123"
	rooms.rooms = []livekit.RoomSnapshot{
		{Name: "mumbo-root", NumParticipants: 1},
		{Name: loopbackRoom, NumParticipants: 2},
	}

	// Subscribe to SSE before emitting webhooks.
	sseHub := NewPublicEventHub(16)
	tracker.AddChangeListener(sseHub.PublishPresenceChange)
	_, _, sub := sseHub.subscribeWithReplay(0, 16, nil)
	defer sub.close()

	// Normal participant + loopback webhook events.
	tracker.HandleWebhookEvent(presence.WebhookEvent{
		Event:       "participant_joined",
		Room:        presence.WebhookRoom{Name: "mumbo-root"},
		Participant: presence.WebhookParticipant{Identity: "alice", Name: "Alice"},
	}, func(rn string) string {
		if rn == "mumbo-root" {
			return channel.RootChannelID
		}
		return ""
	})
	tracker.HandleWebhookEvent(presence.WebhookEvent{
		Event:       "participant_joined",
		Room:        presence.WebhookRoom{Name: loopbackRoom},
		Participant: presence.WebhookParticipant{Identity: "ghost-pub", Name: "Ghost"},
	}, nil)

	// Send signed loopback webhook via HTTP endpoint too.
	whBody := []byte(`{"event":"participant_joined","room":{"name":"` + loopbackRoom + `"},"participant":{"identity":"ghost-sub","name":"Ghost Sub"}}`)
	whToken, err := auth.NewAccessToken(testAPIKey, testAPISecret).SetValidFor(time.Minute).ToJWT()
	if err != nil {
		t.Fatalf("sign webhook token: %v", err)
	}
	whReq := httptest.NewRequest(http.MethodPost, "/api/v1/webhooks/livekit", bytes.NewReader(whBody))
	whReq.Header.Set("Authorization", "Bearer "+whToken)
	whReq.Header.Set("Content-Type", "application/json")
	whRec := httptest.NewRecorder()
	h.ServeHTTP(whRec, whReq)
	if whRec.Code != http.StatusOK {
		t.Fatalf("POST webhook: want 200, got %d (%s)", whRec.Code, whRec.Body.String())
	}

	// SSE must have received only mumbo-root event.
	select {
	case ev := <-sub.events:
		if ev.RoomName != "mumbo-root" {
			t.Fatalf("unexpected SSE room: %q", ev.RoomName)
		}
		if ev.Participants != nil && len(*ev.Participants) != 1 {
			t.Fatalf("unexpected SSE participants: %+v", *ev.Participants)
		}
	case <-time.After(time.Second):
		t.Fatal("expected presence_updated SSE event for mumbo-root")
	}
	select {
	case ev := <-sub.events:
		t.Fatalf("expected no SSE event for loopback room, got %+v", ev)
	case <-time.After(50 * time.Millisecond):
	}

	// GET /api/v1/channels, /api/v1/presence, /api/v1/status exclude loopback room.
	for _, path := range []string{"/api/v1/channels", "/api/v1/presence", "/api/v1/status"} {
		rec := doJSON(t, h, http.MethodGet, path, nil)
		if rec.Code != http.StatusOK {
			t.Fatalf("GET %s: want 200, got %d", path, rec.Code)
		}
		if strings.Contains(rec.Body.String(), livekit.LoopbackRoomPrefix) || strings.Contains(rec.Body.String(), "ghost-") {
			t.Fatalf("GET %s leaked loopback room: %s", path, rec.Body.String())
		}
	}
	statusRec := doJSON(t, h, http.MethodGet, "/api/v1/status", nil)
	var statusPayload map[string]any
	_ = json.Unmarshal(statusRec.Body.Bytes(), &statusPayload)
	if statusPayload["active_users"] != float64(1) {
		t.Fatalf("expected active_users=1, got %v", statusPayload["active_users"])
	}

	// Admin room list & participants must exclude loopback rooms.
	adminReq := httptest.NewRequest(http.MethodGet, "/api/v1/admin/rooms", nil)
	adminReq.AddCookie(&http.Cookie{Name: adminauth.SessionCookieName, Value: "admin-sess"})
	adminRec := httptest.NewRecorder()
	h.ServeHTTP(adminRec, adminReq)
	if adminRec.Code != http.StatusOK {
		t.Fatalf("GET /api/v1/admin/rooms: want 200, got %d (%s)", adminRec.Code, adminRec.Body.String())
	}
	if strings.Contains(adminRec.Body.String(), livekit.LoopbackRoomPrefix) {
		t.Fatalf("GET /api/v1/admin/rooms leaked loopback room: %s", adminRec.Body.String())
	}

	adminPartReq := httptest.NewRequest(http.MethodGet, "/api/v1/admin/rooms/"+loopbackRoom+"/participants", nil)
	adminPartReq.AddCookie(&http.Cookie{Name: adminauth.SessionCookieName, Value: "admin-sess"})
	adminPartRec := httptest.NewRecorder()
	h.ServeHTTP(adminPartRec, adminPartReq)
	if adminPartRec.Code != http.StatusNotFound {
		t.Fatalf("GET loopback participants: want 404, got %d (%s)", adminPartRec.Code, adminPartRec.Body.String())
	}

	// MCP tools and resources must exclude loopback rooms and tokens.
	for _, rpc := range []string{
		`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_presence","arguments":{}}}`,
		`{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_rooms","arguments":{}}}`,
		`{"jsonrpc":"2.0","id":3,"method":"resources/read","params":{"uri":"mumbo://server/presence"}}`,
		`{"jsonrpc":"2.0","id":4,"method":"resources/read","params":{"uri":"mumbo://server/events"}}`,
	} {
		rec := doJSON(t, h, http.MethodPost, "/mcp", json.RawMessage(rpc))
		if rec.Code != http.StatusOK {
			t.Fatalf("POST /mcp (%s): want 200, got %d (%s)", rpc, rec.Code, rec.Body.String())
		}
		if strings.Contains(rec.Body.String(), livekit.LoopbackRoomPrefix) || strings.Contains(rec.Body.String(), "ghost-") {
			t.Fatalf("MCP response leaked loopback room: %s", rec.Body.String())
		}
	}

	// Events & logs must not leak loopback room name.
	evBytes, _ := json.Marshal(eventLog.List("", 100))
	if strings.Contains(string(evBytes), livekit.LoopbackRoomPrefix) || strings.Contains(logBuf.String(), livekit.LoopbackRoomPrefix) {
		t.Fatalf("events/logs leaked loopback room:\nevents=%s\nlogs=%s", string(evBytes), logBuf.String())
	}
}
