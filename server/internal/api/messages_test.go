package api

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/HOTXIANG/mumbo/server/internal/channel"
	"github.com/HOTXIANG/mumbo/server/internal/config"
	"github.com/HOTXIANG/mumbo/server/internal/events"
	"github.com/HOTXIANG/mumbo/server/internal/livekit"
	"github.com/HOTXIANG/mumbo/server/internal/message"
	"github.com/HOTXIANG/mumbo/server/internal/policy"
)

func newMessageTestEnv(t *testing.T, msgRateLimit, treeRateLimit int) (http.Handler, *channel.Store, *livekit.Minter, *PublicEventHub, *events.Log, policy.Store, *bytes.Buffer) {
	t.Helper()
	var logBuf bytes.Buffer
	logger := slog.New(slog.NewTextHandler(&logBuf, nil))
	cfg := config.Config{
		ListenAddr:                   ":0",
		LiveKitURL:                   "ws://localhost:7880",
		LiveKitAPIKey:                "devkey",
		LiveKitAPISecret:             "secret-test-key",
		ServerName:                   "Mumbo",
		ServerVersion:                "0.1.0",
		ProtocolVersion:              "1",
		TokenTTL:                     time.Hour,
		MessageRateLimitPerMin:       msgRateLimit,
		TreeBroadcastRateLimitPerMin: treeRateLimit,
	}
	chStore := channel.NewStore()
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	hub := NewPublicEventHub(64)
	evLog := events.NewLog(128)
	polStore := policy.NewMemoryStore()
	msgStore := message.NewMemoryStore()

	h := NewHandlerWithOptions(
		cfg,
		chStore,
		minter,
		minter,
		logger,
		WithPublicEventHub(hub),
		WithEventLog(evLog),
		WithPolicyStore(polStore),
		WithMessageStore(msgStore),
	)
	return h, chStore, minter, hub, evLog, polStore, &logBuf
}

func mintBearerForTest(t *testing.T, minter *livekit.Minter, identity, room string) string {
	t.Helper()
	res, err := minter.MintJoinToken(livekit.TokenRequest{
		Identity:    identity,
		DisplayName: identity,
		RoomName:    room,
	})
	if err != nil {
		t.Fatalf("mint token for %s: %v", identity, err)
	}
	return "Bearer " + res.Token
}

func uuidForTest(n int) string {
	return fmt.Sprintf("11111111-2222-4333-8444-%012d", n)
}

func TestChannelMessagesPaginationDedupSSEAndValidation(t *testing.T) {
	h, chStore, minter, hub, evLog, polStore, _ := newMessageTestEnv(t, 60, 6)
	_, _, sub := hub.subscribeWithReplay(0, 16, []string{PublicEventMessageCreated})
	defer sub.close()

	child, err := chStore.Create(channel.CreateRequest{ParentID: channel.RootChannelID, Name: "Lobby"})
	if err != nil {
		t.Fatal(err)
	}
	aliceAuth := mintBearerForTest(t, minter, "alice", child.RoomName())

	// Missing auth -> 401.
	req := httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+child.ID+"/messages", strings.NewReader(`{"client_msg_id":"`+uuidForTest(1)+`","body":"hi"}`))
	w := httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 without auth, got %d: %s", w.Code, w.Body.String())
	}

	// Spoofed sender_identity -> 403.
	req = httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+child.ID+"/messages", strings.NewReader(`{"client_msg_id":"`+uuidForTest(1)+`","sender_identity":"bob","body":"spoof"}`))
	req.Header.Set("Authorization", aliceAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusForbidden {
		t.Fatalf("expected 403 for spoofed sender, got %d: %s", w.Code, w.Body.String())
	}

	// Raw HTML -> 400.
	req = httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+child.ID+"/messages", strings.NewReader(`{"client_msg_id":"`+uuidForTest(2)+`","body":"<script>alert(1)</script>"}`))
	req.Header.Set("Authorization", aliceAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 for raw HTML, got %d: %s", w.Code, w.Body.String())
	}

	// Oversized body -> 413.
	bigBody, _ := json.Marshal(map[string]any{
		"client_msg_id": uuidForTest(3),
		"body":          strings.Repeat("x", message.MaxBodyBytes+10),
	})
	req = httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+child.ID+"/messages", bytes.NewReader(bigBody))
	req.Header.Set("Authorization", aliceAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusRequestEntityTooLarge {
		t.Fatalf("expected 413 for oversize body, got %d: %s", w.Code, w.Body.String())
	}

	// Valid post -> 201 + SSE message_created.
	body1 := `{"client_msg_id":"` + uuidForTest(10) + `","body":"hello channel","format":"markdown"}`
	req = httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+child.ID+"/messages", strings.NewReader(body1))
	req.Header.Set("Authorization", aliceAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusCreated {
		t.Fatalf("expected 201, got %d: %s", w.Code, w.Body.String())
	}
	var mut messageMutationResponse
	if err := json.Unmarshal(w.Body.Bytes(), &mut); err != nil {
		t.Fatal(err)
	}
	if mut.Deduplicated || mut.Message.Body != "hello channel" {
		t.Fatalf("unexpected mutation response: %+v", mut)
	}

	select {
	case ev := <-sub.events:
		if ev.Type != PublicEventMessageCreated || ev.Message == nil || ev.Message.ID != mut.Message.ID {
			t.Fatalf("unexpected SSE event: %+v", ev)
		}
	case <-time.After(time.Second):
		t.Fatal("timed out waiting for message_created SSE event")
	}

	// Retry with same client_msg_id -> 200 deduplicated, no second SSE event.
	req = httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+child.ID+"/messages", strings.NewReader(body1))
	req.Header.Set("Authorization", aliceAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusOK {
		t.Fatalf("expected 200 on duplicate client_msg_id, got %d: %s", w.Code, w.Body.String())
	}
	var mut2 messageMutationResponse
	_ = json.Unmarshal(w.Body.Bytes(), &mut2)
	if !mut2.Deduplicated || mut2.Message.ID != mut.Message.ID {
		t.Fatalf("expected deduplicated original message, got %+v", mut2)
	}
	select {
	case ev := <-sub.events:
		t.Fatalf("unexpected duplicate SSE event: %+v", ev)
	default:
	}

	// Verify eventLog did NOT store raw message body.
	for _, entry := range evLog.List("message_created", 10) {
		raw, _ := json.Marshal(entry)
		if strings.Contains(string(raw), "hello channel") {
			t.Fatalf("eventLog leaked message body: %s", raw)
		}
	}

	// Post second message and test read cursor + unread calculation.
	req = httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+child.ID+"/messages", strings.NewReader(`{"client_msg_id":"`+uuidForTest(11)+`","body":"second message"}`))
	req.Header.Set("Authorization", aliceAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusCreated {
		t.Fatalf("expected 201 for second msg, got %d", w.Code)
	}

	req = httptest.NewRequest(http.MethodPut, "/api/v1/channels/"+child.ID+"/read-cursor", strings.NewReader(`{"last_read_message_id":"`+mut.Message.ID+`"}`))
	req.Header.Set("Authorization", aliceAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusOK {
		t.Fatalf("PUT read-cursor: got %d: %s", w.Code, w.Body.String())
	}
	var cur message.ReadCursor
	_ = json.Unmarshal(w.Body.Bytes(), &cur)
	if cur.UnreadCount != 1 || cur.LastReadMessageID != mut.Message.ID {
		t.Fatalf("unexpected cursor: %+v", cur)
	}

	// GET history with pagination + bearer token returns read_cursor.
	req = httptest.NewRequest(http.MethodGet, "/api/v1/channels/"+child.ID+"/messages?limit=1", nil)
	req.Header.Set("Authorization", aliceAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusOK {
		t.Fatalf("GET messages page1: got %d: %s", w.Code, w.Body.String())
	}
	var page1 messageListResponse
	_ = json.Unmarshal(w.Body.Bytes(), &page1)
	if !page1.HasMore || len(page1.Messages) != 1 || page1.Messages[0].Body != "second message" || page1.ReadCursor == nil || page1.ReadCursor.UnreadCount != 1 {
		t.Fatalf("unexpected page1: %+v", page1)
	}

	req = httptest.NewRequest(http.MethodGet, "/api/v1/channels/"+child.ID+"/messages?limit=1&before="+page1.NextCursor, nil)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusOK {
		t.Fatalf("GET messages page2: got %d: %s", w.Code, w.Body.String())
	}
	var page2 messageListResponse
	_ = json.Unmarshal(w.Body.Bytes(), &page2)
	if page2.HasMore || len(page2.Messages) != 1 || page2.Messages[0].Body != "hello channel" {
		t.Fatalf("unexpected page2: %+v", page2)
	}

	// Banned sender -> 403.
	if _, err := polStore.CreateBan(context.Background(), policy.CreateBanInput{Identity: "alice", Reason: "spam"}); err != nil {
		t.Fatal(err)
	}
	req = httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+child.ID+"/messages", strings.NewReader(`{"client_msg_id":"`+uuidForTest(12)+`","body":"blocked"}`))
	req.Header.Set("Authorization", aliceAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusForbidden {
		t.Fatalf("expected 403 for banned sender, got %d: %s", w.Code, w.Body.String())
	}

	// Banned user cannot read DMs or get/set read cursors -> 403.
	req = httptest.NewRequest(http.MethodGet, "/api/v1/direct-messages/bob", nil)
	req.Header.Set("Authorization", aliceAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusForbidden {
		t.Fatalf("expected 403 for banned user reading DMs, got %d: %s", w.Code, w.Body.String())
	}
	req = httptest.NewRequest(http.MethodGet, "/api/v1/channels/"+child.ID+"/read-cursor", nil)
	req.Header.Set("Authorization", aliceAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusForbidden {
		t.Fatalf("expected 403 for banned user reading cursor, got %d: %s", w.Code, w.Body.String())
	}
	req = httptest.NewRequest(http.MethodPut, "/api/v1/channels/"+child.ID+"/read-cursor", strings.NewReader(`{"last_read_message_id":"`+mut.Message.ID+`"}`))
	req.Header.Set("Authorization", aliceAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusForbidden {
		t.Fatalf("expected 403 for banned user setting cursor, got %d: %s", w.Code, w.Body.String())
	}
}

func TestDirectMessagesStrictAuthAndNoPublicLeak(t *testing.T) {
	h, _, minter, hub, evLog, _, logBuf := newMessageTestEnv(t, 60, 6)
	_, _, sub := hub.subscribeWithReplay(0, 16, nil)
	defer sub.close()

	aliceAuth := mintBearerForTest(t, minter, "alice", "mumbo-root")
	bobAuth := mintBearerForTest(t, minter, "bob", "mumbo-root")
	charlieAuth := mintBearerForTest(t, minter, "charlie", "mumbo-root")

	secretText := "top-secret-dm-payload-xyz987"
	req := httptest.NewRequest(http.MethodPost, "/api/v1/direct-messages/bob", strings.NewReader(`{"client_msg_id":"`+uuidForTest(50)+`","body":"`+secretText+`"}`))
	req.Header.Set("Authorization", aliceAuth)
	w := httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusCreated {
		t.Fatalf("alice->bob DM: got %d: %s", w.Code, w.Body.String())
	}

	// Bob can read Alice<->Bob.
	req = httptest.NewRequest(http.MethodGet, "/api/v1/direct-messages/alice", nil)
	req.Header.Set("Authorization", bobAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusOK || !strings.Contains(w.Body.String(), secretText) {
		t.Fatalf("bob should read DM: code=%d body=%s", w.Code, w.Body.String())
	}

	// Charlie calling GET /direct-messages/bob?peer=alice -> 403.
	req = httptest.NewRequest(http.MethodGet, "/api/v1/direct-messages/bob?peer=alice", nil)
	req.Header.Set("Authorization", charlieAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusForbidden {
		t.Fatalf("expected 403 for third-party peer query, got %d: %s", w.Code, w.Body.String())
	}

	// Charlie calling GET /direct-messages/bob with X-Mumbo-Identity: alice -> 403.
	req = httptest.NewRequest(http.MethodGet, "/api/v1/direct-messages/bob", nil)
	req.Header.Set("Authorization", charlieAuth)
	req.Header.Set("X-Mumbo-Identity", "alice")
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusForbidden {
		t.Fatalf("expected 403 for spoofed header, got %d: %s", w.Code, w.Body.String())
	}

	// Charlie calling GET /direct-messages/alice sees zero messages (never Alice<->Bob).
	req = httptest.NewRequest(http.MethodGet, "/api/v1/direct-messages/alice", nil)
	req.Header.Set("Authorization", charlieAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusOK || strings.Contains(w.Body.String(), secretText) {
		t.Fatalf("charlie must not see alice<->bob DM: code=%d body=%s", w.Code, w.Body.String())
	}

	// Public SSE hub must never receive DMs (even if explicitly passed).
	hub.PublishMessageCreated(message.Message{Scope: message.ScopeDirect, SenderIdentity: "alice", RecipientIdentity: "bob", Body: secretText}, "mumbo-root")
	select {
	case ev := <-sub.events:
		t.Fatalf("public SSE leaked direct message event: %+v", ev)
	default:
	}

	// Logs and event ring buffer must not contain DM body.
	if strings.Contains(logBuf.String(), secretText) {
		t.Fatalf("server log leaked DM body")
	}
	for _, entry := range evLog.List("", 100) {
		raw, _ := json.Marshal(entry)
		if strings.Contains(string(raw), secretText) {
			t.Fatalf("eventLog leaked DM body: %s", raw)
		}
	}
}

func TestTreeBroadcastAndRateLimit(t *testing.T) {
	h, chStore, minter, hub, _, _, _ := newMessageTestEnv(t, 60, 1)
	_, _, sub := hub.subscribeWithReplay(0, 16, []string{PublicEventMessageCreated})
	defer sub.close()

	parent, err := chStore.Create(channel.CreateRequest{ParentID: channel.RootChannelID, Name: "Team"})
	if err != nil {
		t.Fatal(err)
	}
	childA, err := chStore.Create(channel.CreateRequest{ParentID: parent.ID, Name: "Alpha"})
	if err != nil {
		t.Fatal(err)
	}
	grandChild, err := chStore.Create(channel.CreateRequest{ParentID: childA.ID, Name: "Ops"})
	if err != nil {
		t.Fatal(err)
	}
	aliceAuth := mintBearerForTest(t, minter, "alice", parent.RoomName())

	req := httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+parent.ID+"/messages/tree", strings.NewReader(`{"client_msg_id":"`+uuidForTest(80)+`","body":"tree notice"}`))
	req.Header.Set("Authorization", aliceAuth)
	w := httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusCreated {
		t.Fatalf("tree broadcast: got %d: %s", w.Code, w.Body.String())
	}
	var resp treeBroadcastResponse
	_ = json.Unmarshal(w.Body.Bytes(), &resp)
	if resp.Count != 3 || len(resp.ChannelIDs) != 3 {
		t.Fatalf("expected 3 targets (parent+child+grandchild), got %+v", resp)
	}
	seen := map[string]bool{}
	for _, cid := range resp.ChannelIDs {
		seen[cid] = true
	}
	if !seen[parent.ID] || !seen[childA.ID] || !seen[grandChild.ID] {
		t.Fatalf("missing expected subtree channel in %+v", resp.ChannelIDs)
	}

	// Second call within 1 minute hits rate limit (limit=1) -> 429.
	req = httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+parent.ID+"/messages/tree", strings.NewReader(`{"client_msg_id":"`+uuidForTest(81)+`","body":"spam"}`))
	req.Header.Set("Authorization", aliceAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusTooManyRequests {
		t.Fatalf("expected 429 from tree broadcast rate limiter, got %d: %s", w.Code, w.Body.String())
	}
}
