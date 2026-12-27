package mcp

import (
	"context"
	"encoding/json"
	"strings"
	"testing"

	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
)

func TestServerDiagnosticsCountsWithoutLeakingArgsOrSecrets(t *testing.T) {
	const mcpSecret = "mcp-diag-super-secret"
	cfg := config.Config{
		ServerName:         "Mumbo Test",
		ServerVersion:      "0.1.0",
		ProtocolVersion:    "1",
		LiveKitURL:         "ws://localhost:7880",
		LiveKitAPIKey:      "devkey",
		LiveKitAPISecret:   "secret-should-not-appear",
		MCPEnabled:         true,
		MCPPath:            "/mcp",
		MCPAuthToken:       mcpSecret,
		MCPAllowDebugTools: false,
	}
	store := channel.NewStore()
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, 0)
	if err != nil {
		// Fall back to explicit TTL when 0 rejected.
		minter = nil
	}
	srv := NewMumboServer(cfg, store, minter, events.NewLog(16), events.NewPresenceStore())

	ctx := context.Background()
	_, _, err = srv.HandleRaw(ctx, []byte(`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"server_info","arguments":{}}}`))
	if err != nil {
		t.Fatalf("server_info call: %v", err)
	}
	// Tool call returning isError: true (invalid arg) should increment errors.
	_, _, err = srv.HandleRaw(ctx, []byte(`{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"get_channel","arguments":{"id":"super-secret-arg-value"}}}`))
	if err != nil {
		t.Fatalf("get_channel call: %v", err)
	}

	snap := srv.Diagnostics()
	if snap.TotalCalls != 2 || snap.TotalErrors != 1 || snap.LastCallAt == nil {
		t.Fatalf("unexpected totals: %+v", snap)
	}
	if len(snap.RegisteredTools) == 0 || len(snap.RegisteredResources) == 0 || len(snap.RegisteredPrompts) == 0 {
		t.Fatalf("expected non-empty registered capability names: %+v", snap)
	}

	encoded, err := json.Marshal(snap)
	if err != nil {
		t.Fatalf("marshal diagnostics: %v", err)
	}
	text := string(encoded)
	for _, leak := range []string{mcpSecret, "secret-should-not-appear", "super-secret-arg-value"} {
		if strings.Contains(text, leak) {
			t.Fatalf("diagnostics leaked %q: %s", leak, text)
		}
	}

	byName := make(map[string]ToolCallStats, len(snap.ToolStats))
	for _, st := range snap.ToolStats {
		byName[st.Name] = st
	}
	if byName["server_info"].Calls != 1 || byName["server_info"].Errors != 0 {
		t.Fatalf("unexpected server_info stats: %+v", byName["server_info"])
	}
	if byName["get_channel"].Calls != 1 || byName["get_channel"].Errors != 1 {
		t.Fatalf("unexpected get_channel stats: %+v", byName["get_channel"])
	}
}
