package mcp

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
)

type stubAgentDispatcher struct {
	created int
	items   []livekit.AgentDispatchSnapshot
}

func (s *stubAgentDispatcher) CreateDispatch(_ context.Context, req livekit.AgentDispatchRequest) (*livekit.AgentDispatchSnapshot, error) {
	s.created++
	now := time.Now().UTC()
	snap := livekit.AgentDispatchSnapshot{
		ID:         "AD_mcp_1",
		AgentName:  req.AgentName,
		RoomName:   req.RoomName,
		Metadata:   req.Metadata,
		Attributes: req.Attributes,
		CreatedAt:  &now,
	}
	s.items = append(s.items, snap)
	return &snap, nil
}

func (s *stubAgentDispatcher) ListDispatch(_ context.Context, _ string) ([]livekit.AgentDispatchSnapshot, error) {
	return s.items, nil
}

func (s *stubAgentDispatcher) DeleteDispatch(_ context.Context, _, dispatchID string) error {
	if dispatchID == "AD_missing" {
		return livekit.ErrAgentDispatchNotFound
	}
	return nil
}

func TestMCPAgentDispatchToolsAndE2EEFailClosed(t *testing.T) {
	const (
		apiSecret = "super-secret-livekit-api-secret-32bytes"
		mcpSecret = "super-secret-mcp-auth-token"
	)

	cfg := config.Config{
		ServerName:       "Mumbo",
		ServerVersion:    "0.1.0",
		ProtocolVersion:  "1",
		LiveKitURL:       "ws://127.0.0.1:7880",
		LiveKitAPIKey:    "devkey",
		LiveKitAPISecret: apiSecret,
		MCPAuthToken:     mcpSecret,
		MCPEnabled:       true,
		MCPPath:          "/mcp",
	}

	store := channel.NewStore()
	e2eeCh, err := store.Create(channel.CreateRequest{Name: "Private", E2EEEnabled: true})
	if err != nil {
		t.Fatalf("create e2ee channel: %v", err)
	}

	eventLog := events.NewLog(64)
	srv := NewMumboServer(cfg, store, nil, eventLog, events.NewPresenceStore())
	stub := &stubAgentDispatcher{}
	srv.SetAgentDispatcher(stub)

	call := func(name string, args map[string]any) CallToolResult {
		t.Helper()
		payload, _ := json.Marshal(map[string]any{
			"jsonrpc": "2.0",
			"id":      1,
			"method":  "tools/call",
			"params": map[string]any{
				"name":      name,
				"arguments": args,
			},
		})
		out, ok, err := srv.HandleRaw(context.Background(), payload)
		if err != nil || !ok {
			t.Fatalf("HandleRaw(%s): ok=%v err=%v", name, ok, err)
		}
		var resp struct {
			Result CallToolResult `json:"result"`
		}
		if err := json.Unmarshal(out, &resp); err != nil {
			t.Fatalf("unmarshal response: %v", err)
		}
		return resp.Result
	}

	// Create dispatch on non-E2EE channel succeeds.
	res := call("create_agent_dispatch", map[string]any{
		"channel_id": "root",
		"agent_name": "voice-assistant",
	})
	if res.IsError {
		t.Fatalf("create_agent_dispatch unexpected error: %+v", res.Content)
	}
	if stub.created != 1 {
		t.Fatalf("expected 1 CreateDispatch call, got %d", stub.created)
	}

	// List returns AD_mcp_1.
	res = call("list_agent_dispatches", map[string]any{"channel_id": "root"})
	if res.IsError {
		t.Fatalf("list_agent_dispatches unexpected error: %+v", res.Content)
	}
	raw, _ := json.Marshal(res)
	if !strings.Contains(string(raw), "AD_mcp_1") {
		t.Fatalf("expected AD_mcp_1 in result: %s", string(raw))
	}

	// E2EE channel MUST fail closed without calling dispatcher.
	res = call("create_agent_dispatch", map[string]any{
		"channel_id": e2eeCh.ID,
		"agent_name": "voice-assistant",
	})
	if !res.IsError {
		t.Fatalf("expected error on E2EE channel, got %+v", res)
	}
	if !strings.Contains(res.Content[0].Text, "e2ee_agent_forbidden") {
		t.Fatalf("expected e2ee_agent_forbidden, got %q", res.Content[0].Text)
	}
	if stub.created != 1 {
		t.Fatalf("dispatcher must not be called on E2EE channel, got %d", stub.created)
	}

	// Delete succeeds; missing returns error.
	res = call("delete_agent_dispatch", map[string]any{
		"channel_id":  "root",
		"dispatch_id": "AD_mcp_1",
	})
	if res.IsError {
		t.Fatalf("delete_agent_dispatch unexpected error: %+v", res.Content)
	}
	res = call("delete_agent_dispatch", map[string]any{
		"channel_id":  "root",
		"dispatch_id": "AD_missing",
	})
	if !res.IsError {
		t.Fatalf("expected error for missing dispatch")
	}

	// Event log must never leak secrets.
	evRaw, _ := json.Marshal(eventLog.List("", 50))
	if strings.Contains(string(evRaw), apiSecret) || strings.Contains(string(evRaw), mcpSecret) {
		t.Fatalf("event log leaked secret: %s", string(evRaw))
	}
}

func TestMCPListAgentDispatchesUncreatedRoomReturnsEmptyWithoutError(t *testing.T) {
	const (
		apiKey    = "devkey"
		apiSecret = "super-secret-livekit-api-secret-32bytes"
	)

	var attempts atomic.Int32
	lkSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/twirp/livekit.AgentDispatchService/ListDispatch" {
			t.Fatalf("unexpected Twirp path: %s", r.URL.Path)
		}
		attempts.Add(1)
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusServiceUnavailable)
		_, _ = w.Write([]byte(`{"code":"unavailable","msg":"no response from servers"}`))
	}))
	defer lkSrv.Close()

	mgr, err := livekit.NewTwirpRoomManager(
		"ws://"+strings.TrimPrefix(lkSrv.URL, "http://"),
		apiKey,
		apiSecret,
		livekit.WithMaxAttempts(3),
		livekit.WithRetryBaseDelay(time.Second),
	)
	if err != nil {
		t.Fatalf("NewTwirpRoomManager: %v", err)
	}

	cfg := config.Config{
		ServerName:       "Mumbo",
		ServerVersion:    "0.1.0",
		ProtocolVersion:  "1",
		LiveKitURL:       "ws://" + strings.TrimPrefix(lkSrv.URL, "http://"),
		LiveKitAPIKey:    apiKey,
		LiveKitAPISecret: apiSecret,
		MCPEnabled:       true,
		MCPPath:          "/mcp",
	}

	store := channel.NewStore()
	srv := NewMumboServer(cfg, store, nil, events.NewLog(16), events.NewPresenceStore())
	srv.SetAgentDispatcher(mgr)

	payload, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      1,
		"method":  "tools/call",
		"params": map[string]any{
			"name":      "list_agent_dispatches",
			"arguments": map[string]any{"channel_id": "root"},
		},
	})
	start := time.Now()
	out, ok, err := srv.HandleRaw(context.Background(), payload)
	elapsed := time.Since(start)
	if err != nil || !ok {
		t.Fatalf("HandleRaw(list_agent_dispatches): ok=%v err=%v", ok, err)
	}
	var resp struct {
		Result CallToolResult `json:"result"`
	}
	if err := json.Unmarshal(out, &resp); err != nil {
		t.Fatalf("unmarshal response: %v", err)
	}
	if resp.Result.IsError {
		t.Fatalf("expected isError=false for uncreated room, got %+v", resp.Result.Content)
	}
	if len(resp.Result.Content) == 0 {
		t.Fatalf("expected non-empty content")
	}
	var body struct {
		ChannelID  string                          `json:"channel_id"`
		RoomName   string                          `json:"room_name"`
		Dispatches []livekit.AgentDispatchSnapshot `json:"dispatches"`
	}
	if err := json.Unmarshal([]byte(resp.Result.Content[0].Text), &body); err != nil {
		t.Fatalf("unmarshal tool payload: %v", err)
	}
	if body.ChannelID != "root" || body.Dispatches == nil || len(body.Dispatches) != 0 {
		t.Fatalf("unexpected payload: %+v", body)
	}
	if attempts.Load() != 1 {
		t.Fatalf("expected 1 attempt without retry stall, got %d (elapsed=%v)", attempts.Load(), elapsed)
	}
}
