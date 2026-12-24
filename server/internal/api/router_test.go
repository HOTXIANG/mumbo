package api

import (
	"bytes"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/livekit/protocol/auth"

	"github.com/HOTXIANG/mumbo/server/internal/channel"
	"github.com/HOTXIANG/mumbo/server/internal/config"
	"github.com/HOTXIANG/mumbo/server/internal/livekit"
)

const (
	testAPIKey    = "devkey"
	testAPISecret = "super-secret-dev-key-at-least-32-bytes"
)

func newTestHandler(t *testing.T) http.Handler {
	t.Helper()
	cfg := config.Config{
		ListenAddr:         ":0",
		LiveKitURL:         "ws://localhost:7880",
		LiveKitAPIKey:      testAPIKey,
		LiveKitAPISecret:   testAPISecret,
		ServerName:         "Mumbo Test",
		ServerVersion:      "0.1.0",
		ProtocolVersion:    "1",
		TokenTTL:           time.Hour,
		ShutdownTimeout:    5 * time.Second,
		MCPEnabled:         true,
		MCPPath:            "/mcp",
		MCPAllowDebugTools: true,
	}
	store := channel.NewStore()
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	return NewHandler(cfg, store, minter, minter, nil)
}

func doJSON(t *testing.T, h http.Handler, method, path string, body any) *httptest.ResponseRecorder {
	t.Helper()
	var reader *bytes.Reader
	if body != nil {
		raw, err := json.Marshal(body)
		if err != nil {
			t.Fatalf("marshal body: %v", err)
		}
		reader = bytes.NewReader(raw)
	} else {
		reader = bytes.NewReader(nil)
	}
	req := httptest.NewRequest(method, path, reader)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	return rec
}

func TestHealthAndServerInfo(t *testing.T) {
	h := newTestHandler(t)

	rec := doJSON(t, h, http.MethodGet, "/healthz", nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("GET /healthz: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}
	var health healthResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &health); err != nil {
		t.Fatalf("decode health: %v", err)
	}
	if health.Status != "ok" {
		t.Fatalf("expected status ok, got %q", health.Status)
	}

	rec = doJSON(t, h, http.MethodGet, "/api/v1/server", nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("GET /api/v1/server: want 200, got %d", rec.Code)
	}
	var info serverInfoResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &info); err != nil {
		t.Fatalf("decode server info: %v", err)
	}
	if info.Name != "Mumbo Test" || info.RootChannelID != "root" || info.ChannelCount != 1 {
		t.Fatalf("unexpected server info: %+v", info)
	}
	if info.LiveKitURL != "ws://localhost:7880" || info.ProtocolVersion != "1" {
		t.Fatalf("unexpected server info metadata: %+v", info)
	}
	if info.MCPEndpoint != "/mcp" {
		t.Fatalf("expected mcp_endpoint /mcp, got %q", info.MCPEndpoint)
	}
}

func TestChannelLifecycle(t *testing.T) {
	h := newTestHandler(t)

	// Root exists initially.
	rec := doJSON(t, h, http.MethodGet, "/api/v1/channels", nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("GET /api/v1/channels: want 200, got %d", rec.Code)
	}
	var list channelListResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &list); err != nil {
		t.Fatalf("decode channels: %v", err)
	}
	if len(list.Channels) != 1 || list.Channels[0].ID != "root" {
		t.Fatalf("unexpected initial channels: %+v", list.Channels)
	}

	// Create parent channel.
	rec = doJSON(t, h, http.MethodPost, "/api/v1/channels", map[string]any{
		"parent_id":   "root",
		"name":        "General",
		"description": "Main chat",
		"position":    1,
		"max_users":   16,
	})
	if rec.Code != http.StatusCreated {
		t.Fatalf("POST /api/v1/channels: want 201, got %d (%s)", rec.Code, rec.Body.String())
	}
	var general channel.Channel
	if err := json.Unmarshal(rec.Body.Bytes(), &general); err != nil {
		t.Fatalf("decode created channel: %v", err)
	}
	if general.Name != "General" || general.MaxUsers != 16 || general.RoomName() == "" {
		t.Fatalf("unexpected created channel: %+v", general)
	}

	// Duplicate sibling rejected with 409.
	rec = doJSON(t, h, http.MethodPost, "/api/v1/channels", map[string]any{
		"parent_id": "root",
		"name":      "general",
	})
	if rec.Code != http.StatusConflict {
		t.Fatalf("duplicate channel: want 409, got %d", rec.Code)
	}

	// Missing parent rejected with 404.
	rec = doJSON(t, h, http.MethodPost, "/api/v1/channels", map[string]any{
		"parent_id": "does-not-exist",
		"name":      "Orphan",
	})
	if rec.Code != http.StatusNotFound {
		t.Fatalf("missing parent: want 404, got %d", rec.Code)
	}

	// Unknown JSON field rejected with 400.
	rec = doJSON(t, h, http.MethodPost, "/api/v1/channels", map[string]any{
		"name":    "Bad",
		"unknown": true,
	})
	if rec.Code != http.StatusBadRequest {
		t.Fatalf("unknown field: want 400, got %d", rec.Code)
	}

	// Create child under general.
	rec = doJSON(t, h, http.MethodPost, "/api/v1/channels", map[string]any{
		"parent_id": general.ID,
		"name":      "Voice Lab",
	})
	if rec.Code != http.StatusCreated {
		t.Fatalf("create child: want 201, got %d (%s)", rec.Code, rec.Body.String())
	}
	var child channel.Channel
	if err := json.Unmarshal(rec.Body.Bytes(), &child); err != nil {
		t.Fatalf("decode child: %v", err)
	}

	// Delete root rejected with 400.
	rec = doJSON(t, h, http.MethodDelete, "/api/v1/channels/root", nil)
	if rec.Code != http.StatusBadRequest {
		t.Fatalf("delete root: want 400, got %d", rec.Code)
	}

	// Delete general with child rejected with 409.
	rec = doJSON(t, h, http.MethodDelete, "/api/v1/channels/"+general.ID, nil)
	if rec.Code != http.StatusConflict {
		t.Fatalf("delete parent with child: want 409, got %d", rec.Code)
	}

	// Delete child then parent succeeds.
	rec = doJSON(t, h, http.MethodDelete, "/api/v1/channels/"+child.ID, nil)
	if rec.Code != http.StatusNoContent {
		t.Fatalf("delete child: want 204, got %d", rec.Code)
	}
	rec = doJSON(t, h, http.MethodDelete, "/api/v1/channels/"+general.ID, nil)
	if rec.Code != http.StatusNoContent {
		t.Fatalf("delete general: want 204, got %d", rec.Code)
	}
	rec = doJSON(t, h, http.MethodDelete, "/api/v1/channels/"+general.ID, nil)
	if rec.Code != http.StatusNotFound {
		t.Fatalf("delete missing: want 404, got %d", rec.Code)
	}
}

func TestCreateToken(t *testing.T) {
	h := newTestHandler(t)

	rec := doJSON(t, h, http.MethodPost, "/api/v1/channels/missing/token", map[string]any{
		"identity": "alice",
	})
	if rec.Code != http.StatusNotFound {
		t.Fatalf("missing channel token: want 404, got %d", rec.Code)
	}

	rec = doJSON(t, h, http.MethodPost, "/api/v1/channels/root/token", map[string]any{
		"identity": "   ",
	})
	if rec.Code != http.StatusBadRequest {
		t.Fatalf("blank identity: want 400, got %d", rec.Code)
	}

	rec = doJSON(t, h, http.MethodPost, "/api/v1/channels/root/token", map[string]any{
		"identity":     "alice",
		"display_name": "Alice",
		"metadata":     "desktop",
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("POST /token: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}

	var resp joinTokenResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &resp); err != nil {
		t.Fatalf("decode token response: %v", err)
	}
	if resp.ChannelID != "root" || resp.RoomName != "mumbo-root" || resp.URL != "ws://localhost:7880" {
		t.Fatalf("unexpected token response: %+v", resp)
	}

	verifier, err := auth.ParseAPIToken(resp.Token)
	if err != nil {
		t.Fatalf("ParseAPIToken: %v", err)
	}
	_, claims, err := verifier.Verify(testAPISecret)
	if err != nil {
		t.Fatalf("Verify: %v", err)
	}
	if claims.Identity != "alice" || claims.Name != "Alice" || claims.Video == nil || claims.Video.Room != "mumbo-root" || !claims.Video.RoomJoin {
		t.Fatalf("unexpected claims: %+v", claims)
	}
}

func TestLiveKitWebhook(t *testing.T) {
	h := newTestHandler(t)
	body := []byte(`{"event":"room_started","room":{"name":"mumbo-root"}}`)

	// Missing auth header -> 401.
	req := httptest.NewRequest(http.MethodPost, "/api/v1/webhooks/livekit", bytes.NewReader(body))
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("missing auth: want 401, got %d", rec.Code)
	}

	// Signed webhook -> 200.
	sum := sha256.Sum256(body)
	digest := base64.StdEncoding.EncodeToString(sum[:])
	token, err := auth.NewAccessToken(testAPIKey, testAPISecret).
		SetValidFor(5 * time.Minute).
		SetSha256(digest).
		ToJWT()
	if err != nil {
		t.Fatalf("sign webhook token: %v", err)
	}

	req = httptest.NewRequest(http.MethodPost, "/api/v1/webhooks/livekit", bytes.NewReader(body))
	req.Header.Set("Authorization", token)
	req.Header.Set("Content-Type", "application/webhook+json")
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("signed webhook: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}

	// Tampered body -> 401.
	req = httptest.NewRequest(http.MethodPost, "/api/v1/webhooks/livekit", bytes.NewReader([]byte(`{"event":"bad"}`)))
	req.Header.Set("Authorization", token)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("tampered webhook: want 401, got %d", rec.Code)
	}
}

func TestMCPEndpointAndWebhookPresenceIntegration(t *testing.T) {
	h := newTestHandler(t)

	// Initialize over HTTP /mcp.
	initBody := []byte(`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"router-test","version":"1.0"}}}`)
	req := httptest.NewRequest(http.MethodPost, "/mcp", bytes.NewReader(initBody))
	req.Header.Set("Content-Type", "application/json")
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("POST /mcp initialize: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}
	if rec.Header().Get("Mcp-Session-Id") == "" {
		t.Fatalf("expected Mcp-Session-Id response header")
	}

	// Send signed participant_joined webhook and inspect it via MCP list_presence.
	whBody := []byte(`{"event":"participant_joined","room":{"name":"mumbo-root"},"participant":{"identity":"alice","name":"Alice"}}`)
	sum := sha256.Sum256(whBody)
	digest := base64.StdEncoding.EncodeToString(sum[:])
	token, err := auth.NewAccessToken(testAPIKey, testAPISecret).
		SetValidFor(5 * time.Minute).
		SetSha256(digest).
		ToJWT()
	if err != nil {
		t.Fatalf("sign webhook token: %v", err)
	}
	req = httptest.NewRequest(http.MethodPost, "/api/v1/webhooks/livekit", bytes.NewReader(whBody))
	req.Header.Set("Authorization", token)
	req.Header.Set("Content-Type", "application/webhook+json")
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("POST webhook: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}

	callBody := []byte(`{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_presence","arguments":{}}}`)
	req = httptest.NewRequest(http.MethodPost, "/mcp", bytes.NewReader(callBody))
	req.Header.Set("Content-Type", "application/json")
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("POST /mcp list_presence: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}
	if !bytes.Contains(rec.Body.Bytes(), []byte("alice")) || !bytes.Contains(rec.Body.Bytes(), []byte("mumbo-root")) {
		t.Fatalf("expected alice in mumbo-root via MCP list_presence, got %s", rec.Body.String())
	}
}
