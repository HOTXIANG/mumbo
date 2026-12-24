package mcp

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/HOTXIANG/mumbo/server/internal/channel"
	"github.com/HOTXIANG/mumbo/server/internal/config"
	"github.com/HOTXIANG/mumbo/server/internal/events"
	"github.com/HOTXIANG/mumbo/server/internal/livekit"
)

func newTestMumboMCP(t *testing.T, allowDebug bool, authToken string) *Server {
	t.Helper()
	cfg := config.Config{
		ListenAddr:         ":0",
		LiveKitURL:         "ws://127.0.0.1:7880",
		LiveKitAPIKey:      "devkey",
		LiveKitAPISecret:   "super-secret-value-never-exposed-123456",
		ServerName:         "Mumbo Test",
		ServerVersion:      "0.1.0",
		ProtocolVersion:    "1",
		TokenTTL:           time.Hour,
		ShutdownTimeout:    5 * time.Second,
		MCPEnabled:         true,
		MCPPath:            "/mcp",
		MCPAuthToken:       authToken,
		MCPAllowDebugTools: allowDebug,
		MCPAllowAdminTools: true,
	}
	store := channel.NewStore()
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	return NewMumboServer(cfg, store, minter, events.NewLog(64), events.NewPresenceStore())
}

func callRPC(t *testing.T, srv *Server, payload string) (Response, bool) {
	t.Helper()
	out, hasResp, err := srv.HandleRaw(context.Background(), []byte(payload))
	if err != nil {
		t.Fatalf("HandleRaw error: %v", err)
	}
	if !hasResp {
		return Response{}, false
	}
	var resp Response
	if err := json.Unmarshal(out, &resp); err != nil {
		t.Fatalf("unmarshal response %q: %v", string(out), err)
	}
	return resp, true
}

func TestInitializePingNotificationsAndTools(t *testing.T) {
	srv := newTestMumboMCP(t, true, "top-secret-token")

	// Initialize.
	resp, ok := callRPC(t, srv, `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"test","version":"1.0"}}}`)
	if !ok || resp.Error != nil {
		t.Fatalf("initialize failed: ok=%v resp=%+v", ok, resp)
	}
	rawInit, _ := json.Marshal(resp.Result)
	if strings.Contains(string(rawInit), "super-secret-value") || strings.Contains(string(rawInit), "top-secret-token") {
		t.Fatalf("initialize leaked secret: %s", string(rawInit))
	}

	// Notification produces no response.
	if _, ok := callRPC(t, srv, `{"jsonrpc":"2.0","method":"notifications/initialized"}`); ok {
		t.Fatalf("expected notification to emit no response")
	}

	// Ping.
	resp, ok = callRPC(t, srv, `{"jsonrpc":"2.0","id":"p1","method":"ping"}`)
	if !ok || resp.Error != nil || string(resp.ID) != `"p1"` {
		t.Fatalf("ping failed: %+v", resp)
	}

	// Tools list has 13 base tools + 31 admin tools = 44 when debug & admin tools enabled.
	resp, _ = callRPC(t, srv, `{"jsonrpc":"2.0","id":2,"method":"tools/list"}`)
	rawTools, _ := json.Marshal(resp.Result)
	var toolList ToolsListResult
	if err := json.Unmarshal(rawTools, &toolList); err != nil {
		t.Fatalf("decode tools/list: %v", err)
	}
	if len(toolList.Tools) != 44 {
		t.Fatalf("expected 44 tools, got %d", len(toolList.Tools))
	}

	// Create channel, get it, mint token, check events redact token & secrets.
	resp, _ = callRPC(t, srv, `{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"create_channel","arguments":{"name":"Voice Lab","parent_id":"root","position":1}}}`)
	rawCreate, _ := json.Marshal(resp.Result)
	var createRes CallToolResult
	_ = json.Unmarshal(rawCreate, &createRes)
	if createRes.IsError {
		t.Fatalf("create_channel error: %+v", createRes)
	}
	var created channel.Channel
	_ = json.Unmarshal([]byte(createRes.Content[0].Text), &created)

	resp, _ = callRPC(t, srv, `{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"get_channel","arguments":{"id":"`+created.ID+`"}}}`)
	rawGet, _ := json.Marshal(resp.Result)
	if !strings.Contains(string(rawGet), created.ID) {
		t.Fatalf("get_channel missing created id: %s", string(rawGet))
	}

	resp, _ = callRPC(t, srv, `{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"list_channels","arguments":{"format":"tree"}}}`)
	rawTree, _ := json.Marshal(resp.Result)
	if !strings.Contains(string(rawTree), `"tree"`) || !strings.Contains(string(rawTree), "Voice Lab") {
		t.Fatalf("list_channels tree unexpected: %s", string(rawTree))
	}

	resp, _ = callRPC(t, srv, `{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"mint_join_token","arguments":{"channel_id":"`+created.ID+`","identity":"alice","display_name":"Alice"}}}`)
	rawTok, _ := json.Marshal(resp.Result)
	var tokRes CallToolResult
	_ = json.Unmarshal(rawTok, &tokRes)
	if tokRes.IsError {
		t.Fatalf("mint_join_token error: %+v", tokRes)
	}
	var tokPayload struct {
		Token string `json:"token"`
	}
	_ = json.Unmarshal([]byte(tokRes.Content[0].Text), &tokPayload)
	if tokPayload.Token == "" {
		t.Fatalf("expected non-empty minted token")
	}

	// Simulate webhook and check list_presence.
	resp, _ = callRPC(t, srv, `{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"simulate_webhook","arguments":{"event":"participant_joined","room_name":"`+created.RoomName()+`","participant_identity":"alice","participant_name":"Alice"}}}`)
	rawSim, _ := json.Marshal(resp.Result)
	if !strings.Contains(string(rawSim), `"accepted": true`) && !strings.Contains(string(rawSim), `"accepted":true`) {
		t.Fatalf("simulate_webhook unexpected: %s", string(rawSim))
	}

	resp, _ = callRPC(t, srv, `{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"list_presence","arguments":{}}}`)
	rawPres, _ := json.Marshal(resp.Result)
	if !strings.Contains(string(rawPres), "alice") {
		t.Fatalf("list_presence missing alice: %s", string(rawPres))
	}

	// Verify list_events never leaks raw JWT or API secret.
	resp, _ = callRPC(t, srv, `{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"list_events","arguments":{"limit":50}}}`)
	rawEv, _ := json.Marshal(resp.Result)
	if strings.Contains(string(rawEv), tokPayload.Token) {
		t.Fatalf("event log leaked raw JWT token")
	}
	if strings.Contains(string(rawEv), "super-secret-value") || strings.Contains(string(rawEv), "top-secret-token") {
		t.Fatalf("event log leaked secret")
	}

	// Delete channel and reset_dev_state.
	resp, _ = callRPC(t, srv, `{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"delete_channel","arguments":{"id":"`+created.ID+`"}}}`)
	if resp.Error != nil {
		t.Fatalf("delete_channel failed: %+v", resp.Error)
	}
	resp, _ = callRPC(t, srv, `{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"reset_dev_state","arguments":{}}}`)
	rawReset, _ := json.Marshal(resp.Result)
	if !strings.Contains(string(rawReset), `"reset":true`) && !strings.Contains(string(rawReset), `"reset": true`) {
		t.Fatalf("reset_dev_state unexpected: %s", string(rawReset))
	}
}

func TestDebugToolsGatingAndResourcesPrompts(t *testing.T) {
	srv := newTestMumboMCP(t, false, "")

	resp, _ := callRPC(t, srv, `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`)
	raw, _ := json.Marshal(resp.Result)
	var toolList ToolsListResult
	_ = json.Unmarshal(raw, &toolList)
	if len(toolList.Tools) != 42 {
		t.Fatalf("expected 42 tools when debug tools disabled, got %d", len(toolList.Tools))
	}

	// simulate_webhook should return method not found.
	resp, _ = callRPC(t, srv, `{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"simulate_webhook","arguments":{"event":"room_started","room_name":"mumbo-root"}}}`)
	if resp.Error == nil || resp.Error.Code != ErrCodeMethodNotFound {
		t.Fatalf("expected method not found for gated debug tool, got %+v", resp)
	}

	// Resources.
	resp, _ = callRPC(t, srv, `{"jsonrpc":"2.0","id":3,"method":"resources/list"}`)
	rawResList, _ := json.Marshal(resp.Result)
	var resList ResourcesListResult
	_ = json.Unmarshal(rawResList, &resList)
	if len(resList.Resources) != 9 {
		t.Fatalf("expected 9 resources, got %d", len(resList.Resources))
	}
	for _, r := range resList.Resources {
		rr, ok := callRPC(t, srv, `{"jsonrpc":"2.0","id":4,"method":"resources/read","params":{"uri":"`+r.URI+`"}}`)
		if !ok || rr.Error != nil {
			t.Fatalf("resources/read(%s) failed: %+v", r.URI, rr)
		}
		rawRead, _ := json.Marshal(rr.Result)
		if strings.Contains(string(rawRead), "super-secret-value") {
			t.Fatalf("resource %s leaked API secret", r.URI)
		}
	}

	// Prompts.
	resp, _ = callRPC(t, srv, `{"jsonrpc":"2.0","id":5,"method":"prompts/list"}`)
	rawPrompts, _ := json.Marshal(resp.Result)
	var pList PromptsListResult
	_ = json.Unmarshal(rawPrompts, &pList)
	if len(pList.Prompts) != 5 {
		t.Fatalf("expected 5 prompts, got %d", len(pList.Prompts))
	}
	for _, p := range pList.Prompts {
		pr, ok := callRPC(t, srv, `{"jsonrpc":"2.0","id":6,"method":"prompts/get","params":{"name":"`+p.Name+`"}}`)
		if !ok || pr.Error != nil {
			t.Fatalf("prompts/get(%s) failed: %+v", p.Name, pr)
		}
	}
}

func TestHTTPTransportAuthOriginAndProxy(t *testing.T) {
	srv := newTestMumboMCP(t, true, "secret-mcp-token")
	httpHandler := srv.HTTPHandler("secret-mcp-token")
	ts := httptest.NewServer(httpHandler)
	defer ts.Close()

	// Disallowed Origin -> 403.
	req, _ := http.NewRequest(http.MethodPost, ts.URL, strings.NewReader(`{"jsonrpc":"2.0","id":1,"method":"ping"}`))
	req.Header.Set("Origin", "https://evil.example.com")
	req.Header.Set("Authorization", "Bearer secret-mcp-token")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("http origin request: %v", err)
	}
	_ = resp.Body.Close()
	if resp.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 for disallowed origin, got %d", resp.StatusCode)
	}

	// Missing auth -> 401.
	req, _ = http.NewRequest(http.MethodPost, ts.URL, strings.NewReader(`{"jsonrpc":"2.0","id":1,"method":"ping"}`))
	resp, err = http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("http unauth request: %v", err)
	}
	_ = resp.Body.Close()
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 for missing bearer token, got %d", resp.StatusCode)
	}

	// DELETE -> 204.
	req, _ = http.NewRequest(http.MethodDelete, ts.URL, nil)
	req.Header.Set("Origin", "http://127.0.0.1:3000")
	req.Header.Set("Authorization", "Bearer secret-mcp-token")
	resp, err = http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("http delete request: %v", err)
	}
	_ = resp.Body.Close()
	if resp.StatusCode != http.StatusNoContent {
		t.Fatalf("expected 204 for DELETE, got %d", resp.StatusCode)
	}

	// Stdio proxy forwards request and handles notification silently.
	input := strings.Join([]string{
		`{"jsonrpc":"2.0","method":"notifications/initialized"}`,
		`{"jsonrpc":"2.0","id":42,"method":"ping"}`,
		"",
	}, "\n")
	var out bytes.Buffer
	if err := ProxyStdioToHTTP(context.Background(), ts.URL, "secret-mcp-token", ts.Client(), strings.NewReader(input), &out); err != nil {
		t.Fatalf("ProxyStdioToHTTP: %v", err)
	}
	lines := strings.Split(strings.TrimSpace(out.String()), "\n")
	if len(lines) != 1 || !strings.Contains(lines[0], `"id":42`) {
		t.Fatalf("unexpected proxy output: %q", out.String())
	}

	// Direct ServeStdio.
	out.Reset()
	if err := srv.ServeStdio(context.Background(), strings.NewReader(input), &out); err != nil {
		t.Fatalf("ServeStdio: %v", err)
	}
	lines = strings.Split(strings.TrimSpace(out.String()), "\n")
	if len(lines) != 1 || !strings.Contains(lines[0], `"id":42`) {
		t.Fatalf("unexpected ServeStdio output: %q", out.String())
	}

	// Ensure unused io import isn't an issue if future test changes.
	_ = io.EOF
}

type stubChannelPersistence struct {
	saveErr error
}

func (s *stubChannelPersistence) Load() ([]channel.Channel, error) {
	return nil, nil
}

func (s *stubChannelPersistence) Save(_ []channel.Channel) error {
	return s.saveErr
}

func TestResetDevStatePersistenceFailure(t *testing.T) {
	persist := &stubChannelPersistence{}
	store, err := channel.NewPersistentStore(persist)
	if err != nil {
		t.Fatalf("NewPersistentStore: %v", err)
	}
	ch, err := store.Create(channel.CreateRequest{Name: "PersistMe"})
	if err != nil {
		t.Fatalf("Create: %v", err)
	}

	cfg := config.Config{
		ListenAddr:         ":0",
		LiveKitURL:         "ws://127.0.0.1:7880",
		LiveKitAPIKey:      "devkey",
		LiveKitAPISecret:   "super-secret-value-never-exposed-123456",
		ServerName:         "Mumbo Test",
		ServerVersion:      "0.1.0",
		ProtocolVersion:    "1",
		TokenTTL:           time.Hour,
		ShutdownTimeout:    5 * time.Second,
		MCPEnabled:         true,
		MCPPath:            "/mcp",
		MCPAllowDebugTools: true,
		MCPAllowAdminTools: false,
	}
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	eventLog := events.NewLog(64)
	eventLog.Record("test_event", "kept", nil)
	presence := events.NewPresenceStore()
	presence.ApplyWebhook("participant_joined", ch.RoomName(), "alice", "Alice")

	srv := NewMumboServer(cfg, store, minter, eventLog, presence)

	persist.saveErr = errors.New("disk full")
	resp, ok := callRPC(t, srv, `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"reset_dev_state","arguments":{}}}`)
	if !ok || resp.Error != nil {
		t.Fatalf("unexpected RPC error: ok=%v resp=%+v", ok, resp)
	}
	raw, _ := json.Marshal(resp.Result)
	var toolRes CallToolResult
	if err := json.Unmarshal(raw, &toolRes); err != nil {
		t.Fatalf("unmarshal CallToolResult: %v", err)
	}
	if !toolRes.IsError {
		t.Fatalf("expected IsError=true when persistence save fails, got %+v", toolRes)
	}
	if len(toolRes.Content) == 0 || !strings.Contains(toolRes.Content[0].Text, "disk full") {
		t.Fatalf("expected error message containing persistence failure, got %+v", toolRes.Content)
	}
	if strings.Contains(string(raw), `"reset":true`) || strings.Contains(string(raw), `"reset": true`) {
		t.Fatalf("did not expect reset:true on failure: %s", string(raw))
	}
	if store.Count() != 2 {
		t.Fatalf("expected channel store rollback to keep 2 channels, got %d", store.Count())
	}
	if presence.ActiveRoomCount() != 1 {
		t.Fatalf("expected presence not to be reset on store failure, got %d rooms", presence.ActiveRoomCount())
	}
	if got := len(eventLog.List("test_event", 10)); got != 1 {
		t.Fatalf("expected event log not to be reset on store failure, got %d events", got)
	}
}
