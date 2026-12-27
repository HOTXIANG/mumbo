package api

import (
	"context"
	"encoding/json"
	"net/http"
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

func TestAdminMoveParticipantOSSRPCFallback(t *testing.T) {
	store := channel.NewStore()
	teamCh, err := store.Create(channel.CreateRequest{ParentID: channel.RootChannelID, Name: "Team", MaxUsers: 5})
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
		AdminEnabled:        true,
		AdminBootstrapToken: "test-bootstrap-token-68",
	}
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}

	tracker := presence.NewTracker()
	tracker.ApplyWebhookEvent("participant_joined", "mumbo-root", "alice", "Alice Display")
	eventLog := events.NewLog(64)

	var (
		auditMu     sync.Mutex
		auditEvents []AuditEntry
	)
	mockRooms := &mockModerationRoomManager{
		moveErr: livekit.ErrUnsupportedRPC,
	}

	sessStore := &roleSessionStore{sessions: map[string]adminauth.Session{
		"mod-sess": {
			ID:         "mod-sess",
			Subject:    "mod-op",
			Role:       adminauth.RoleModerator,
			AuthMethod: adminauth.AuthMethodSession,
			CSRFToken:  "mod-csrf",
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

	h := NewHandlerWithOptions(
		cfg, store, minter, minter, nil,
		WithAdminService(adminSvc),
		WithRoomManager(mockRooms),
		WithPresenceTracker(tracker),
		WithEventLog(eventLog),
		WithAuditHook(func(_ context.Context, entry AuditEntry) {
			auditMu.Lock()
			defer auditMu.Unlock()
			auditEvents = append(auditEvents, entry)
		}),
	)

	// 1. MoveParticipant returns ErrUnsupportedRPC -> automatic PerformRpc fallback succeeds.
	mockRooms.rpcResp = `{"accepted":true}`
	rec := doAdminRequest(t, h, http.MethodPost, "/api/v1/admin/rooms/mumbo-root/participants/alice/move", "mod-sess", "mod-csrf", map[string]any{
		"target_channel_id": teamCh.ID,
		"reason":            "oss move",
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("rpc fallback move: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}

	var moveResp adminModerationResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &moveResp); err != nil {
		t.Fatalf("unmarshal response: %v", err)
	}
	if !moveResp.OK || moveResp.MoveMode != livekit.MoveModeRPCSwitch || moveResp.RequestID == "" {
		t.Fatalf("unexpected move response: %+v", moveResp)
	}
	if moveResp.TargetChannelID != teamCh.ID || moveResp.DestinationRoom != teamCh.RoomName() {
		t.Fatalf("unexpected target fields: %+v", moveResp)
	}

	if len(mockRooms.rpcCalls) != 1 {
		t.Fatalf("expected 1 PerformRpc call, got %d", len(mockRooms.rpcCalls))
	}
	call := mockRooms.rpcCalls[0]
	if call.room != "mumbo-root" || call.identity != "alice" || call.method != livekit.ChannelSwitchRPCMethod {
		t.Fatalf("unexpected PerformRpc target: %+v", call)
	}

	var switchPayload livekit.ChannelSwitchPayload
	if err := json.Unmarshal([]byte(call.payload), &switchPayload); err != nil {
		t.Fatalf("unmarshal switch payload: %v", err)
	}
	if switchPayload.RequestID != moveResp.RequestID {
		t.Fatalf("request_id mismatch: payload=%q resp=%q", switchPayload.RequestID, moveResp.RequestID)
	}
	if switchPayload.SourceRoom != "mumbo-root" || switchPayload.TargetChannelID != teamCh.ID || switchPayload.TargetRoomName != teamCh.RoomName() {
		t.Fatalf("unexpected switch payload: %+v", switchPayload)
	}
	if switchPayload.URL != cfg.LiveKitURL || switchPayload.Token == "" {
		t.Fatalf("missing url/token in switch payload")
	}

	// Verify short-lived JWT (<= 60s, no privileged grants, preserves display name).
	verifier, err := auth.ParseAPIToken(switchPayload.Token)
	if err != nil {
		t.Fatalf("ParseAPIToken: %v", err)
	}
	stdClaims, claims, err := verifier.Verify(testAPISecret)
	if err != nil {
		t.Fatalf("Verify switch JWT: %v", err)
	}
	lifetime := stdClaims.ExpiresAt.Sub(stdClaims.NotBefore.Time)
	if lifetime <= 0 || lifetime > livekit.MaxChannelSwitchTokenTTL {
		t.Fatalf("switch JWT lifetime out of bounds: %s", lifetime)
	}
	if claims.Video == nil || !claims.Video.RoomJoin || claims.Video.Room != teamCh.RoomName() {
		t.Fatalf("unexpected switch JWT grants: %+v", claims.Video)
	}
	if claims.Video.Hidden || claims.Video.Agent || claims.Video.Recorder {
		t.Fatalf("switch JWT must not carry privileged flags: %+v", claims.Video)
	}
	if claims.Name != "Alice Display" {
		t.Fatalf("expected display name preserved, got %q", claims.Name)
	}

	// Ensure raw JWT never leaks into HTTP response, event log, or audit hook.
	rawJWT := switchPayload.Token
	if strings.Contains(rec.Body.String(), rawJWT) {
		t.Fatal("HTTP response leaked raw switch JWT")
	}
	for _, ev := range eventLog.List("", 50) {
		b, _ := json.Marshal(ev)
		if strings.Contains(string(b), rawJWT) {
			t.Fatalf("event log leaked raw switch JWT: %s", string(b))
		}
	}
	auditMu.Lock()
	auditJSON, _ := json.Marshal(auditEvents)
	auditMu.Unlock()
	if strings.Contains(string(auditJSON), rawJWT) {
		t.Fatalf("audit hook leaked raw switch JWT: %s", string(auditJSON))
	}

	// 2. Client explicitly rejects switch -> 409 Conflict (sanitized error_code, never silent success).
	mockRooms.rpcResp = `{"accepted":false,"error_code":"expired<script>!"}`
	rec = doAdminRequest(t, h, http.MethodPost, "/api/v1/admin/rooms/mumbo-root/participants/alice/move", "mod-sess", "mod-csrf", map[string]any{
		"target_channel_id": teamCh.ID,
	})
	if rec.Code != http.StatusConflict {
		t.Fatalf("rejected rpc switch: want 409, got %d (%s)", rec.Code, rec.Body.String())
	}
	if strings.Contains(rec.Body.String(), "<script>") || !strings.Contains(rec.Body.String(), "expiredscript") {
		t.Fatalf("expected sanitized error_code in response, got %s", rec.Body.String())
	}

	// 2b. Malformed non-empty JSON ack fails closed with 409 Conflict.
	mockRooms.rpcResp = `{not-json`
	rec = doAdminRequest(t, h, http.MethodPost, "/api/v1/admin/rooms/mumbo-root/participants/alice/move", "mod-sess", "mod-csrf", map[string]any{
		"target_channel_id": teamCh.ID,
	})
	if rec.Code != http.StatusConflict {
		t.Fatalf("malformed rpc ack: want 409, got %d (%s)", rec.Code, rec.Body.String())
	}

	// 2c. Mismatched request_id on accepted=true ack fails closed with 409 Conflict.
	mockRooms.rpcResp = `{"accepted":true,"request_id":"sw_wrong_id"}`
	rec = doAdminRequest(t, h, http.MethodPost, "/api/v1/admin/rooms/mumbo-root/participants/alice/move", "mod-sess", "mod-csrf", map[string]any{
		"target_channel_id": teamCh.ID,
	})
	if rec.Code != http.StatusConflict {
		t.Fatalf("mismatched request_id ack: want 409, got %d (%s)", rec.Code, rec.Body.String())
	}
	mockRooms.rpcResp = ""

	// 3. PerformRpc timeout -> 504 Gateway Timeout.
	mockRooms.rpcErr = livekit.ErrRPCTimeout
	rec = doAdminRequest(t, h, http.MethodPost, "/api/v1/admin/rooms/mumbo-root/participants/alice/move", "mod-sess", "mod-csrf", map[string]any{
		"target_channel_id": teamCh.ID,
	})
	if rec.Code != http.StatusGatewayTimeout {
		t.Fatalf("rpc timeout: want 504, got %d (%s)", rec.Code, rec.Body.String())
	}

	// 4. PerformRpc target offline -> 404 Not Found.
	mockRooms.rpcErr = livekit.ErrParticipantNotFound
	rec = doAdminRequest(t, h, http.MethodPost, "/api/v1/admin/rooms/mumbo-root/participants/alice/move", "mod-sess", "mod-csrf", map[string]any{
		"target_channel_id": teamCh.ID,
	})
	if rec.Code != http.StatusNotFound {
		t.Fatalf("rpc target offline: want 404, got %d (%s)", rec.Code, rec.Body.String())
	}

	// 5. PerformRpc unsupported -> 501 Not Implemented.
	mockRooms.rpcErr = livekit.ErrUnsupportedRPC
	rec = doAdminRequest(t, h, http.MethodPost, "/api/v1/admin/rooms/mumbo-root/participants/alice/move", "mod-sess", "mod-csrf", map[string]any{
		"target_channel_id": teamCh.ID,
	})
	if rec.Code != http.StatusNotImplemented {
		t.Fatalf("rpc unsupported: want 501, got %d (%s)", rec.Code, rec.Body.String())
	}

	// 6. MoveParticipant returns ErrParticipantNotFound -> 404 without calling PerformRpc.
	mockRooms.rpcErr = nil
	mockRooms.moveErr = livekit.ErrParticipantNotFound
	beforeRPC := len(mockRooms.rpcCalls)
	rec = doAdminRequest(t, h, http.MethodPost, "/api/v1/admin/rooms/mumbo-root/participants/alice/move", "mod-sess", "mod-csrf", map[string]any{
		"target_channel_id": teamCh.ID,
	})
	if rec.Code != http.StatusNotFound {
		t.Fatalf("move participant not found: want 404, got %d", rec.Code)
	}
	if len(mockRooms.rpcCalls) != beforeRPC {
		t.Fatal("PerformRpc must not be called when MoveParticipant returns ErrParticipantNotFound")
	}

	// 7. When minter is nil (no ShortLivedTokenMinter), fallback returns explicit 501.
	hNoMinter := NewAdminHandlerWithOptions(
		cfg, adminSvc, nil,
		WithChannelStore(store),
		WithRoomManager(&mockModerationRoomManager{moveErr: livekit.ErrUnsupportedRPC}),
		WithPresenceTracker(tracker),
	)
	rec = doAdminRequest(t, hNoMinter, http.MethodPost, "/api/v1/admin/rooms/mumbo-root/participants/alice/move", "mod-sess", "mod-csrf", map[string]any{
		"target_channel_id": teamCh.ID,
	})
	if rec.Code != http.StatusNotImplemented {
		t.Fatalf("no-minter fallback: want 501, got %d (%s)", rec.Code, rec.Body.String())
	}
}
