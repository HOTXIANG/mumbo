package mcp

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/audit"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/message"
	"github.com/mumbo-org/mumbo/server/internal/policy"
	"github.com/mumbo-org/mumbo/server/internal/presence"
)

func TestMessagingReadCursorTypingAndPublicStatusTools(t *testing.T) {
	cfg := config.Config{
		LiveKitURL:            "ws://127.0.0.1:7880",
		LiveKitAPIKey:         "devkey",
		LiveKitAPISecret:      "secret-test",
		ServerName:            "Mumbo",
		ServerVersion:         "0.2.0",
		ProtocolVersion:       "1",
		TokenTTL:              time.Hour,
		MCPEnabled:            true,
		MCPPath:               "/mcp",
		MCPAllowDebugTools:    false,
		MCPAllowAdminTools:    false,
		ServerLoopbackEnabled: true,
	}
	chStore := channel.NewStore()
	childCh, err := chStore.Create(channel.CreateRequest{Name: "Ops", ParentID: "root"})
	if err != nil {
		t.Fatal(err)
	}
	minter, _ := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	evLog := events.NewLog(128)
	auditStore := audit.NewMemoryStore()
	policyStore := policy.NewMemoryStore()
	msgStore := message.NewMemoryStore()
	tracker := presence.NewTracker()
	mcpPres := events.NewPresenceStoreWithBackend(tracker)
	mcpPres.ApplyWebhook("participant_joined", "mumbo-root", "alice", "Alice")
	mcpPres.ApplyWebhook("participant_joined", "mumbo-loopback-abc", "loopback-bot", "Loop")

	srv := NewMumboServer(cfg, chStore, minter, evLog, mcpPres)

	// Nil typing handler returns clean tool error.
	srv.SetDependencies(Dependencies{
		Messages:        msgStore,
		Audit:           auditStore,
		Policy:          policyStore,
		PresenceTracker: tracker,
		AuthMode:        "open",
		AllowAnonymous:  true,
	})
	nilTyping := callToolJSON(t, srv, "set_channel_typing", map[string]any{
		"channel_id": "root",
		"identity":   "alice",
		"is_typing":  true,
	})
	if !nilTyping.IsError || !strings.Contains(nilTyping.Content[0].Text, "not configured") {
		t.Fatalf("expected clean error when SetChannelTyping is nil, got %+v", nilTyping)
	}

	var created []message.Message
	var readCursorEvents []string
	var typingCalls []string
	expTime := time.Now().UTC().Add(6 * time.Second)
	srv.SetDependencies(Dependencies{
		Messages:        msgStore,
		Audit:           auditStore,
		Policy:          policyStore,
		PresenceTracker: tracker,
		AuthMode:        "passphrase",
		AllowAnonymous:  false,
		OnMessageCreated: func(msg message.Message) {
			created = append(created, msg)
		},
		OnReadCursorUpdated: func(channelID, identity, lastReadID string) {
			readCursorEvents = append(readCursorEvents, channelID+":"+identity+":"+lastReadID)
		},
		SetChannelTyping: func(channelID, identity string, isTyping bool) (*time.Time, bool, error) {
			typingCalls = append(typingCalls, fmt.Sprintf("%s:%s:%v", channelID, identity, isTyping))
			if isTyping {
				return &expTime, true, nil
			}
			return nil, true, nil
		},
	})

	// server_info includes auth_mode, server_loopback_enabled, mcp.admin_tools.
	infoRes := callToolJSON(t, srv, "server_info", map[string]any{})
	if infoRes.IsError {
		t.Fatalf("server_info failed: %+v", infoRes)
	}
	for _, field := range []string{`"server_loopback_enabled": true`, `"auth_mode": "passphrase"`, `"admin_tools": false`} {
		if !strings.Contains(infoRes.Content[0].Text, field) {
			t.Fatalf("server_info missing %s: %s", field, infoRes.Content[0].Text)
		}
	}

	// get_public_status excludes loopback participant and reflects allow_anonymous + auth_mode.
	statusRes := callToolJSON(t, srv, "get_public_status", map[string]any{})
	if statusRes.IsError {
		t.Fatalf("get_public_status failed: %+v", statusRes)
	}
	var statusPayload struct {
		Status                string `json:"status"`
		Version               string `json:"version"`
		ChannelCount          int    `json:"channel_count"`
		ActiveUsers           int    `json:"active_users"`
		AllowAnonymous        bool   `json:"allow_anonymous"`
		ServerLoopbackEnabled bool   `json:"server_loopback_enabled"`
		AuthMode              string `json:"auth_mode"`
		ServerTime            string `json:"server_time"`
	}
	if err := json.Unmarshal([]byte(statusRes.Content[0].Text), &statusPayload); err != nil {
		t.Fatal(err)
	}
	if statusPayload.Status != "ok" || statusPayload.ChannelCount != 2 || statusPayload.ActiveUsers != 1 || statusPayload.AllowAnonymous || !statusPayload.ServerLoopbackEnabled || statusPayload.AuthMode != "passphrase" || statusPayload.ServerTime == "" {
		t.Fatalf("unexpected status payload: %+v", statusPayload)
	}

	// broadcast_tree_message + idempotency.
	secretTreeBody := "sensitive-tree-broadcast-body-98765"
	bcArgs := map[string]any{
		"channel_id":      "root",
		"client_msg_id":   "10000000-0000-4000-8000-000000000001",
		"sender_identity": "alice",
		"body":            secretTreeBody,
		"format":          "plain",
	}
	bcRes := callToolJSON(t, srv, "broadcast_tree_message", bcArgs)
	if bcRes.IsError {
		t.Fatalf("broadcast_tree_message failed: %+v", bcRes)
	}
	var bcOut struct {
		RootChannelID string            `json:"root_channel_id"`
		ChannelIDs    []string          `json:"channel_ids"`
		Messages      []message.Message `json:"messages"`
		Count         int               `json:"count"`
		Deduplicated  bool              `json:"deduplicated"`
	}
	if err := json.Unmarshal([]byte(bcRes.Content[0].Text), &bcOut); err != nil {
		t.Fatal(err)
	}
	if bcOut.RootChannelID != "root" || bcOut.Count != 2 || bcOut.Deduplicated || len(created) != 2 {
		t.Fatalf("unexpected broadcast output: %+v created=%d", bcOut, len(created))
	}

	bcDup := callToolJSON(t, srv, "broadcast_tree_message", bcArgs)
	if bcDup.IsError || !strings.Contains(bcDup.Content[0].Text, `"deduplicated": true`) || len(created) != 2 {
		t.Fatalf("expected deduplicated broadcast without re-emitting: %+v created=%d", bcDup, len(created))
	}

	// Read cursor tools: get -> set -> repeat set (no second callback) -> list.
	rootMsgID := ""
	for _, m := range bcOut.Messages {
		if m.ChannelID == "root" {
			rootMsgID = m.ID
			break
		}
	}
	getCur := callToolJSON(t, srv, "get_channel_read_cursor", map[string]any{"channel_id": "root", "identity": "bob"})
	if getCur.IsError || !strings.Contains(getCur.Content[0].Text, `"unread_count": 1`) {
		t.Fatalf("expected unread_count=1 before reading, got %+v", getCur)
	}
	setCur := callToolJSON(t, srv, "set_channel_read_cursor", map[string]any{
		"channel_id":           "root",
		"identity":             "bob",
		"last_read_message_id": rootMsgID,
	})
	if setCur.IsError || !strings.Contains(setCur.Content[0].Text, `"unread_count": 0`) {
		t.Fatalf("expected unread_count=0 after set_channel_read_cursor, got %+v", setCur)
	}
	setCur2 := callToolJSON(t, srv, "set_channel_read_cursor", map[string]any{
		"channel_id":           "root",
		"identity":             "bob",
		"last_read_message_id": rootMsgID,
	})
	if setCur2.IsError || len(readCursorEvents) != 1 || readCursorEvents[0] != "root:bob:"+rootMsgID {
		t.Fatalf("expected single read cursor callback, got %+v", readCursorEvents)
	}
	listCursors := callToolJSON(t, srv, "list_channel_read_cursors", map[string]any{"channel_id": "root"})
	if listCursors.IsError || !strings.Contains(listCursors.Content[0].Text, `"total_readers": 1`) {
		t.Fatalf("unexpected list_channel_read_cursors result: %+v", listCursors)
	}

	// set_channel_typing on child channel.
	typOn := callToolJSON(t, srv, "set_channel_typing", map[string]any{"channel_id": childCh.ID, "identity": "alice", "is_typing": true})
	if typOn.IsError || !strings.Contains(typOn.Content[0].Text, `"expires_at"`) {
		t.Fatalf("unexpected set_channel_typing true result: %+v", typOn)
	}
	typOff := callToolJSON(t, srv, "set_channel_typing", map[string]any{"channel_id": childCh.ID, "identity": "alice", "is_typing": false})
	if typOff.IsError || len(typingCalls) != 2 {
		t.Fatalf("unexpected set_channel_typing false result: %+v calls=%+v", typOff, typingCalls)
	}

	// Verify subtree size cap enforcement.
	for i := 0; i < message.MaxTreeBroadcastChannels; i++ {
		if _, err := chStore.Create(channel.CreateRequest{Name: fmt.Sprintf("Sub-%02d", i), ParentID: childCh.ID}); err != nil {
			t.Fatal(err)
		}
	}
	tooLarge := callToolJSON(t, srv, "broadcast_tree_message", map[string]any{
		"channel_id":      "root",
		"client_msg_id":   "10000000-0000-4000-8000-000000000002",
		"sender_identity": "alice",
		"body":            "too wide",
	})
	if !tooLarge.IsError || !strings.Contains(tooLarge.Content[0].Text, "tree_too_large") {
		t.Fatalf("expected tree_too_large error, got %+v", tooLarge)
	}

	// Verify e2e_messaging_and_dm_verification prompt exists and returns non-empty messages.
	resp, ok := callRPC(t, srv, `{"jsonrpc":"2.0","id":77,"method":"prompts/get","params":{"name":"e2e_messaging_and_dm_verification"}}`)
	if !ok || resp.Error != nil {
		t.Fatalf("prompts/get e2e_messaging_and_dm_verification failed: %+v", resp)
	}
	prBytes, _ := json.Marshal(resp.Result)
	if !strings.Contains(string(prBytes), "broadcast_tree_message") {
		t.Fatalf("unexpected prompt payload: %s", prBytes)
	}

	// Ensure zero message body leakage in eventLog and audit log.
	assertNoLeakInLogs(t, evLog, auditStore, secretTreeBody, "too wide")
}

func TestDirectMessageAdminMCPToolsAndZeroLeak(t *testing.T) {
	cfg := config.Config{
		LiveKitURL:         "ws://127.0.0.1:7880",
		LiveKitAPIKey:      "devkey",
		LiveKitAPISecret:   "secret-test",
		ServerName:         "Mumbo Admin",
		ServerVersion:      "0.2.0",
		ProtocolVersion:    "1",
		TokenTTL:           time.Hour,
		MCPEnabled:         true,
		MCPPath:            "/mcp",
		MCPAllowDebugTools: false,
		MCPAllowAdminTools: true,
	}
	chStore := channel.NewStore()
	minter, _ := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	evLog := events.NewLog(128)
	auditStore := audit.NewMemoryStore()
	msgStore := message.NewMemoryStore()
	srv := NewMumboServer(cfg, chStore, minter, evLog, events.NewPresenceStore())

	// Nil SetDirectTyping returns clean tool error.
	srv.SetDependencies(Dependencies{Messages: msgStore, Audit: auditStore})
	nilDT := callToolJSON(t, srv, "set_direct_typing", map[string]any{
		"sender_identity": "alice",
		"peer_identity":   "bob",
	})
	if !nilDT.IsError || !strings.Contains(nilDT.Content[0].Text, "not configured") {
		t.Fatalf("expected clean error when SetDirectTyping is nil, got %+v", nilDT)
	}

	var dmCreated, dmUpdated, dmDeleted []message.Message
	var dmReactions []string
	var dmTypingCalls []string
	expTime := time.Now().UTC().Add(6 * time.Second)
	srv.SetDependencies(Dependencies{
		Messages: msgStore,
		Audit:    auditStore,
		OnDirectMessageCreated: func(msg message.Message) {
			dmCreated = append(dmCreated, msg)
		},
		OnDirectMessageUpdated: func(msg message.Message) {
			dmUpdated = append(dmUpdated, msg)
		},
		OnDirectMessageDeleted: func(msg message.Message) {
			dmDeleted = append(dmDeleted, msg)
		},
		OnDirectReactionsUpdated: func(msg message.Message, emoji string, count int, actor, action string) {
			dmReactions = append(dmReactions, fmt.Sprintf("%s:%s:%d:%s:%s", msg.ID, emoji, count, actor, action))
		},
		SetDirectTyping: func(sender, peer string, isTyping bool) (*time.Time, bool, error) {
			dmTypingCalls = append(dmTypingCalls, fmt.Sprintf("%s->%s:%v", sender, peer, isTyping))
			if isTyping {
				return &expTime, true, nil
			}
			return nil, true, nil
		},
	})

	secretDMBody := "top-secret-dm-body-alpha-42"
	secretDMEdit := "top-secret-dm-edit-beta-99"
	secretQuery := "alpha-42"

	// 1. send_direct_message + idempotency.
	sendArgs := map[string]any{
		"client_msg_id":      "20000000-0000-4000-8000-000000000001",
		"sender_identity":    "alice",
		"recipient_identity": "bob",
		"body":               secretDMBody,
		"format":             "plain",
	}
	sendRes := callToolJSON(t, srv, "send_direct_message", sendArgs)
	if sendRes.IsError {
		t.Fatalf("send_direct_message failed: %+v", sendRes)
	}
	var sendOut struct {
		Message      message.Message `json:"message"`
		Deduplicated bool            `json:"deduplicated"`
	}
	if err := json.Unmarshal([]byte(sendRes.Content[0].Text), &sendOut); err != nil {
		t.Fatal(err)
	}
	if sendOut.Deduplicated || len(dmCreated) != 1 || sendOut.Message.Scope != message.ScopeDirect {
		t.Fatalf("unexpected send_direct_message output: %+v", sendOut)
	}
	dmID := sendOut.Message.ID

	sendDup := callToolJSON(t, srv, "send_direct_message", sendArgs)
	if sendDup.IsError || !strings.Contains(sendDup.Content[0].Text, `"deduplicated": true`) || len(dmCreated) != 1 {
		t.Fatalf("expected deduplicated DM send, got %+v created=%d", sendDup, len(dmCreated))
	}

	// 2. list_direct_conversations & list_direct_messages.
	convs := callToolJSON(t, srv, "list_direct_conversations", map[string]any{"identity": "bob"})
	if convs.IsError || !strings.Contains(convs.Content[0].Text, `"peer_identity": "alice"`) || !strings.Contains(convs.Content[0].Text, `"unread_count": 1`) {
		t.Fatalf("unexpected list_direct_conversations: %+v", convs)
	}
	msgs := callToolJSON(t, srv, "list_direct_messages", map[string]any{"identity_a": "alice", "identity_b": "bob"})
	if msgs.IsError || !strings.Contains(msgs.Content[0].Text, secretDMBody) {
		t.Fatalf("unexpected list_direct_messages: %+v", msgs)
	}

	// 3. search_direct_messages (rejects third-party `from`).
	searchBad := callToolJSON(t, srv, "search_direct_messages", map[string]any{
		"identity_a": "alice",
		"identity_b": "bob",
		"q":          secretQuery,
		"from":       "eve",
	})
	if !searchBad.IsError {
		t.Fatalf("expected third-party from filter to fail, got %+v", searchBad)
	}
	searchRes := callToolJSON(t, srv, "search_direct_messages", map[string]any{
		"identity_a": "alice",
		"identity_b": "bob",
		"q":          secretQuery,
	})
	if searchRes.IsError || !strings.Contains(searchRes.Content[0].Text, dmID) {
		t.Fatalf("unexpected search_direct_messages: %+v", searchRes)
	}

	// 4. get_direct_read_cursor & set_direct_read_cursor.
	getDC := callToolJSON(t, srv, "get_direct_read_cursor", map[string]any{"identity": "bob", "peer_identity": "alice"})
	if getDC.IsError || !strings.Contains(getDC.Content[0].Text, `"unread_count": 1`) {
		t.Fatalf("unexpected get_direct_read_cursor: %+v", getDC)
	}
	setDC := callToolJSON(t, srv, "set_direct_read_cursor", map[string]any{
		"identity":             "bob",
		"peer_identity":        "alice",
		"last_read_message_id": dmID,
	})
	if setDC.IsError || !strings.Contains(setDC.Content[0].Text, `"unread_count": 0`) || !strings.Contains(setDC.Content[0].Text, `"advanced": true`) {
		t.Fatalf("unexpected set_direct_read_cursor: %+v", setDC)
	}

	// 5. set_direct_typing (rejects self typing).
	selfDT := callToolJSON(t, srv, "set_direct_typing", map[string]any{"sender_identity": "alice", "peer_identity": "alice"})
	if !selfDT.IsError {
		t.Fatalf("expected error for self direct typing, got %+v", selfDT)
	}
	dtOn := callToolJSON(t, srv, "set_direct_typing", map[string]any{"sender_identity": "alice", "peer_identity": "bob", "is_typing": true})
	if dtOn.IsError || !strings.Contains(dtOn.Content[0].Text, `"expires_at"`) || len(dmTypingCalls) != 1 {
		t.Fatalf("unexpected set_direct_typing: %+v", dtOn)
	}

	// 6. add_direct_reaction & remove_direct_reaction (rejects third-party actor).
	badRx := callToolJSON(t, srv, "add_direct_reaction", map[string]any{
		"identity_a": "alice",
		"identity_b": "bob",
		"message_id": dmID,
		"identity":   "eve",
		"emoji":      "👍",
	})
	if !badRx.IsError {
		t.Fatalf("expected third-party reaction actor to fail, got %+v", badRx)
	}
	addRx := callToolJSON(t, srv, "add_direct_reaction", map[string]any{
		"identity_a": "alice",
		"identity_b": "bob",
		"message_id": dmID,
		"identity":   "bob",
		"emoji":      "👍",
	})
	if addRx.IsError || len(dmReactions) != 1 || dmReactions[0] != dmID+":👍:1:bob:added" {
		t.Fatalf("unexpected add_direct_reaction: %+v callbacks=%+v", addRx, dmReactions)
	}
	remRx := callToolJSON(t, srv, "remove_direct_reaction", map[string]any{
		"identity_a": "alice",
		"identity_b": "bob",
		"message_id": dmID,
		"identity":   "bob",
		"emoji":      "👍",
	})
	if remRx.IsError || len(dmReactions) != 2 || dmReactions[1] != dmID+":👍:0:bob:removed" {
		t.Fatalf("unexpected remove_direct_reaction: %+v callbacks=%+v", remRx, dmReactions)
	}

	// 7. update_direct_message.
	updRes := callToolJSON(t, srv, "update_direct_message", map[string]any{
		"identity_a": "alice",
		"identity_b": "bob",
		"message_id": dmID,
		"body":       secretDMEdit,
	})
	if updRes.IsError || !strings.Contains(updRes.Content[0].Text, secretDMEdit) || len(dmUpdated) != 1 {
		t.Fatalf("unexpected update_direct_message: %+v", updRes)
	}

	// 8. delete_direct_message (idempotent).
	delRes := callToolJSON(t, srv, "delete_direct_message", map[string]any{
		"identity_a": "alice",
		"identity_b": "bob",
		"message_id": dmID,
	})
	if delRes.IsError || !strings.Contains(delRes.Content[0].Text, `"already_deleted": false`) || strings.Contains(delRes.Content[0].Text, secretDMEdit) || len(dmDeleted) != 1 {
		t.Fatalf("unexpected delete_direct_message: %+v", delRes)
	}
	delDup := callToolJSON(t, srv, "delete_direct_message", map[string]any{
		"identity_a": "alice",
		"identity_b": "bob",
		"message_id": dmID,
	})
	if delDup.IsError || !strings.Contains(delDup.Content[0].Text, `"already_deleted": true`) || len(dmDeleted) != 1 {
		t.Fatalf("expected idempotent delete_direct_message, got %+v deleted=%d", delDup, len(dmDeleted))
	}

	// Ensure zero DM bodies or search queries leaked into eventLog or auditStore.
	assertNoLeakInLogs(t, evLog, auditStore, secretDMBody, secretDMEdit, secretQuery)
}

func assertNoLeakInLogs(t *testing.T, evLog *events.Log, auditStore audit.Store, needles ...string) {
	t.Helper()
	evRaw, _ := json.Marshal(evLog.List("", events.DefaultLogCapacity))
	for _, needle := range needles {
		if needle != "" && strings.Contains(string(evRaw), needle) {
			t.Fatalf("eventLog leaked forbidden text %q", needle)
		}
	}
	page, err := auditStore.Query(context.Background(), audit.Query{Limit: 100})
	if err != nil {
		t.Fatalf("auditStore.Query failed: %v", err)
	}
	auditRaw, _ := json.Marshal(page.Entries)
	for _, needle := range needles {
		if needle != "" && strings.Contains(string(auditRaw), needle) {
			t.Fatalf("auditStore leaked forbidden text %q", needle)
		}
	}
}
