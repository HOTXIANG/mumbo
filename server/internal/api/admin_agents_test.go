package api

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"log/slog"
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
)

type fakeAgentDispatcher struct {
	dispatches map[string][]livekit.AgentDispatchSnapshot
	created    []livekit.AgentDispatchRequest
	deleted    []string
}

func (f *fakeAgentDispatcher) CreateDispatch(_ context.Context, req livekit.AgentDispatchRequest) (*livekit.AgentDispatchSnapshot, error) {
	f.created = append(f.created, req)
	now := time.Now().UTC()
	snap := &livekit.AgentDispatchSnapshot{
		ID:         "AD_test_1",
		AgentName:  req.AgentName,
		RoomName:   req.RoomName,
		Metadata:   req.Metadata,
		Attributes: req.Attributes,
		CreatedAt:  &now,
	}
	if f.dispatches == nil {
		f.dispatches = make(map[string][]livekit.AgentDispatchSnapshot)
	}
	f.dispatches[req.RoomName] = append(f.dispatches[req.RoomName], *snap)
	return snap, nil
}

func (f *fakeAgentDispatcher) ListDispatch(_ context.Context, roomName string) ([]livekit.AgentDispatchSnapshot, error) {
	return f.dispatches[roomName], nil
}

func (f *fakeAgentDispatcher) DeleteDispatch(_ context.Context, roomName, dispatchID string) error {
	if dispatchID == "AD_missing" {
		return livekit.ErrAgentDispatchNotFound
	}
	f.deleted = append(f.deleted, roomName+":"+dispatchID)
	return nil
}

func TestAdminAgentDispatchAndE2EEFailClosed(t *testing.T) {
	const (
		bootstrapToken = "super-secret-admin-bootstrap-token"
		apiKey         = "devkey"
		apiSecret      = "super-secret-livekit-api-secret-32bytes"
	)

	cfg := config.Config{
		ServerName:          "Mumbo",
		ServerVersion:       "0.1.0",
		ProtocolVersion:     "1",
		LiveKitURL:          "ws://127.0.0.1:7880",
		LiveKitAPIKey:       apiKey,
		LiveKitAPISecret:    apiSecret,
		TokenTTL:            time.Hour,
		AdminEnabled:        true,
		AdminBootstrapToken: bootstrapToken,
	}

	store := channel.NewStore()
	e2eeCh, err := store.Create(channel.CreateRequest{Name: "Secret Room", E2EEEnabled: true})
	if err != nil {
		t.Fatalf("create e2ee channel: %v", err)
	}

	minter, err := livekit.NewMinter(apiKey, apiSecret, time.Hour)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}

	agents := &fakeAgentDispatcher{}
	eventLog := events.NewLog(64)
	var audits []AuditEntry
	adminSvc, err := adminauth.NewService(adminauth.Options{
		BootstrapToken: bootstrapToken,
		CookiePath:     adminauth.SharedCookiePath,
	})
	if err != nil {
		t.Fatalf("NewService: %v", err)
	}

	handler := NewHandlerWithOptions(
		cfg,
		store,
		minter,
		minter,
		slog.New(slog.NewTextHandler(io.Discard, nil)),
		WithAdminService(adminSvc),
		WithAgentDispatcher(agents),
		WithEventLog(eventLog),
		WithAuditHook(func(_ context.Context, entry AuditEntry) {
			audits = append(audits, entry)
		}),
	)

	doReq := func(method, path string, body any, auth string) *httptest.ResponseRecorder {
		var buf bytes.Buffer
		if body != nil {
			_ = json.NewEncoder(&buf).Encode(body)
		}
		req := httptest.NewRequest(method, path, &buf)
		if body != nil {
			req.Header.Set("Content-Type", "application/json")
		}
		if auth != "" {
			req.Header.Set("Authorization", "Bearer "+auth)
		}
		rec := httptest.NewRecorder()
		handler.ServeHTTP(rec, req)
		return rec
	}

	// Unauthenticated request rejected.
	if rec := doReq(http.MethodGet, "/api/v1/admin/channels/root/agents", nil, ""); rec.Code != http.StatusUnauthorized {
		t.Fatalf("unauthenticated GET: want 401, got %d", rec.Code)
	}

	// Create dispatch on normal channel succeeds.
	rec := doReq(http.MethodPost, "/api/v1/admin/channels/root/agents", map[string]any{
		"agent_name": "transcriber",
		"metadata":   `{"mode":"stt"}`,
		"attributes": map[string]string{"lang": "en"},
	}, bootstrapToken)
	if rec.Code != http.StatusCreated {
		t.Fatalf("POST dispatch: want 201, got %d: %s", rec.Code, rec.Body.String())
	}
	if strings.Contains(rec.Body.String(), apiSecret) || strings.Contains(rec.Body.String(), bootstrapToken) {
		t.Fatalf("response leaked secret: %s", rec.Body.String())
	}

	// List dispatches returns created dispatch.
	rec = doReq(http.MethodGet, "/api/v1/admin/channels/root/agents", nil, bootstrapToken)
	if rec.Code != http.StatusOK {
		t.Fatalf("GET dispatches: want 200, got %d: %s", rec.Code, rec.Body.String())
	}
	if !strings.Contains(rec.Body.String(), "AD_test_1") {
		t.Fatalf("expected AD_test_1 in list response: %s", rec.Body.String())
	}

	// E2EE channel MUST fail closed on CreateDispatch with 409 e2ee_agent_forbidden.
	rec = doReq(http.MethodPost, "/api/v1/admin/channels/"+e2eeCh.ID+"/agents", map[string]any{
		"agent_name": "transcriber",
	}, bootstrapToken)
	if rec.Code != http.StatusConflict {
		t.Fatalf("E2EE POST dispatch: want 409, got %d: %s", rec.Code, rec.Body.String())
	}
	if !strings.Contains(rec.Body.String(), "e2ee_agent_forbidden") {
		t.Fatalf("expected e2ee_agent_forbidden error code, got: %s", rec.Body.String())
	}
	if len(agents.created) != 1 {
		t.Fatalf("expected dispatcher NOT called for E2EE channel, got %d calls", len(agents.created))
	}

	// E2EE channel MUST fail closed on agent token minting with 409 e2ee_incompatible_grant.
	rec = doReq(http.MethodPost, "/api/v1/admin/channels/"+e2eeCh.ID+"/token", map[string]any{
		"identity": "bot-1",
		"agent":    true,
	}, bootstrapToken)
	if rec.Code != http.StatusConflict {
		t.Fatalf("E2EE agent token: want 409, got %d: %s", rec.Code, rec.Body.String())
	}
	if !strings.Contains(rec.Body.String(), "e2ee_incompatible_grant") {
		t.Fatalf("expected e2ee_incompatible_grant on agent token, got: %s", rec.Body.String())
	}

	// Delete dispatch succeeds and missing returns 404.
	if rec := doReq(http.MethodDelete, "/api/v1/admin/channels/root/agents/AD_test_1", nil, bootstrapToken); rec.Code != http.StatusOK {
		t.Fatalf("DELETE dispatch: want 200, got %d: %s", rec.Code, rec.Body.String())
	}
	if rec := doReq(http.MethodDelete, "/api/v1/admin/channels/root/agents/AD_missing", nil, bootstrapToken); rec.Code != http.StatusNotFound {
		t.Fatalf("DELETE missing dispatch: want 404, got %d: %s", rec.Code, rec.Body.String())
	}

	// Audit entries recorded without leaking secrets.
	if len(audits) != 2 {
		t.Fatalf("expected 2 audit entries (create+delete), got %d", len(audits))
	}
	rawEvents, _ := json.Marshal(eventLog.List("", 50))
	if strings.Contains(string(rawEvents), apiSecret) || strings.Contains(string(rawEvents), bootstrapToken) {
		t.Fatalf("event log leaked secret: %s", string(rawEvents))
	}
}
