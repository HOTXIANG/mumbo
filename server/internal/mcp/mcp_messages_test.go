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

	// Capture public message ID and DM ID.
	dmList, err := msgStore.ListDirectMessages("alice", "bob", message.ListOptions{})
	if err != nil || len(dmList.Messages) != 1 {
		t.Fatalf("ListDirectMessages failed: %+v err=%v", dmList, err)
	}
	dmID := dmList.Messages[0].ID
	chList, err := msgStore.ListChannelMessages("root", message.ListOptions{})
	if err != nil || len(chList.Messages) != 1 {
		t.Fatalf("ListChannelMessages failed: %+v err=%v", chList, err)
	}
	pubID := chList.Messages[0].ID

	var updatedEvents, deletedEvents []message.Message
	var reactionEvents []string
	srv.SetDependencies(Dependencies{
		Messages:         msgStore,
		OnMessageCreated: func(msg message.Message) { published = append(published, msg) },
		OnMessageUpdated: func(msg message.Message) { updatedEvents = append(updatedEvents, msg) },
		OnMessageDeleted: func(msg message.Message) { deletedEvents = append(deletedEvents, msg) },
		OnMessageReactionsUpdated: func(msg message.Message, emoji string, count int, actor, action string) {
			reactionEvents = append(reactionEvents, msg.ID+":"+emoji+":"+actor+":"+action)
		},
	})

	// Add and remove reaction via MCP (idempotent, never leaks to DM).
	addRxReq := `{"jsonrpc":"2.0","id":20,"method":"tools/call","params":{"name":"add_channel_reaction","arguments":{"channel_id":"root","message_id":"` + pubID + `","identity":"alice","emoji":"👍"}}}`
	resp, ok = callRPC(t, srv, addRxReq)
	if !ok || resp.Error != nil {
		t.Fatalf("add_channel_reaction failed: %+v", resp)
	}
	resp, ok = callRPC(t, srv, addRxReq)
	if !ok || resp.Error != nil {
		t.Fatalf("duplicate add_channel_reaction failed: %+v", resp)
	}
	if len(reactionEvents) != 1 || reactionEvents[0] != pubID+":👍:alice:added" {
		t.Fatalf("expected exactly one added reaction callback, got %+v", reactionEvents)
	}
	addDMRxReq := `{"jsonrpc":"2.0","id":21,"method":"tools/call","params":{"name":"add_channel_reaction","arguments":{"channel_id":"root","message_id":"` + dmID + `","identity":"alice","emoji":"👍"}}}`
	resp, ok = callRPC(t, srv, addDMRxReq)
	if !ok || resp.Error != nil {
		t.Fatalf("unexpected RPC error: %+v", resp)
	}
	raw, _ = json.Marshal(resp.Result)
	if !strings.Contains(string(raw), `"isError":true`) {
		t.Fatalf("expected tool error when reacting to DM via MCP, got %s", raw)
	}
	remRxReq := `{"jsonrpc":"2.0","id":22,"method":"tools/call","params":{"name":"remove_channel_reaction","arguments":{"channel_id":"root","message_id":"` + pubID + `","identity":"alice","emoji":"👍"}}}`
	resp, ok = callRPC(t, srv, remRxReq)
	if !ok || resp.Error != nil {
		t.Fatalf("remove_channel_reaction failed: %+v", resp)
	}
	if len(reactionEvents) != 2 || reactionEvents[1] != pubID+":👍:alice:removed" {
		t.Fatalf("expected removed reaction callback, got %+v", reactionEvents)
	}

	// Update channel message via MCP.
	updReq := `{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"update_channel_message","arguments":{"channel_id":"root","message_id":"` + pubID + `","body":"mcp edited hello","mention_identities":["bob"]}}}`
	resp, ok = callRPC(t, srv, updReq)
	if !ok || resp.Error != nil {
		t.Fatalf("update_channel_message failed: %+v", resp)
	}
	raw, _ = json.Marshal(resp.Result)
	if !strings.Contains(string(raw), "mcp edited hello") || strings.Contains(string(raw), `"isError":true`) {
		t.Fatalf("unexpected update_channel_message result: %s", raw)
	}
	if len(updatedEvents) != 1 || updatedEvents[0].EditedAt == nil {
		t.Fatalf("expected OnMessageUpdated callback once with edited_at, got %+v", updatedEvents)
	}

	// MCP must never edit or delete direct messages.
	updDMReq := `{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"update_channel_message","arguments":{"channel_id":"root","message_id":"` + dmID + `","body":"hack"}}}`
	resp, ok = callRPC(t, srv, updDMReq)
	if !ok || resp.Error != nil {
		t.Fatalf("unexpected RPC error: %+v", resp)
	}
	raw, _ = json.Marshal(resp.Result)
	if !strings.Contains(string(raw), `"isError":true`) {
		t.Fatalf("expected tool error when editing DM via MCP, got %s", raw)
	}
	delDMReq := `{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"delete_channel_message","arguments":{"channel_id":"root","message_id":"` + dmID + `"}}}`
	resp, ok = callRPC(t, srv, delDMReq)
	if !ok || resp.Error != nil {
		t.Fatalf("unexpected RPC error: %+v", resp)
	}
	raw, _ = json.Marshal(resp.Result)
	if !strings.Contains(string(raw), `"isError":true`) {
		t.Fatalf("expected tool error when deleting DM via MCP, got %s", raw)
	}

	// Delete channel message via MCP, then repeat delete (idempotent, no second callback).
	delReq := `{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"delete_channel_message","arguments":{"channel_id":"root","message_id":"` + pubID + `"}}}`
	resp, ok = callRPC(t, srv, delReq)
	if !ok || resp.Error != nil {
		t.Fatalf("delete_channel_message failed: %+v", resp)
	}
	raw, _ = json.Marshal(resp.Result)
	if strings.Contains(string(raw), "mcp edited hello") || !strings.Contains(string(raw), `"already_deleted":false`) {
		t.Fatalf("unexpected delete_channel_message result: %s", raw)
	}
	resp, ok = callRPC(t, srv, delReq)
	if !ok || resp.Error != nil {
		t.Fatalf("repeat delete_channel_message failed: %+v", resp)
	}
	raw, _ = json.Marshal(resp.Result)
	if !strings.Contains(string(raw), `"already_deleted":true`) {
		t.Fatalf("expected already_deleted=true on repeat delete, got %s", raw)
	}
	if len(deletedEvents) != 1 || deletedEvents[0].DeletedAt == nil {
		t.Fatalf("expected OnMessageDeleted callback exactly once, got %+v", deletedEvents)
	}

	// Event log must never leak edited/deleted bodies.
	for _, evType := range []string{"message_updated", "message_deleted"} {
		for _, entry := range evLog.List(evType, 10) {
			eb, _ := json.Marshal(entry)
			if strings.Contains(string(eb), "mcp edited hello") || strings.Contains(string(eb), "mcp public hello") || strings.Contains(string(eb), secretDM) {
				t.Fatalf("event log %s leaked message body: %s", evType, eb)
			}
		}
	}

	// Search channel messages via MCP: literal matching, deleted exclusion, and no DM leak.
	if _, _, err := msgStore.Create(message.CreateInput{
		ClientMsgID:    "00000000-0000-4000-8000-000000000099",
		Scope:          message.ScopeChannel,
		ChannelID:      "root",
		SenderIdentity: "alice",
		Body:           `MCP 中文 100% foo_bar C:\ok`,
	}); err != nil {
		t.Fatal(err)
	}
	searchReq := `{"jsonrpc":"2.0","id":30,"method":"tools/call","params":{"name":"search_channel_messages","arguments":{"channel_id":"root","q":"中文 100%"}}}`
	resp, ok = callRPC(t, srv, searchReq)
	if !ok || resp.Error != nil {
		t.Fatalf("search_channel_messages failed: %+v", resp)
	}
	raw, _ = json.Marshal(resp.Result)
	if !strings.Contains(string(raw), `100%`) || strings.Contains(string(raw), secretDM) {
		t.Fatalf("unexpected search_channel_messages result: %s", raw)
	}
	searchDMReq := `{"jsonrpc":"2.0","id":31,"method":"tools/call","params":{"name":"search_channel_messages","arguments":{"channel_id":"root","q":"private-dm-never-leak"}}}`
	resp, ok = callRPC(t, srv, searchDMReq)
	if !ok || resp.Error != nil {
		t.Fatalf("search_channel_messages DM leak check failed: %+v", resp)
	}
	raw, _ = json.Marshal(resp.Result)
	if strings.Contains(string(raw), secretDM) {
		t.Fatalf("search_channel_messages leaked private DM: %s", raw)
	}
	for _, entry := range evLog.List("", 100) {
		eb, _ := json.Marshal(entry)
		if strings.Contains(string(eb), "private-dm-never-leak") {
			t.Fatalf("event log leaked search query: %s", eb)
		}
	}
}
