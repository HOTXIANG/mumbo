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

func TestChannelReadCursorsListAndUnreadBadgesOnChannels(t *testing.T) {
	h, chStore, minter, _, _, _, _ := newMessageTestEnv(t, 60, 6)
	ch, err := chStore.Create(channel.CreateRequest{ParentID: channel.RootChannelID, Name: "Lobby"})
	if err != nil {
		t.Fatal(err)
	}
	aliceAuth := mintBearerForTest(t, minter, "alice", ch.RoomName())
	bobAuth := mintBearerForTest(t, minter, "bob", ch.RoomName())

	postMsg := func(auth, id, body string) message.Message {
		req := httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+ch.ID+"/messages", strings.NewReader(`{"client_msg_id":"`+id+`","body":"`+body+`"}`))
		req.Header.Set("Authorization", auth)
		w := httptest.NewRecorder()
		h.ServeHTTP(w, req)
		if w.Code != http.StatusCreated {
			t.Fatalf("post msg: got %d %s", w.Code, w.Body.String())
		}
		var mut messageMutationResponse
		_ = json.Unmarshal(w.Body.Bytes(), &mut)
		return mut.Message
	}
	m1 := postMsg(aliceAuth, uuidForTest(201), "first")
	postMsg(aliceAuth, uuidForTest(202), "second")

	// Set alice cursor to m1.
	req := httptest.NewRequest(http.MethodPut, "/api/v1/channels/"+ch.ID+"/read-cursor", strings.NewReader(`{"last_read_message_id":"`+m1.ID+`"}`))
	req.Header.Set("Authorization", aliceAuth)
	w := httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusOK {
		t.Fatalf("PUT read-cursor: got %d %s", w.Code, w.Body.String())
	}

	// Unauthenticated GET /api/v1/channels?identity=alice MUST NOT expose unread_count or last_read_message_id.
	req = httptest.NewRequest(http.MethodGet, "/api/v1/channels?identity=alice", nil)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusOK {
		t.Fatalf("GET /channels unauth: got %d %s", w.Code, w.Body.String())
	}
	if strings.Contains(w.Body.String(), `"unread_count"`) || strings.Contains(w.Body.String(), `"last_read_message_id"`) {
		t.Fatalf("unauthenticated GET /channels leaked unread fields from spoofed ?identity=: %s", w.Body.String())
	}

	// Authenticated GET /api/v1/channels returns unread_count and last_read_message_id.
	req = httptest.NewRequest(http.MethodGet, "/api/v1/channels", nil)
	req.Header.Set("Authorization", aliceAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusOK {
		t.Fatalf("GET /channels auth: got %d %s", w.Code, w.Body.String())
	}
	var chResp struct {
		Channels []channelWithPermissions `json:"channels"`
	}
	if err := json.Unmarshal(w.Body.Bytes(), &chResp); err != nil {
		t.Fatalf("decode channels: %v", err)
	}
	var found bool
	for _, c := range chResp.Channels {
		if c.ID == ch.ID {
			found = true
			if c.UnreadCount == nil || *c.UnreadCount != 1 || c.LastReadMessageID != m1.ID {
				t.Fatalf("unexpected channel unread metadata: %+v", c)
			}
		}
	}
	if !found {
		t.Fatalf("channel %s missing from list", ch.ID)
	}

	// GET /api/v1/channels/{id}/read-cursors requires auth and lists cursors.
	req = httptest.NewRequest(http.MethodGet, "/api/v1/channels/"+ch.ID+"/read-cursors", nil)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusUnauthorized {
		t.Fatalf("unauth read-cursors: got %d, want 401", w.Code)
	}
	req = httptest.NewRequest(http.MethodGet, "/api/v1/channels/"+ch.ID+"/read-cursors", nil)
	req.Header.Set("Authorization", bobAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusOK {
		t.Fatalf("GET read-cursors: got %d %s", w.Code, w.Body.String())
	}
	var cursorsResp channelReadCursorsResponse
	if err := json.Unmarshal(w.Body.Bytes(), &cursorsResp); err != nil {
		t.Fatalf("decode read-cursors: %v", err)
	}
	if cursorsResp.ChannelID != ch.ID || cursorsResp.TotalReaders != 1 || len(cursorsResp.ReadCursors) != 1 || cursorsResp.ReadCursors[0].Identity != "alice" {
		t.Fatalf("unexpected read-cursors response: %+v", cursorsResp)
	}

	// Authenticated GET /api/v1/channels/{id}/messages includes read_cursors in one round trip.
	req = httptest.NewRequest(http.MethodGet, "/api/v1/channels/"+ch.ID+"/messages", nil)
	req.Header.Set("Authorization", bobAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusOK {
		t.Fatalf("GET messages auth: got %d %s", w.Code, w.Body.String())
	}
	var msgResp messageListResponse
	if err := json.Unmarshal(w.Body.Bytes(), &msgResp); err != nil {
		t.Fatalf("decode messages: %v", err)
	}
	if len(msgResp.ReadCursors) != 1 || msgResp.ReadCursors[0].Identity != "alice" || msgResp.ReadCursors[0].LastReadMessageID != m1.ID {
		t.Fatalf("expected read_cursors hydrated in messages response, got %+v", msgResp.ReadCursors)
	}
}

func TestDirectMessageReadCursorEndpointsAndPrivacy(t *testing.T) {
	h, _, minter, _, evLog, polStore, logBuf := newMessageTestEnv(t, 60, 6)
	aliceAuth := mintBearerForTest(t, minter, "alice", "mumbo-root")
	bobAuth := mintBearerForTest(t, minter, "bob", "mumbo-root")
	charlieAuth := mintBearerForTest(t, minter, "charlie", "mumbo-root")

	// Alice sends two DMs to Bob.
	sendDM := func(auth, peer, id, body string) message.Message {
		req := httptest.NewRequest(http.MethodPost, "/api/v1/direct-messages/"+peer, strings.NewReader(`{"client_msg_id":"`+id+`","body":"`+body+`"}`))
		req.Header.Set("Authorization", auth)
		w := httptest.NewRecorder()
		h.ServeHTTP(w, req)
		if w.Code != http.StatusCreated {
			t.Fatalf("send DM: got %d %s", w.Code, w.Body.String())
		}
		var mut messageMutationResponse
		_ = json.Unmarshal(w.Body.Bytes(), &mut)
		return mut.Message
	}
	dm1 := sendDM(aliceAuth, "bob", uuidForTest(301), "dm one")
	dm2 := sendDM(aliceAuth, "bob", uuidForTest(302), "dm two")

	// Third-party spoof attempts -> 403.
	req := httptest.NewRequest(http.MethodGet, "/api/v1/direct-messages/bob/read-cursor?peer=alice", nil)
	req.Header.Set("Authorization", charlieAuth)
	w := httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusForbidden {
		t.Fatalf("third-party GET DM cursor: got %d, want 403", w.Code)
	}
	req = httptest.NewRequest(http.MethodPut, "/api/v1/direct-messages/bob/read-cursor", strings.NewReader(`{"identity":"alice","last_read_message_id":"`+dm1.ID+`"}`))
	req.Header.Set("Authorization", charlieAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusForbidden {
		t.Fatalf("spoofed PUT DM cursor: got %d, want 403", w.Code)
	}

	// Bob marks dm1 read -> Cache-Control: no-store, self_cursor.unread_count == 1.
	req = httptest.NewRequest(http.MethodPut, "/api/v1/direct-messages/alice/read-cursor", strings.NewReader(`{"last_read_message_id":"`+dm1.ID+`"}`))
	req.Header.Set("Authorization", bobAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusOK {
		t.Fatalf("bob PUT DM cursor: got %d %s", w.Code, w.Body.String())
	}
	if got := w.Header().Get("Cache-Control"); got != "no-store" {
		t.Fatalf("Cache-Control = %q, want no-store", got)
	}
	var bobResp directReadCursorResponse
	if err := json.Unmarshal(w.Body.Bytes(), &bobResp); err != nil {
		t.Fatalf("decode bob DM cursor: %v", err)
	}
	if bobResp.SelfCursor.UnreadCount != 1 || bobResp.SelfCursor.LastReadMessageID != dm1.ID || bobResp.PeerCursor != nil {
		t.Fatalf("unexpected bob DM cursor resp: %+v", bobResp)
	}

	// Alice fetches GET /api/v1/direct-messages/bob/read-cursor -> sees peer_cursor WITHOUT unread_count.
	req = httptest.NewRequest(http.MethodGet, "/api/v1/direct-messages/bob/read-cursor", nil)
	req.Header.Set("Authorization", aliceAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusOK {
		t.Fatalf("alice GET DM cursor: got %d %s", w.Code, w.Body.String())
	}
	if got := w.Header().Get("Cache-Control"); got != "no-store" {
		t.Fatalf("Cache-Control = %q, want no-store", got)
	}
	var rawMap map[string]any
	if err := json.Unmarshal(w.Body.Bytes(), &rawMap); err != nil {
		t.Fatal(err)
	}
	peerObj, ok := rawMap["peer_cursor"].(map[string]any)
	if !ok {
		t.Fatalf("expected peer_cursor object in %s", w.Body.String())
	}
	if _, leaked := peerObj["unread_count"]; leaked {
		t.Fatalf("peer_cursor leaked unread_count: %v", peerObj)
	}
	if peerObj["last_read_message_id"] != dm1.ID {
		t.Fatalf("unexpected peer_cursor.last_read_message_id: %v", peerObj)
	}

	// GET /api/v1/direct-messages/bob includes self_cursor and peer_cursor (without peer unread_count).
	req = httptest.NewRequest(http.MethodGet, "/api/v1/direct-messages/bob", nil)
	req.Header.Set("Authorization", aliceAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusOK {
		t.Fatalf("alice GET DM list: got %d %s", w.Code, w.Body.String())
	}
	if got := w.Header().Get("Cache-Control"); got != "no-store" {
		t.Fatalf("GET DM list Cache-Control = %q, want no-store", got)
	}
	var dmListRaw map[string]any
	if err := json.Unmarshal(w.Body.Bytes(), &dmListRaw); err != nil {
		t.Fatal(err)
	}
	peerInList, ok := dmListRaw["peer_cursor"].(map[string]any)
	if !ok {
		t.Fatalf("expected peer_cursor in DM list: %s", w.Body.String())
	}
	if _, leaked := peerInList["unread_count"]; leaked {
		t.Fatalf("DM list peer_cursor leaked unread_count: %v", peerInList)
	}

	// Banned user -> 403 on DM read-cursor endpoints.
	if _, err := polStore.CreateBan(context.Background(), policy.CreateBanInput{Identity: "bob", Reason: "banned"}); err != nil {
		t.Fatal(err)
	}
	req = httptest.NewRequest(http.MethodPut, "/api/v1/direct-messages/alice/read-cursor", strings.NewReader(`{"last_read_message_id":"`+dm2.ID+`"}`))
	req.Header.Set("Authorization", bobAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusForbidden {
		t.Fatalf("banned bob PUT DM cursor: got %d, want 403", w.Code)
	}

	// Zero leakage in eventLog and slog.
	if strings.Contains(logBuf.String(), dm1.ID) || strings.Contains(logBuf.String(), dm2.ID) {
		t.Fatalf("slog leaked DM read cursor message ID")
	}
	for _, entry := range evLog.List("", 100) {
		raw, _ := json.Marshal(entry)
		if strings.Contains(string(raw), dm1.ID) || strings.Contains(string(raw), dm2.ID) || strings.Contains(string(raw), "read_cursor") {
			t.Fatalf("eventLog leaked DM read cursor: %s", raw)
		}
	}
}
