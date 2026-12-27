package mcp

import (
	"encoding/json"
	"strings"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/message"
)

func TestChannelMessageMCPToolsAndNoDMLeak(t *testing.T) {
	cfg := config.Config{
		LiveKitURL:       "ws://localhost:7880",
		LiveKitAPIKey:    "devkey",
		LiveKitAPISecret: "secret-test",
		ServerName:       "Mumbo",
		ServerVersion:    "0.1.0",
		ProtocolVersion:  "1",
		TokenTTL:         time.Hour,
		MCPEnabled:       true,
		MCPPath:          "/mcp",
	}
	chStore := channel.NewStore()
	minter, _ := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	evLog := events.NewLog(64)
	msgStore := message.NewMemoryStore()

	// Seed a private DM that MUST never appear via MCP channel message tools.
	secretDM := "private-dm-never-leak-via-mcp"
	if _, _, err := msgStore.Create(message.CreateInput{
		ClientMsgID:       "00000000-0000-4000-8000-000000000001",
		Scope:             message.ScopeDirect,
		SenderIdentity:    "alice",
		RecipientIdentity: "bob",
		Body:              secretDM,
	}); err != nil {
		t.Fatal(err)
	}

	var published []message.Message
	srv := NewMumboServer(cfg, chStore, minter, evLog, events.NewPresenceStore())
	srv.SetDependencies(Dependencies{
		Messages: msgStore,
		OnMessageCreated: func(msg message.Message) {
			published = append(published, msg)
		},
	})

	// Send public channel message via MCP.
	sendReq := `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"send_channel_message","arguments":{"channel_id":"root","client_msg_id":"00000000-0000-4000-8000-000000000002","sender_identity":"alice","body":"mcp public hello","format":"plain"}}}`
	resp, ok := callRPC(t, srv, sendReq)
	if !ok || resp.Error != nil {
		t.Fatalf("send_channel_message failed: %+v", resp)
	}
	if len(published) != 1 || published[0].Body != "mcp public hello" {
		t.Fatalf("expected OnMessageCreated callback once, got %+v", published)
	}

	// Duplicate send_channel_message is deduplicated and does not re-emit.
	resp, ok = callRPC(t, srv, sendReq)
	if !ok || resp.Error != nil {
		t.Fatalf("duplicate send_channel_message failed: %+v", resp)
	}
	if len(published) != 1 {
		t.Fatalf("expected no duplicate callback, got %d", len(published))
	}

	// List channel messages returns public message and never the private DM.
	listReq := `{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_channel_messages","arguments":{"channel_id":"root","limit":10}}}`
	resp, ok = callRPC(t, srv, listReq)
	if !ok || resp.Error != nil {
		t.Fatalf("list_channel_messages failed: %+v", resp)
	}
	raw, _ := json.Marshal(resp.Result)
	if !strings.Contains(string(raw), "mcp public hello") {
		t.Fatalf("expected public message in result: %s", raw)
	}
	if strings.Contains(string(raw), secretDM) {
		t.Fatalf("MCP leaked private DM body: %s", raw)
	}

	// Raw HTML is rejected.
	badReq := `{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"send_channel_message","arguments":{"channel_id":"root","client_msg_id":"00000000-0000-4000-8000-000000000003","sender_identity":"alice","body":"<script>x</script>"}}}`
	resp, ok = callRPC(t, srv, badReq)
	if !ok || resp.Error != nil {
		t.Fatalf("unexpected RPC error: %+v", resp)
	}
	resBytes, _ := json.Marshal(resp.Result)
	if !strings.Contains(string(resBytes), `"isError":true`) {
		t.Fatalf("expected tool error for raw HTML, got %s", resBytes)
	}

	// Event log must not contain message body.
	for _, entry := range evLog.List("message_created", 10) {
		eb, _ := json.Marshal(entry)
		if strings.Contains(string(eb), "mcp public hello") || strings.Contains(string(eb), secretDM) {
			t.Fatalf("event log leaked message body: %s", eb)
		}
	}
}
