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

	"github.com/mumbo-org/mumbo/server/internal/audit"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/message"
	"github.com/mumbo-org/mumbo/server/internal/policy"
	"github.com/mumbo-org/mumbo/server/internal/presence"
	"github.com/mumbo-org/mumbo/server/internal/profile"
	"github.com/mumbo-org/mumbo/server/internal/users"
)

func newMessageTestEnv(t *testing.T, msgRateLimit, treeRateLimit int) (http.Handler, *channel.Store, *livekit.Minter, *PublicEventHub, *events.Log, policy.Store, *bytes.Buffer) {
	t.Helper()
	var logBuf bytes.Buffer
	logger := slog.New(slog.NewTextHandler(&logBuf, nil))
	cfg := config.Config{
		GuestDirectMessages:          true,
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
	_, _, cursorSub := hub.subscribeWithReplay(0, 16, []string{PublicEventReadCursorUpdated})
	defer cursorSub.close()

	child, err := chStore.Create(channel.CreateRequest{ParentID: channel.RootChannelID, Name: "Lobby"})
	if err != nil {
		t.Fatal(err)
	}
	aliceAuth := mintBearerForTest(t, minter, "alice", child.RoomName())
	bobAuth := mintBearerForTest(t, minter, "bob", child.RoomName())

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
	select {
	case ev := <-cursorSub.events:
		if ev.Type != PublicEventReadCursorUpdated || ev.ReadCursor == nil ||
			ev.ReadCursor.Scope != "channel" ||
			ev.ReadCursor.Identity != "alice" ||
			ev.ReadCursor.LastReadMessageID != mut.Message.ID {
			t.Fatalf("unexpected auto-advance read_cursor_updated SSE event: %+v", ev)
		}
	case <-time.After(time.Second):
		t.Fatal("timed out waiting for auto-advance read_cursor_updated SSE event")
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
	select {
	case ev := <-cursorSub.events:
		t.Fatalf("unexpected duplicate read_cursor_updated SSE event: %+v", ev)
	default:
	}

	// Verify eventLog did NOT store raw message body.
	for _, entry := range evLog.List("message_created", 10) {
		raw, _ := json.Marshal(entry)
		if strings.Contains(string(raw), "hello channel") {
			t.Fatalf("eventLog leaked message body: %s", raw)
		}
	}

	// Post second message -> alice's cursor auto-advances monotonically to the second message.
	req = httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+child.ID+"/messages", strings.NewReader(`{"client_msg_id":"`+uuidForTest(11)+`","body":"second message"}`))
	req.Header.Set("Authorization", aliceAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusCreated {
		t.Fatalf("expected 201 for second msg, got %d", w.Code)
	}
	var mutSecond messageMutationResponse
	_ = json.Unmarshal(w.Body.Bytes(), &mutSecond)
	select {
	case ev := <-cursorSub.events:
		if ev.ReadCursor == nil || ev.ReadCursor.LastReadMessageID != mutSecond.Message.ID {
			t.Fatalf("expected auto-advance cursor to second message, got %+v", ev)
		}
	case <-time.After(time.Second):
		t.Fatal("timed out waiting for second auto-advance read_cursor_updated SSE event")
	}

	// Attempting to rewind alice's cursor to mut.Message.ID keeps it at mutSecond.Message.ID (monotonic) and emits no SSE.
	req = httptest.NewRequest(http.MethodPut, "/api/v1/channels/"+child.ID+"/read-cursor", strings.NewReader(`{"last_read_message_id":"`+mut.Message.ID+`"}`))
	req.Header.Set("Authorization", aliceAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusOK {
		t.Fatalf("PUT read-cursor (alice rewind): got %d: %s", w.Code, w.Body.String())
	}
	var aliceCur message.ReadCursor
	_ = json.Unmarshal(w.Body.Bytes(), &aliceCur)
	if aliceCur.UnreadCount != 0 || aliceCur.LastReadMessageID != mutSecond.Message.ID {
		t.Fatalf("expected alice cursor not to rewind, got %+v", aliceCur)
	}
	select {
	case ev := <-cursorSub.events:
		t.Fatalf("unexpected SSE event on non-advancing cursor PUT: %+v", ev)
	default:
	}

	// Second reader bob sets cursor to first message -> unread_count == 1.
	req = httptest.NewRequest(http.MethodPut, "/api/v1/channels/"+child.ID+"/read-cursor", strings.NewReader(`{"last_read_message_id":"`+mut.Message.ID+`"}`))
	req.Header.Set("Authorization", bobAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusOK {
		t.Fatalf("PUT read-cursor (bob): got %d: %s", w.Code, w.Body.String())
	}
	var cur message.ReadCursor
	_ = json.Unmarshal(w.Body.Bytes(), &cur)
	if cur.UnreadCount != 1 || cur.LastReadMessageID != mut.Message.ID {
		t.Fatalf("unexpected bob cursor: %+v", cur)
	}

	// GET history with pagination + bearer token returns read_cursor.
	req = httptest.NewRequest(http.MethodGet, "/api/v1/channels/"+child.ID+"/messages?limit=1", nil)
	req.Header.Set("Authorization", bobAuth)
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
	req.Header.Set("Authorization", bobAuth)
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
	m2 := postMsg(aliceAuth, uuidForTest(202), "second")

	// Alice's cursor auto-advanced to m2; set bob's cursor to m1 (unread_count == 1).
	req := httptest.NewRequest(http.MethodPut, "/api/v1/channels/"+ch.ID+"/read-cursor", strings.NewReader(`{"last_read_message_id":"`+m1.ID+`"}`))
	req.Header.Set("Authorization", bobAuth)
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
		t.Fatalf("GET /channels auth (alice): got %d %s", w.Code, w.Body.String())
	}
	var aliceChResp struct {
		Channels []channelWithPermissions `json:"channels"`
	}
	if err := json.Unmarshal(w.Body.Bytes(), &aliceChResp); err != nil {
		t.Fatalf("decode channels: %v", err)
	}
	var found bool
	for _, c := range aliceChResp.Channels {
		if c.ID == ch.ID {
			found = true
			if c.UnreadCount == nil || *c.UnreadCount != 0 || c.LastReadMessageID != m2.ID {
				t.Fatalf("unexpected alice channel unread metadata: %+v", c)
			}
		}
	}
	if !found {
		t.Fatalf("channel %s missing from list", ch.ID)
	}

	req = httptest.NewRequest(http.MethodGet, "/api/v1/channels", nil)
	req.Header.Set("Authorization", bobAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusOK {
		t.Fatalf("GET /channels auth (bob): got %d %s", w.Code, w.Body.String())
	}
	var chResp struct {
		Channels []channelWithPermissions `json:"channels"`
	}
	if err := json.Unmarshal(w.Body.Bytes(), &chResp); err != nil {
		t.Fatalf("decode channels: %v", err)
	}
	found = false
	for _, c := range chResp.Channels {
		if c.ID == ch.ID {
			found = true
			if c.UnreadCount == nil || *c.UnreadCount != 1 || c.LastReadMessageID != m1.ID {
				t.Fatalf("unexpected bob channel unread metadata: %+v", c)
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
	if cursorsResp.ChannelID != ch.ID || cursorsResp.TotalReaders != 2 || len(cursorsResp.ReadCursors) != 2 {
		t.Fatalf("unexpected read-cursors response: %+v", cursorsResp)
	}
	byID := map[string]message.ReadCursor{}
	for _, cur := range cursorsResp.ReadCursors {
		byID[cur.Identity] = cur
	}
	if byID["alice"].LastReadMessageID != m2.ID || byID["alice"].UnreadCount != 0 {
		t.Fatalf("unexpected alice cursor in list: %+v", byID["alice"])
	}
	if byID["bob"].LastReadMessageID != m1.ID || byID["bob"].UnreadCount != 1 {
		t.Fatalf("unexpected bob cursor in list: %+v", byID["bob"])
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
	if len(msgResp.ReadCursors) != 2 {
		t.Fatalf("expected 2 read_cursors hydrated in messages response, got %+v", msgResp.ReadCursors)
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
	if bobResp.SelfCursor.UnreadCount != 1 || bobResp.SelfCursor.LastReadMessageID != dm1.ID {
		t.Fatalf("unexpected bob DM self cursor resp: %+v", bobResp)
	}
	if bobResp.PeerCursor == nil || bobResp.PeerCursor.Identity != "alice" || bobResp.PeerCursor.LastReadMessageID != dm2.ID {
		t.Fatalf("expected alice peer_cursor auto-advanced to dm2 (%s), got %+v", dm2.ID, bobResp.PeerCursor)
	}
	var bobRawMap map[string]any
	if err := json.Unmarshal(w.Body.Bytes(), &bobRawMap); err != nil {
		t.Fatal(err)
	}
	if bobPeerObj, ok := bobRawMap["peer_cursor"].(map[string]any); ok {
		if _, leaked := bobPeerObj["unread_count"]; leaked {
			t.Fatalf("bob peer_cursor leaked unread_count: %v", bobPeerObj)
		}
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

func TestResolveReaderProfilePrecedenceAndNilStores(t *testing.T) {
	ctx := context.Background()

	// Bare &Server{} with nil profiles, presence, and users must never panic.
	bare := &Server{}
	if got := bare.resolveReaderProfile(ctx, "alice", nil); got != (ReaderProfile{}) {
		t.Fatalf("expected empty profile from bare Server, got %+v", got)
	}
	if got := bare.enrichReadCursors(ctx, []message.ReadCursor{{Identity: "alice"}}); len(got) != 1 || got[0].DisplayName != "" {
		t.Fatalf("unexpected enrichReadCursors on bare Server: %+v", got)
	}
	if got := bare.buildPeerReadReceipt(ctx, message.DirectReadCursor{Identity: "alice", LastReadMessageID: "msg-1"}); got == nil || got.DisplayName != "" || got.HasAvatar {
		t.Fatalf("unexpected buildPeerReadReceipt on bare Server: %+v", got)
	}

	profStore := profile.NewMemoryProfileStore()
	tracker := presence.NewTracker()
	userStore := users.NewMemoryStore()

	// alice: present in all three stores -> profiles wins (plus avatar metadata).
	aliceProfName := "Alice Profile"
	if _, err := profStore.Patch(ctx, "alice", profile.PatchInput{DisplayName: &aliceProfName}); err != nil {
		t.Fatal(err)
	}
	if _, err := profStore.SetAvatarMeta(ctx, "alice", profile.AvatarMeta{
		UserID:      "alice",
		ContentType: "image/png",
		ETag:        "deadbeef1234",
		SizeBytes:   42,
	}); err != nil {
		t.Fatal(err)
	}
	tracker.HandleWebhookEvent(presence.WebhookEvent{
		Event:       "participant_joined",
		Room:        presence.WebhookRoom{Name: "mumbo-general"},
		Participant: presence.WebhookParticipant{Identity: "alice", Name: "Alice Presence"},
	}, func(string) string { return "general" })
	if _, err := userStore.Create(ctx, users.CreateInput{Identity: "alice", DisplayName: "Alice User"}); err != nil {
		t.Fatal(err)
	}

	// bob: empty profile display_name with avatar -> keeps avatar from profiles, falls back to presence display_name.
	if _, err := profStore.SetAvatarMeta(ctx, "bob", profile.AvatarMeta{
		UserID:      "bob",
		ContentType: "image/png",
		ETag:        "cafebabe5678",
		SizeBytes:   64,
	}); err != nil {
		t.Fatal(err)
	}
	tracker.HandleWebhookEvent(presence.WebhookEvent{
		Event:       "participant_joined",
		Room:        presence.WebhookRoom{Name: "mumbo-general"},
		Participant: presence.WebhookParticipant{Identity: "bob", Name: "Bob Presence"},
	}, func(string) string { return "general" })
	if _, err := userStore.Create(ctx, users.CreateInput{Identity: "bob", DisplayName: "Bob User"}); err != nil {
		t.Fatal(err)
	}

	// carol: not in profiles or presence -> falls back to users (case-insensitive lookup).
	if _, err := userStore.Create(ctx, users.CreateInput{Identity: "Carol", DisplayName: "Carol User"}); err != nil {
		t.Fatal(err)
	}

	// bad/id: rejected by profile.ValidateUserID -> gracefully falls through to users.
	if _, err := userStore.Create(ctx, users.CreateInput{Identity: "bad/id", DisplayName: "Slash User"}); err != nil {
		t.Fatal(err)
	}

	srv := &Server{
		profiles: profStore,
		presence: tracker,
		users:    userStore,
	}

	gotAlice := srv.resolveReaderProfile(ctx, "alice", nil)
	if gotAlice.DisplayName != "Alice Profile" || !gotAlice.HasAvatar || gotAlice.AvatarETag != "deadbeef1234" {
		t.Fatalf("expected profiles precedence for alice, got %+v", gotAlice)
	}
	gotBob := srv.resolveReaderProfile(ctx, "bob", nil)
	if gotBob.DisplayName != "Bob Presence" || !gotBob.HasAvatar || gotBob.AvatarETag != "cafebabe5678" {
		t.Fatalf("expected avatar+presence fallback for bob, got %+v", gotBob)
	}
	gotCarol := srv.resolveReaderProfile(ctx, "carol", nil)
	if gotCarol.DisplayName != "Carol User" || gotCarol.HasAvatar || gotCarol.AvatarETag != "" {
		t.Fatalf("expected users fallback for carol, got %+v", gotCarol)
	}
	gotSlash := srv.resolveReaderProfile(ctx, "bad/id", nil)
	if gotSlash.DisplayName != "Slash User" || gotSlash.HasAvatar || gotSlash.AvatarETag != "" {
		t.Fatalf("expected ValidateUserID fallthrough for bad/id, got %+v", gotSlash)
	}
	gotUnknown := srv.resolveReaderProfile(ctx, "nobody", nil)
	if gotUnknown != (ReaderProfile{}) {
		t.Fatalf("expected empty profile for nobody, got %+v", gotUnknown)
	}

	// Stray AvatarETag without HasAvatar must be stripped.
	cur := message.ReadCursor{Identity: "nobody"}
	applyReaderProfileToCursor(&cur, ReaderProfile{DisplayName: "No Avatar", HasAvatar: false, AvatarETag: "stale"})
	if cur.HasAvatar || cur.AvatarETag != "" || cur.DisplayName != "No Avatar" {
		t.Fatalf("expected stray avatar_etag stripped, got %+v", cur)
	}
}

func TestReadCursorProfileEnrichmentAndAutoAdvancePrivacy(t *testing.T) {
	ctx := context.Background()
	var logBuf bytes.Buffer
	logger := slog.New(slog.NewTextHandler(&logBuf, nil))
	cfg := config.Config{
		GuestDirectMessages:    true,
		ListenAddr:             ":0",
		LiveKitURL:             "ws://localhost:7880",
		LiveKitAPIKey:          "devkey",
		LiveKitAPISecret:       "secret-test-key",
		ServerName:             "Mumbo",
		ServerVersion:          "0.1.0",
		ProtocolVersion:        "1",
		TokenTTL:               time.Hour,
		MessageRateLimitPerMin: 60,
	}
	chStore := channel.NewStore()
	ch, err := chStore.Create(channel.CreateRequest{ParentID: channel.RootChannelID, Name: "Receipts"})
	if err != nil {
		t.Fatal(err)
	}
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatal(err)
	}
	hub := NewPublicEventHub(64)
	evLog := events.NewLog(128)
	auditStore := audit.NewMemoryStore()
	msgStore := message.NewMemoryStore()
	profStore := profile.NewMemoryProfileStore()
	tracker := presence.NewTracker()
	userStore := users.NewMemoryStore()

	aliceName := "Alice Display"
	if _, err := profStore.Patch(ctx, "alice", profile.PatchInput{DisplayName: &aliceName}); err != nil {
		t.Fatal(err)
	}
	if _, err := profStore.SetAvatarMeta(ctx, "alice", profile.AvatarMeta{
		UserID:      "alice",
		ContentType: "image/png",
		ETag:        "etag-alice-001",
		SizeBytes:   12,
	}); err != nil {
		t.Fatal(err)
	}
	tracker.HandleWebhookEvent(presence.WebhookEvent{
		Event:       "participant_joined",
		Room:        presence.WebhookRoom{Name: ch.RoomName()},
		Participant: presence.WebhookParticipant{Identity: "bob", Name: "Bob Live"},
	}, func(string) string { return ch.ID })
	if _, err := userStore.Create(ctx, users.CreateInput{Identity: "dave", DisplayName: "Dave Registered"}); err != nil {
		t.Fatal(err)
	}

	h := NewHandlerWithOptions(
		cfg, chStore, minter, minter, logger,
		WithPublicEventHub(hub),
		WithEventLog(evLog),
		WithAuditStore(auditStore),
		WithMessageStore(msgStore),
		WithProfileStore(profStore),
		WithPresenceTracker(tracker),
		WithUserStore(userStore),
	)

	aliceAuth := mintBearerForTest(t, minter, "alice", ch.RoomName())
	bobAuth := mintBearerForTest(t, minter, "bob", ch.RoomName())
	charlieAuth := mintBearerForTest(t, minter, "charlie", ch.RoomName())

	// Subscribe SSE streams for alice, bob, and charlie.
	_, _, aliceSub := hub.subscribeWithReplayForIdentity(0, 16, []string{PublicEventReadCursorUpdated}, "alice")
	defer aliceSub.close()
	_, _, bobSub := hub.subscribeWithReplayForIdentity(0, 16, []string{PublicEventReadCursorUpdated}, "bob")
	defer bobSub.close()
	_, _, charlieSub := hub.subscribeWithReplayForIdentity(0, 16, []string{PublicEventReadCursorUpdated}, "charlie")
	defer charlieSub.close()

	// 1. Alice sends channel message -> auto-advance cursor + enriched public SSE.
	chBody := `{"client_msg_id":"` + uuidForTest(401) + `","body":"hi receipts"}`
	req := httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+ch.ID+"/messages", strings.NewReader(chBody))
	req.Header.Set("Authorization", aliceAuth)
	w := httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusCreated {
		t.Fatalf("channel POST: got %d %s", w.Code, w.Body.String())
	}
	var chMut messageMutationResponse
	_ = json.Unmarshal(w.Body.Bytes(), &chMut)

	select {
	case ev := <-aliceSub.events:
		if ev.ID == 0 || ev.ReadCursor == nil || ev.ReadCursor.Scope != "channel" ||
			ev.ReadCursor.DisplayName != "Alice Display" || !ev.ReadCursor.HasAvatar || ev.ReadCursor.AvatarETag != "etag-alice-001" {
			t.Fatalf("unexpected enriched channel SSE: %+v", ev)
		}
		raw, _ := json.Marshal(ev.ReadCursor)
		if strings.Contains(string(raw), `"unread_count"`) {
			t.Fatalf("channel SSE leaked unread_count: %s", raw)
		}
	case <-time.After(time.Second):
		t.Fatal("timed out waiting for enriched channel read_cursor_updated SSE")
	}
	// Drain bob and charlie channel events.
	for _, sub := range []*publicEventSub{bobSub, charlieSub} {
		select {
		case <-sub.events:
		case <-time.After(time.Second):
			t.Fatal("timed out draining channel SSE")
		}
	}

	// GET /read-cursor returns enriched metadata for alice; omits avatar fields for charlie.
	req = httptest.NewRequest(http.MethodGet, "/api/v1/channels/"+ch.ID+"/read-cursor", nil)
	req.Header.Set("Authorization", aliceAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	var aliceCursor message.ReadCursor
	_ = json.Unmarshal(w.Body.Bytes(), &aliceCursor)
	if aliceCursor.DisplayName != "Alice Display" || !aliceCursor.HasAvatar || aliceCursor.AvatarETag != "etag-alice-001" {
		t.Fatalf("unexpected enriched GET read-cursor: %+v", aliceCursor)
	}

	req = httptest.NewRequest(http.MethodGet, "/api/v1/channels/"+ch.ID+"/read-cursor", nil)
	req.Header.Set("Authorization", charlieAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if strings.Contains(w.Body.String(), `"has_avatar"`) || strings.Contains(w.Body.String(), `"avatar_etag"`) || strings.Contains(w.Body.String(), `"display_name"`) {
		t.Fatalf("expected optional profile fields omitted for charlie, got %s", w.Body.String())
	}

	// Bob (presence fallback) and dave (users fallback) set read cursors -> GET read-cursors returns all 3 enriched.
	daveAuth := mintBearerForTest(t, minter, "dave", ch.RoomName())
	for _, auth := range []string{bobAuth, daveAuth} {
		req = httptest.NewRequest(http.MethodPut, "/api/v1/channels/"+ch.ID+"/read-cursor", strings.NewReader(`{"last_read_message_id":"`+chMut.Message.ID+`"}`))
		req.Header.Set("Authorization", auth)
		w = httptest.NewRecorder()
		h.ServeHTTP(w, req)
		if w.Code != http.StatusOK {
			t.Fatalf("PUT read-cursor: got %d %s", w.Code, w.Body.String())
		}
	}
	req = httptest.NewRequest(http.MethodGet, "/api/v1/channels/"+ch.ID+"/read-cursors", nil)
	req.Header.Set("Authorization", aliceAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	var listResp channelReadCursorsResponse
	if err := json.Unmarshal(w.Body.Bytes(), &listResp); err != nil {
		t.Fatal(err)
	}
	gotByID := map[string]message.ReadCursor{}
	for _, c := range listResp.ReadCursors {
		gotByID[c.Identity] = c
	}
	if gotByID["alice"].DisplayName != "Alice Display" || !gotByID["alice"].HasAvatar || gotByID["alice"].AvatarETag != "etag-alice-001" {
		t.Fatalf("alice cursor missing enrichment: %+v", gotByID["alice"])
	}
	if gotByID["bob"].DisplayName != "Bob Live" || gotByID["bob"].HasAvatar || gotByID["bob"].AvatarETag != "" {
		t.Fatalf("bob cursor unexpected enrichment: %+v", gotByID["bob"])
	}
	if gotByID["dave"].DisplayName != "Dave Registered" || gotByID["dave"].HasAvatar || gotByID["dave"].AvatarETag != "" {
		t.Fatalf("dave cursor unexpected enrichment: %+v", gotByID["dave"])
	}

	// Drain bob and dave channel SSE frames before testing DM privacy.
	drain := func(sub *publicEventSub) {
		for {
			select {
			case <-sub.events:
			default:
				return
			}
		}
	}
	drain(aliceSub)
	drain(bobSub)
	drain(charlieSub)

	// 2. Alice sends DM to Bob -> auto-advances sender DM cursor, emits enriched strictly private DM SSE only to alice & bob.
	beforeNextID := hub.nextID
	beforeItems := len(hub.items)
	dmBody := `{"client_msg_id":"` + uuidForTest(402) + `","body":"secret dm"}`
	req = httptest.NewRequest(http.MethodPost, "/api/v1/direct-messages/bob", strings.NewReader(dmBody))
	req.Header.Set("Authorization", aliceAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusCreated {
		t.Fatalf("DM POST: got %d %s", w.Code, w.Body.String())
	}
	var dmMut messageMutationResponse
	_ = json.Unmarshal(w.Body.Bytes(), &dmMut)

	for name, sub := range map[string]*publicEventSub{"alice": aliceSub, "bob": bobSub} {
		select {
		case ev := <-sub.events:
			if ev.ID != 0 || ev.ReadCursor == nil || ev.ReadCursor.Scope != "direct" ||
				ev.ReadCursor.Identity != "alice" || ev.ReadCursor.PeerIdentity != "bob" ||
				ev.ReadCursor.LastReadMessageID != dmMut.Message.ID ||
				ev.ReadCursor.DisplayName != "Alice Display" || !ev.ReadCursor.HasAvatar || ev.ReadCursor.AvatarETag != "etag-alice-001" {
				t.Fatalf("unexpected %s private DM SSE: %+v", name, ev)
			}
			raw, _ := json.Marshal(ev.ReadCursor)
			if strings.Contains(string(raw), `"unread_count"`) {
				t.Fatalf("%s private DM SSE leaked unread_count: %s", name, raw)
			}
		case <-time.After(time.Second):
			t.Fatalf("timed out waiting for %s private DM SSE", name)
		}
	}
	select {
	case ev := <-charlieSub.events:
		t.Fatalf("charlie received leaked private DM SSE: %+v", ev)
	case <-time.After(100 * time.Millisecond):
	}

	// Dedup DM replay -> 200 OK, NO second private DM SSE event.
	req = httptest.NewRequest(http.MethodPost, "/api/v1/direct-messages/bob", strings.NewReader(dmBody))
	req.Header.Set("Authorization", aliceAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusOK {
		t.Fatalf("DM dedup POST: got %d %s", w.Code, w.Body.String())
	}
	select {
	case ev := <-aliceSub.events:
		t.Fatalf("unexpected DM SSE on dedup replay: %+v", ev)
	default:
	}

	// Public hub state unchanged.
	if hub.nextID != beforeNextID || len(hub.items) != beforeItems {
		t.Fatalf("DM auto-advance mutated public hub: nextID %d->%d items %d->%d", beforeNextID, hub.nextID, beforeItems, len(hub.items))
	}

	// Bob fetches GET /direct-messages/alice/read-cursor -> enriched peer_cursor without unread_count.
	req = httptest.NewRequest(http.MethodGet, "/api/v1/direct-messages/alice/read-cursor", nil)
	req.Header.Set("Authorization", bobAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusOK {
		t.Fatalf("bob GET DM cursor: got %d %s", w.Code, w.Body.String())
	}
	var bobCursorResp directReadCursorResponse
	_ = json.Unmarshal(w.Body.Bytes(), &bobCursorResp)
	if bobCursorResp.PeerCursor == nil || bobCursorResp.PeerCursor.DisplayName != "Alice Display" ||
		!bobCursorResp.PeerCursor.HasAvatar || bobCursorResp.PeerCursor.AvatarETag != "etag-alice-001" {
		t.Fatalf("unexpected enriched peer_cursor: %+v", bobCursorResp.PeerCursor)
	}
	if strings.Contains(w.Body.String(), `"peer_cursor":{`) {
		var rawResp map[string]any
		_ = json.Unmarshal(w.Body.Bytes(), &rawResp)
		if pObj, ok := rawResp["peer_cursor"].(map[string]any); ok {
			if _, leaked := pObj["unread_count"]; leaked {
				t.Fatalf("peer_cursor leaked unread_count: %v", pObj)
			}
		}
	}

	// Zero DM leakage in eventLog, auditStore, or slog.
	if strings.Contains(logBuf.String(), dmMut.Message.ID) || strings.Contains(logBuf.String(), "secret dm") {
		t.Fatalf("slog leaked DM metadata: %s", logBuf.String())
	}
	for _, entry := range evLog.List("", 200) {
		raw, _ := json.Marshal(entry)
		if strings.Contains(string(raw), dmMut.Message.ID) || strings.Contains(string(raw), "read_cursor") {
			t.Fatalf("eventLog leaked DM read cursor: %s", raw)
		}
	}
	auditPage, err := auditStore.Query(ctx, audit.Query{Limit: 100})
	if err != nil {
		t.Fatal(err)
	}
	for _, entry := range auditPage.Entries {
		raw, _ := json.Marshal(entry)
		if strings.Contains(string(raw), dmMut.Message.ID) || strings.Contains(string(raw), "read_cursor") {
			t.Fatalf("auditStore leaked DM read cursor: %s", raw)
		}
	}
}

func TestStructuredMentionsValidationDMsAndRateLimit(t *testing.T) {
	var logBuf bytes.Buffer
	logger := slog.New(slog.NewTextHandler(&logBuf, nil))
	cfg := config.Config{
		GuestDirectMessages:          true,
		ListenAddr:                   ":0",
		LiveKitURL:                   "ws://localhost:7880",
		LiveKitAPIKey:                "devkey",
		LiveKitAPISecret:             "secret-test-key",
		ServerName:                   "Mumbo",
		ServerVersion:                "0.1.0",
		ProtocolVersion:              "1",
		TokenTTL:                     time.Hour,
		MessageRateLimitPerMin:       60,
		TreeBroadcastRateLimitPerMin: 60,
	}
	chStore := channel.NewStore()
	parent, err := chStore.Create(channel.CreateRequest{ParentID: channel.RootChannelID, Name: "Parent"})
	if err != nil {
		t.Fatal(err)
	}
	child, err := chStore.Create(channel.CreateRequest{ParentID: parent.ID, Name: "Child"})
	if err != nil {
		t.Fatal(err)
	}
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatal(err)
	}
	hub := NewPublicEventHub(64)
	evLog := events.NewLog(128)
	msgStore := message.NewMemoryStore()

	h := NewHandlerWithOptions(
		cfg,
		chStore,
		minter,
		minter,
		logger,
		WithPublicEventHub(hub),
		WithEventLog(evLog),
		WithMessageStore(msgStore),
		WithMentionAllRateLimiter(1),
	)

	aliceAuth := mintBearerForTest(t, minter, "alice", parent.RoomName())
	bobAuth := mintBearerForTest(t, minter, "bob", parent.RoomName())

	// Legacy request omits mention_identities and mention_all keys in JSON response (omitempty).
	req := httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+parent.ID+"/messages",
		strings.NewReader(`{"client_msg_id":"`+uuidForTest(101)+`","body":"plain hello"}`))
	req.Header.Set("Authorization", aliceAuth)
	w := httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusCreated {
		t.Fatalf("legacy channel message: want 201, got %d: %s", w.Code, w.Body.String())
	}
	var rawLegacy map[string]any
	if err := json.Unmarshal(w.Body.Bytes(), &rawLegacy); err != nil {
		t.Fatal(err)
	}
	legacyMsg := rawLegacy["message"].(map[string]any)
	if _, ok := legacyMsg["mention_identities"]; ok {
		t.Fatalf("expected mention_identities omitted on legacy message, got %v", legacyMsg)
	}
	if _, ok := legacyMsg["mention_all"]; ok {
		t.Fatalf("expected mention_all omitted on legacy message, got %v", legacyMsg)
	}

	// Channel message with mention_identities (trimmed, deduplicated, order-preserved) and mention_all: true.
	req = httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+parent.ID+"/messages",
		strings.NewReader(`{"client_msg_id":"`+uuidForTest(102)+`","body":"@all check with @bob","mention_identities":[" bob ","charlie","bob"," alice"],"mention_all":true}`))
	req.Header.Set("Authorization", aliceAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusCreated {
		t.Fatalf("mention channel message: want 201, got %d: %s", w.Code, w.Body.String())
	}
	var mutResp messageMutationResponse
	if err := json.Unmarshal(w.Body.Bytes(), &mutResp); err != nil {
		t.Fatal(err)
	}
	wantMentions := []string{"bob", "charlie", "alice"}
	if !mutResp.Message.MentionAll || len(mutResp.Message.MentionIdentities) != len(wantMentions) {
		t.Fatalf("unexpected mentions on created message: %+v", mutResp.Message)
	}
	for i, want := range wantMentions {
		if mutResp.Message.MentionIdentities[i] != want {
			t.Fatalf("mention_identities[%d]: want %q, got %q", i, want, mutResp.Message.MentionIdentities[i])
		}
	}

	// Second @all send from same sender (alice) is rate-limited (429 + Retry-After) without logging body.
	const secretAllBody = "SUPER_SECRET_RATE_LIMITED_BODY_TOKEN"
	req = httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+parent.ID+"/messages",
		strings.NewReader(`{"client_msg_id":"`+uuidForTest(103)+`","body":"`+secretAllBody+`","mention_all":true}`))
	req.Header.Set("Authorization", aliceAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusTooManyRequests {
		t.Fatalf("second @all from alice: want 429, got %d: %s", w.Code, w.Body.String())
	}
	if w.Header().Get("Retry-After") == "" {
		t.Fatalf("expected Retry-After header on 429 response")
	}
	if !strings.Contains(w.Body.String(), `"code":"rate_limited"`) {
		t.Fatalf("expected code=rate_limited, got %s", w.Body.String())
	}
	if strings.Contains(logBuf.String(), secretAllBody) {
		t.Fatalf("rate-limit warning leaked message body in logs")
	}
	foundRateLimitEvent := false
	for _, entry := range evLog.List("", 100) {
		raw, _ := json.Marshal(entry)
		if strings.Contains(string(raw), secretAllBody) {
			t.Fatalf("eventLog leaked message body: %s", raw)
		}
		if entry.Type == "rate_limited" && entry.Summary == "mention_all" {
			foundRateLimitEvent = true
		}
	}
	if !foundRateLimitEvent {
		t.Fatalf("expected rate_limited mention_all event in eventLog")
	}

	// Non-@all message from the same sender (alice) MUST continue succeeding with 201.
	req = httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+parent.ID+"/messages",
		strings.NewReader(`{"client_msg_id":"`+uuidForTest(104)+`","body":"normal message still ok","mention_identities":["bob"]}`))
	req.Header.Set("Authorization", aliceAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusCreated {
		t.Fatalf("non-@all message after @all limit: want 201, got %d: %s", w.Code, w.Body.String())
	}

	// Tree broadcast from bob (separate identity bucket) with mentions and mention_all: true succeeds.
	req = httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+parent.ID+"/messages/tree",
		strings.NewReader(`{"client_msg_id":"`+uuidForTest(105)+`","body":"tree alert","mention_identities":[" alice ","alice","dave"],"mention_all":true}`))
	req.Header.Set("Authorization", bobAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusCreated {
		t.Fatalf("tree broadcast with mentions: want 201, got %d: %s", w.Code, w.Body.String())
	}
	var treeResp treeBroadcastResponse
	if err := json.Unmarshal(w.Body.Bytes(), &treeResp); err != nil {
		t.Fatal(err)
	}
	if len(treeResp.Messages) != 2 {
		t.Fatalf("expected 2 fanned-out messages (parent + child=%s), got %d", child.ID, len(treeResp.Messages))
	}
	for _, m := range treeResp.Messages {
		if !m.MentionAll || len(m.MentionIdentities) != 2 || m.MentionIdentities[0] != "alice" || m.MentionIdentities[1] != "dave" {
			t.Fatalf("unexpected tree message mentions: %+v", m)
		}
	}

	// Tree broadcast second @all from bob -> 429 rate_limited.
	req = httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+parent.ID+"/messages/tree",
		strings.NewReader(`{"client_msg_id":"`+uuidForTest(106)+`","body":"tree alert 2","mention_all":true}`))
	req.Header.Set("Authorization", bobAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusTooManyRequests || w.Header().Get("Retry-After") == "" {
		t.Fatalf("second tree @all from bob: want 429 with Retry-After, got %d: %s", w.Code, w.Body.String())
	}

	// Reject mention_all: true on direct messages with 400 invalid_message.
	req = httptest.NewRequest(http.MethodPost, "/api/v1/direct-messages/bob",
		strings.NewReader(`{"client_msg_id":"`+uuidForTest(107)+`","body":"dm all","mention_all":true}`))
	req.Header.Set("Authorization", aliceAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusBadRequest || !strings.Contains(w.Body.String(), `"code":"invalid_message"`) {
		t.Fatalf("DM with mention_all: want 400 invalid_message, got %d: %s", w.Code, w.Body.String())
	}

	// Invalid mention_identities cases -> 400 invalid_message.
	tooMany := make([]string, message.MaxMentionsPerMessage+1)
	for i := range tooMany {
		tooMany[i] = fmt.Sprintf("user-%d", i)
	}
	overlength := strings.Repeat("a", message.MaxIdentityLength+1)
	invalidCases := []struct {
		name string
		list []string
	}{
		{"empty_entry", []string{"   "}},
		{"control_char", []string{"alice\nbob"}},
		{"overlength", []string{overlength}},
		{"exceeds_max_count", tooMany},
	}
	for i, tc := range invalidCases {
		bodyJSON, _ := json.Marshal(map[string]any{
			"client_msg_id":      uuidForTest(200 + i),
			"body":               "bad mentions",
			"mention_identities": tc.list,
		})
		req = httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+parent.ID+"/messages", bytes.NewReader(bodyJSON))
		req.Header.Set("Authorization", aliceAuth)
		w = httptest.NewRecorder()
		h.ServeHTTP(w, req)
		if w.Code != http.StatusBadRequest || !strings.Contains(w.Body.String(), `"code":"invalid_message"`) {
			t.Fatalf("invalid mention case %s: want 400 invalid_message, got %d: %s", tc.name, w.Code, w.Body.String())
		}
	}
}

func TestListDirectConversationsInboxAuthEnrichmentAndPrivacy(t *testing.T) {
	ctx := context.Background()
	var logBuf bytes.Buffer
	logger := slog.New(slog.NewTextHandler(&logBuf, nil))
	cfg := config.Config{
		GuestDirectMessages:    true,
		ListenAddr:             ":0",
		LiveKitURL:             "ws://localhost:7880",
		LiveKitAPIKey:          "devkey",
		LiveKitAPISecret:       "secret-test-key",
		ServerName:             "Mumbo",
		ServerVersion:          "0.1.0",
		ProtocolVersion:        "1",
		TokenTTL:               time.Hour,
		MessageRateLimitPerMin: 60,
	}
	chStore := channel.NewStore()
	ch, err := chStore.Create(channel.CreateRequest{ParentID: channel.RootChannelID, Name: "Inbox"})
	if err != nil {
		t.Fatal(err)
	}
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatal(err)
	}
	hub := NewPublicEventHub(64)
	evLog := events.NewLog(128)
	auditStore := audit.NewMemoryStore()
	msgStore := message.NewMemoryStore()
	profStore := profile.NewMemoryProfileStore()
	tracker := presence.NewTracker()
	userStore := users.NewMemoryStore()

	bobDisplay := "Bob Profile"
	if _, err := profStore.Patch(ctx, "bob", profile.PatchInput{DisplayName: &bobDisplay}); err != nil {
		t.Fatal(err)
	}
	if _, err := profStore.SetAvatarMeta(ctx, "bob", profile.AvatarMeta{
		UserID:      "bob",
		ContentType: "image/png",
		ETag:        "etag-bob-dm",
		SizeBytes:   24,
	}); err != nil {
		t.Fatal(err)
	}
	tracker.HandleWebhookEvent(presence.WebhookEvent{
		Event:       "participant_joined",
		Room:        presence.WebhookRoom{Name: ch.RoomName()},
		Participant: presence.WebhookParticipant{Identity: "carol", Name: "Carol Presence"},
	}, func(string) string { return ch.ID })
	if _, err := userStore.Create(ctx, users.CreateInput{Identity: "dave", DisplayName: "Dave Registered"}); err != nil {
		t.Fatal(err)
	}

	h := NewHandlerWithOptions(
		cfg, chStore, minter, minter, logger,
		WithPublicEventHub(hub),
		WithEventLog(evLog),
		WithAuditStore(auditStore),
		WithMessageStore(msgStore),
		WithProfileStore(profStore),
		WithPresenceTracker(tracker),
		WithUserStore(userStore),
	)

	aliceAuth := mintBearerForTest(t, minter, "alice", ch.RoomName())

	// 1. Unauthenticated -> 401 with Cache-Control: no-store.
	req := httptest.NewRequest(http.MethodGet, "/api/v1/direct-messages", nil)
	w := httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusUnauthorized || w.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("unauth GET /direct-messages: code=%d cc=%q body=%s", w.Code, w.Header().Get("Cache-Control"), w.Body.String())
	}

	// 2. Third-party query params and headers -> 403 fail-closed with Cache-Control: no-store.
	for _, key := range []string{"sender_identity", "from", "as", "participant", "identity", "peer", "other", "with", "conversation_with", "recipient_identity"} {
		req = httptest.NewRequest(http.MethodGet, "/api/v1/direct-messages?"+key+"=mallory", nil)
		req.Header.Set("Authorization", aliceAuth)
		w = httptest.NewRecorder()
		h.ServeHTTP(w, req)
		if w.Code != http.StatusForbidden || w.Header().Get("Cache-Control") != "no-store" {
			t.Fatalf("third-party query %s: want 403 no-store, got %d cc=%q body=%s", key, w.Code, w.Header().Get("Cache-Control"), w.Body.String())
		}
	}
	for _, hdr := range []string{"X-Mumbo-Identity", "X-Mumbo-Peer"} {
		req = httptest.NewRequest(http.MethodGet, "/api/v1/direct-messages", nil)
		req.Header.Set("Authorization", aliceAuth)
		req.Header.Set(hdr, "mallory")
		w = httptest.NewRecorder()
		h.ServeHTTP(w, req)
		if w.Code != http.StatusForbidden || w.Header().Get("Cache-Control") != "no-store" {
			t.Fatalf("third-party header %s: want 403 no-store, got %d cc=%q body=%s", hdr, w.Code, w.Header().Get("Cache-Control"), w.Body.String())
		}
	}

	// 3. Invalid limits -> 400 invalid_limit.
	for _, rawLimit := range []string{"0", "-1", "101", "abc"} {
		req = httptest.NewRequest(http.MethodGet, "/api/v1/direct-messages?limit="+rawLimit, nil)
		req.Header.Set("Authorization", aliceAuth)
		w = httptest.NewRecorder()
		h.ServeHTTP(w, req)
		if w.Code != http.StatusBadRequest || !strings.Contains(w.Body.String(), `"code":"invalid_limit"`) {
			t.Fatalf("invalid limit %s: want 400 invalid_limit, got %d body=%s", rawLimit, w.Code, w.Body.String())
		}
	}

	// 4. Empty inbox returns [] (not null).
	req = httptest.NewRequest(http.MethodGet, "/api/v1/direct-messages", nil)
	req.Header.Set("Authorization", aliceAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusOK || w.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("empty inbox: code=%d cc=%q body=%s", w.Code, w.Header().Get("Cache-Control"), w.Body.String())
	}
	if !strings.Contains(w.Body.String(), `"conversations":[]`) {
		t.Fatalf("expected empty conversations array [], got %s", w.Body.String())
	}

	// Seed DMs across bob (profiles), carol (presence), dave (users), and an attachment-only message.
	secretPreview := "super-private-inbox-preview-777"
	dmBob1, _, err := msgStore.Create(message.CreateInput{
		ClientMsgID:       uuidForTest(501),
		Scope:             message.ScopeDirect,
		SenderIdentity:    "bob",
		RecipientIdentity: "alice",
		Body:              "first from bob",
	})
	if err != nil {
		t.Fatal(err)
	}
	time.Sleep(5 * time.Millisecond)
	_, _, err = msgStore.Create(message.CreateInput{
		ClientMsgID:       uuidForTest(502),
		Scope:             message.ScopeDirect,
		SenderIdentity:    "bob",
		RecipientIdentity: "alice",
		Body:              "  " + secretPreview + "\n   line2  ",
	})
	if err != nil {
		t.Fatal(err)
	}
	time.Sleep(5 * time.Millisecond)
	_, _, err = msgStore.Create(message.CreateInput{
		ClientMsgID:       uuidForTest(503),
		Scope:             message.ScopeDirect,
		SenderIdentity:    "carol",
		RecipientIdentity: "alice",
		AttachmentIDs:     []string{"att-img-1"},
	})
	if err != nil {
		t.Fatal(err)
	}
	time.Sleep(5 * time.Millisecond)
	_, _, err = msgStore.Create(message.CreateInput{
		ClientMsgID:       uuidForTest(504),
		Scope:             message.ScopeDirect,
		SenderIdentity:    "alice",
		RecipientIdentity: "dave",
		Body:              strings.Repeat("你", 140),
	})
	if err != nil {
		t.Fatal(err)
	}
	// Mark dmBob1 as read by alice -> 1 remaining unread from bob.
	if _, _, err := msgStore.SetDirectReadCursor("alice", "bob", dmBob1.ID); err != nil {
		t.Fatal(err)
	}

	req = httptest.NewRequest(http.MethodGet, "/api/v1/direct-messages?peer=alice", nil)
	req.Header.Set("Authorization", aliceAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusOK || w.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("GET inbox: code=%d cc=%q body=%s", w.Code, w.Header().Get("Cache-Control"), w.Body.String())
	}
	var resp directConversationListResponse
	if err := json.Unmarshal(w.Body.Bytes(), &resp); err != nil {
		t.Fatalf("unmarshal inbox: %v", err)
	}
	if len(resp.Conversations) != 3 {
		t.Fatalf("expected 3 conversations, got %d: %+v", len(resp.Conversations), resp.Conversations)
	}
	// Order: dave (newest) -> carol -> bob (oldest).
	dave := resp.Conversations[0]
	if dave.PeerIdentity != "dave" || dave.PeerDisplayName != "Dave Registered" || dave.PeerHasAvatar || dave.PeerAvatarETag != "" ||
		dave.UnreadCount != 0 || dave.LastMessageSenderIdentity != "alice" || len([]rune(dave.LastMessagePreview)) != message.MaxDirectPreviewRunes {
		t.Fatalf("unexpected dave conversation: %+v", dave)
	}
	carol := resp.Conversations[1]
	if carol.PeerIdentity != "carol" || carol.PeerDisplayName != "Carol Presence" || carol.PeerHasAvatar || carol.PeerAvatarETag != "" ||
		carol.UnreadCount != 1 || carol.LastMessagePreview != "[Image]" {
		t.Fatalf("unexpected carol conversation: %+v", carol)
	}
	bob := resp.Conversations[2]
	if bob.PeerIdentity != "bob" || bob.PeerDisplayName != "Bob Profile" || !bob.PeerHasAvatar || bob.PeerAvatarETag != "etag-bob-dm" ||
		bob.UnreadCount != 1 || bob.LastMessagePreview != secretPreview+" line2" {
		t.Fatalf("unexpected bob conversation: %+v", bob)
	}

	// Limit=1 returns only dave.
	req = httptest.NewRequest(http.MethodGet, "/api/v1/direct-messages?limit=1", nil)
	req.Header.Set("Authorization", aliceAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	var limited directConversationListResponse
	if err := json.Unmarshal(w.Body.Bytes(), &limited); err != nil {
		t.Fatal(err)
	}
	if len(limited.Conversations) != 1 || limited.Conversations[0].PeerIdentity != "dave" {
		t.Fatalf("limit=1 unexpected result: %+v", limited.Conversations)
	}

	// Zero DM leakage in eventLog, auditStore, or slog.
	if strings.Contains(logBuf.String(), secretPreview) || strings.Contains(logBuf.String(), "carol") || strings.Contains(logBuf.String(), "dave") {
		t.Fatalf("slog leaked DM metadata: %s", logBuf.String())
	}
	for _, entry := range evLog.List("", 200) {
		raw, _ := json.Marshal(entry)
		if strings.Contains(string(raw), secretPreview) || strings.Contains(string(raw), "carol") || strings.Contains(string(raw), "dave") {
			t.Fatalf("eventLog leaked DM metadata: %s", raw)
		}
	}
	auditPage, err := auditStore.Query(ctx, audit.Query{Limit: 100})
	if err != nil {
		t.Fatal(err)
	}
	for _, entry := range auditPage.Entries {
		raw, _ := json.Marshal(entry)
		if strings.Contains(string(raw), secretPreview) || strings.Contains(string(raw), "carol") || strings.Contains(string(raw), "dave") {
			t.Fatalf("auditStore leaked DM metadata: %s", raw)
		}
	}
}

func TestTypingRegistry_TTLPruningBoundsAndPairIndependence(t *testing.T) {
	var nilReg *typingRegistry
	if exp, changed := nilReg.setChannelTyping("c1", "alice", true, time.Now()); exp != nil || changed {
		t.Fatalf("nil registry setChannelTyping = (%v, %v), want (nil, false)", exp, changed)
	}
	if nilReg.clearChannelTyping("c1", "alice") || nilReg.clearDirectTyping("alice", "bob") {
		t.Fatal("nil registry clear must return false")
	}

	reg := newTypingRegistry()
	base := time.Date(2026, 12, 26, 8, 0, 0, 0, time.UTC)
	reg.now = func() time.Time { return base }

	// Channel start, refresh, duplicate stop.
	exp1, changed := reg.setChannelTyping("ch1", "alice", true, base)
	if !changed || exp1 == nil || !exp1.Equal(base.Add(defaultTypingTTL)) {
		t.Fatalf("unexpected channel start: exp=%v changed=%v", exp1, changed)
	}
	exp2, changed := reg.setChannelTyping("ch1", "alice", true, base.Add(2*time.Second))
	if !changed || exp2 == nil || !exp2.Equal(base.Add(2*time.Second+defaultTypingTTL)) {
		t.Fatalf("unexpected channel refresh: exp=%v changed=%v", exp2, changed)
	}
	if exp, changed := reg.setChannelTyping("ch1", "alice", false, base.Add(3*time.Second)); exp != nil || !changed {
		t.Fatalf("expected active stop to report changed=true, exp=nil; got exp=%v changed=%v", exp, changed)
	}
	if exp, changed := reg.setChannelTyping("ch1", "alice", false, base.Add(3*time.Second)); exp != nil || changed {
		t.Fatalf("expected duplicate stop to report changed=false; got exp=%v changed=%v", exp, changed)
	}

	// Expired entry reports changed=false on stop/clear.
	if _, changed := reg.setChannelTyping("ch1", "bob", true, base); !changed {
		t.Fatal("expected bob start changed=true")
	}
	if exp, changed := reg.setChannelTyping("ch1", "bob", false, base.Add(defaultTypingTTL)); exp != nil || changed {
		t.Fatalf("expected expired stop changed=false, got exp=%v changed=%v", exp, changed)
	}

	// Symmetric DM pair key keeps alice and bob independent.
	if _, changed := reg.setDirectTyping("alice", "bob", true, base); !changed {
		t.Fatal("expected alice->bob start changed=true")
	}
	if _, changed := reg.setDirectTyping("bob", "alice", true, base); !changed {
		t.Fatal("expected bob->alice start changed=true")
	}
	if !reg.clearDirectTyping("alice", "bob") {
		t.Fatal("expected clearDirectTyping(alice, bob) = true")
	}
	if reg.clearDirectTyping("alice", "bob") {
		t.Fatal("expected duplicate clearDirectTyping(alice, bob) = false")
	}
	if !reg.clearDirectTyping("bob", "alice") {
		t.Fatal("clearing alice must not clear bob in same DM pair")
	}

	// Self DM typing is ignored.
	if exp, changed := reg.setDirectTyping("alice", "alice", true, base); exp != nil || changed {
		t.Fatalf("expected self DM typing ignored, got (%v, %v)", exp, changed)
	}

	// Bounded bucket cap refuses extra active buckets after lazy pruning.
	capped := newTypingRegistry()
	capped.maxBuckets = 2
	capped.maxEntriesPerBucket = 1
	if _, changed := capped.setChannelTyping("c1", "u1", true, base); !changed {
		t.Fatal("c1/u1 should succeed")
	}
	if _, changed := capped.setChannelTyping("c1", "u2", true, base); changed {
		t.Fatal("c1/u2 should fail at maxEntriesPerBucket=1")
	}
	if _, changed := capped.setChannelTyping("c2", "u1", true, base); !changed {
		t.Fatal("c2/u1 should succeed")
	}
	if _, changed := capped.setChannelTyping("c3", "u1", true, base); changed {
		t.Fatal("c3/u1 should fail at maxBuckets=2 while c1 and c2 are active")
	}
	// After TTL elapses, lazy pruning frees buckets so c3 succeeds.
	if _, changed := capped.setChannelTyping("c3", "u1", true, base.Add(defaultTypingTTL+time.Second)); !changed {
		t.Fatal("c3/u1 should succeed after expired buckets are pruned")
	}
}

func TestTypingEndpoints_ValidationAuthProfileRateLimitAndPrivacy(t *testing.T) {
	ctx := context.Background()
	var logBuf bytes.Buffer
	logger := slog.New(slog.NewTextHandler(&logBuf, nil))
	cfg := config.Config{
		GuestDirectMessages: true,
		ListenAddr:          ":0",
		LiveKitURL:          "ws://localhost:7880",
		LiveKitAPIKey:       "devkey",
		LiveKitAPISecret:    "secret-test-key",
		ServerName:          "Mumbo",
		ServerVersion:       "0.1.0",
		ProtocolVersion:     "1",
		TokenTTL:            time.Hour,
	}
	chStore := channel.NewStore()
	ch, err := chStore.Create(channel.CreateRequest{ParentID: channel.RootChannelID, Name: "General"})
	if err != nil {
		t.Fatal(err)
	}
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatal(err)
	}
	hub := NewPublicEventHub(64)
	evLog := events.NewLog(128)
	auditStore := audit.NewMemoryStore()
	polStore := policy.NewMemoryStore()
	profStore := profile.NewMemoryProfileStore()
	presTracker := presence.NewTracker()
	userStore := users.NewMemoryStore()

	// Seed profile precedence: alice has profile (with avatar), bob has presence only, carol has user record only.
	aliceName := "Alice Profile"
	if _, err := profStore.Patch(ctx, "alice", profile.PatchInput{DisplayName: &aliceName}); err != nil {
		t.Fatal(err)
	}
	if _, err := profStore.SetAvatarMeta(ctx, "alice", profile.AvatarMeta{
		UserID:      "alice",
		ContentType: "image/png",
		ETag:        "etag-alice-typing",
		SizeBytes:   16,
	}); err != nil {
		t.Fatal(err)
	}
	presTracker.ApplyWebhookEvent("participant_joined", ch.RoomName(), "bob", "Bob Presence")
	carolUser, err := userStore.Create(ctx, users.CreateInput{
		Identity:    "carol",
		DisplayName: "Carol User",
	})
	if err != nil {
		t.Fatal(err)
	}

	h := NewHandlerWithOptions(
		cfg, chStore, minter, minter, logger,
		WithPublicEventHub(hub),
		WithEventLog(evLog),
		WithAuditStore(auditStore),
		WithPolicyStore(polStore),
		WithProfileStore(profStore),
		WithPresenceTracker(presTracker),
		WithUserStore(userStore),
		WithMessageStore(message.NewMemoryStore()),
	)
	aliceAuth := mintBearerForTest(t, minter, "alice", ch.RoomName())
	bobAuth := mintBearerForTest(t, minter, "bob", ch.RoomName())
	carolAuth := mintBearerForTest(t, minter, carolUser.Identity, ch.RoomName())

	_, _, pubSub := hub.subscribeWithReplayForIdentity(0, 32, []string{PublicEventTypingUpdated}, "")
	defer pubSub.close()
	_, _, aliceSub := hub.subscribeWithReplayForIdentity(0, 32, []string{PublicEventTypingUpdated}, "alice")
	defer aliceSub.close()
	_, _, bobSub := hub.subscribeWithReplayForIdentity(0, 32, []string{PublicEventTypingUpdated}, "bob")
	defer bobSub.close()

	// Channel typing: 404 missing channel, 401 unauth, 400 malformed/unknown/multi-object JSON.
	w := httptest.NewRecorder()
	h.ServeHTTP(w, httptest.NewRequest(http.MethodPost, "/api/v1/channels/missing/typing", nil))
	if w.Code != http.StatusNotFound {
		t.Fatalf("missing channel status=%d want 404", w.Code)
	}

	w = httptest.NewRecorder()
	h.ServeHTTP(w, httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+ch.ID+"/typing", nil))
	if w.Code != http.StatusUnauthorized {
		t.Fatalf("unauth channel typing status=%d want 401", w.Code)
	}

	for _, badBody := range []string{`{"unknown":true}`, `{bad`, `{}{}`} {
		req := httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+ch.ID+"/typing", strings.NewReader(badBody))
		req.Header.Set("Authorization", aliceAuth)
		w = httptest.NewRecorder()
		h.ServeHTTP(w, req)
		if w.Code != http.StatusBadRequest {
			t.Fatalf("bad body %q status=%d want 400", badBody, w.Code)
		}
	}

	// Default is_typing=true on empty body and {}.
	for _, body := range []string{"", `{}`} {
		req := httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+ch.ID+"/typing", strings.NewReader(body))
		req.Header.Set("Authorization", aliceAuth)
		w = httptest.NewRecorder()
		h.ServeHTTP(w, req)
		if w.Code != http.StatusOK {
			t.Fatalf("channel typing body=%q status=%d body=%s", body, w.Code, w.Body.String())
		}
		var resp typingStatusResponse
		if err := json.Unmarshal(w.Body.Bytes(), &resp); err != nil {
			t.Fatal(err)
		}
		if resp.Scope != "channel" || resp.ChannelID != ch.ID || resp.Identity != "alice" || !resp.IsTyping || resp.ExpiresAt == nil {
			t.Fatalf("unexpected channel typing response: %+v", resp)
		}
		ev := <-pubSub.events
		if ev.ID != 0 || ev.Typing == nil || ev.Typing.DisplayName != "Alice Profile" || !ev.Typing.HasAvatar || ev.Typing.AvatarETag != "etag-alice-typing" {
			t.Fatalf("unexpected alice channel typing event: %+v", ev)
		}
	}

	// Profile precedence: bob -> presence, carol -> users.
	req := httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+ch.ID+"/typing", strings.NewReader(`{}`))
	req.Header.Set("Authorization", bobAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusOK {
		t.Fatalf("bob typing status=%d", w.Code)
	}
	bobEv := <-pubSub.events
	if bobEv.Typing == nil || bobEv.Typing.DisplayName != "Bob Presence" || bobEv.Typing.HasAvatar || bobEv.Typing.AvatarETag != "" {
		t.Fatalf("unexpected bob typing event enrichment: %+v", bobEv)
	}

	req = httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+ch.ID+"/typing", strings.NewReader(`{}`))
	req.Header.Set("Authorization", carolAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusOK {
		t.Fatalf("carol typing status=%d", w.Code)
	}
	carolEv := <-pubSub.events
	if carolEv.Typing == nil || carolEv.Typing.DisplayName != "Carol User" || carolEv.Typing.HasAvatar || carolEv.Typing.AvatarETag != "" {
		t.Fatalf("unexpected carol typing event enrichment: %+v", carolEv)
	}

	// Explicit false stop emits event without expires_at; duplicate false does NOT emit.
	req = httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+ch.ID+"/typing", strings.NewReader(`{"is_typing":false}`))
	req.Header.Set("Authorization", aliceAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusOK {
		t.Fatalf("alice stop status=%d", w.Code)
	}
	if strings.Contains(w.Body.String(), "expires_at") {
		t.Fatalf("stop response must omit expires_at: %s", w.Body.String())
	}
	stopEv := <-pubSub.events
	if stopEv.Typing == nil || stopEv.Typing.IsTyping || stopEv.Typing.ExpiresAt != nil {
		t.Fatalf("unexpected stop event: %+v", stopEv)
	}
	req = httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+ch.ID+"/typing", strings.NewReader(`{"is_typing":false}`))
	req.Header.Set("Authorization", aliceAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusOK {
		t.Fatalf("alice duplicate stop status=%d", w.Code)
	}
	select {
	case dupEv := <-pubSub.events:
		t.Fatalf("duplicate stop emitted spurious SSE event: %+v", dupEv)
	default:
	}

	// Default 60/min allows 3s heartbeats + stop comfortably (25 requests -> all 200).
	for i := 0; i < 25; i++ {
		req = httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+ch.ID+"/typing", strings.NewReader(`{}`))
		req.Header.Set("Authorization", aliceAuth)
		w = httptest.NewRecorder()
		h.ServeHTTP(w, req)
		if w.Code != http.StatusOK {
			t.Fatalf("default 60/min failed on request %d: status=%d", i, w.Code)
		}
	}

	// Direct typing: Cache-Control: no-store, 401, 400 self-DM, 403 spoofed/third-party.
	w = httptest.NewRecorder()
	h.ServeHTTP(w, httptest.NewRequest(http.MethodPost, "/api/v1/direct-messages/bob/typing", nil))
	if w.Code != http.StatusUnauthorized || w.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("unauth DM typing code=%d cache=%q", w.Code, w.Header().Get("Cache-Control"))
	}

	req = httptest.NewRequest(http.MethodPost, "/api/v1/direct-messages/alice/typing", nil)
	req.Header.Set("Authorization", aliceAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusBadRequest || w.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("self DM typing code=%d cache=%q body=%s", w.Code, w.Header().Get("Cache-Control"), w.Body.String())
	}

	req = httptest.NewRequest(http.MethodPost, "/api/v1/direct-messages/bob/typing?peer=charlie", nil)
	req.Header.Set("Authorization", aliceAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusForbidden || w.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("third-party DM typing code=%d cache=%q", w.Code, w.Header().Get("Cache-Control"))
	}

	// Drain earlier channel typing events before testing private DM typing delivery.
	for _, sub := range []*publicEventSub{aliceSub, bobSub} {
		for {
			select {
			case <-sub.events:
			default:
				goto drained
			}
		}
	drained:
	}

	// Valid DM typing -> delivered to alice & bob only, zero logging.
	req = httptest.NewRequest(http.MethodPost, "/api/v1/direct-messages/bob/typing", strings.NewReader(`{}`))
	req.Header.Set("Authorization", aliceAuth)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusOK || w.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("valid DM typing code=%d cache=%q body=%s", w.Code, w.Header().Get("Cache-Control"), w.Body.String())
	}
	var dmResp typingStatusResponse
	if err := json.Unmarshal(w.Body.Bytes(), &dmResp); err != nil {
		t.Fatal(err)
	}
	if dmResp.Scope != "direct" || dmResp.PeerIdentity != "bob" || dmResp.Identity != "alice" || !dmResp.IsTyping || dmResp.ExpiresAt == nil {
		t.Fatalf("unexpected DM typing response: %+v", dmResp)
	}
	select {
	case ev := <-bobSub.events:
		if ev.ID != 0 || ev.Typing == nil || ev.Typing.Scope != "direct" || ev.Typing.PeerIdentity != "bob" {
			t.Fatalf("unexpected bob DM typing event: %+v", ev)
		}
	default:
		t.Fatal("expected bob to receive DM typing event")
	}
	select {
	case ev := <-aliceSub.events:
		if ev.ID != 0 || ev.Typing == nil || ev.Typing.Scope != "direct" {
			t.Fatalf("unexpected alice DM typing event: %+v", ev)
		}
	default:
		t.Fatal("expected alice to receive DM typing event")
	}

	// Policy block -> 403 on both channel and DM typing.
	if _, err := polStore.CreateBan(ctx, policy.CreateBanInput{
		Identity: "banned-user",
		Reason:   "spam",
	}); err != nil {
		t.Fatal(err)
	}
	bannedAuth := mintBearerForTest(t, minter, "banned-user", ch.RoomName())
	for _, targetURL := range []string{"/api/v1/channels/" + ch.ID + "/typing", "/api/v1/direct-messages/bob/typing"} {
		req = httptest.NewRequest(http.MethodPost, targetURL, strings.NewReader(`{}`))
		req.Header.Set("Authorization", bannedAuth)
		w = httptest.NewRecorder()
		h.ServeHTTP(w, req)
		if w.Code != http.StatusForbidden {
			t.Fatalf("banned typing %s status=%d want 403", targetURL, w.Code)
		}
	}

	// Zero DM typing leakage in eventLog, auditStore, or handler slog output
	// (loggingMiddleware emits generic msg="http request" access lines and is out of scope).
	for _, line := range strings.Split(strings.TrimSpace(logBuf.String()), "\n") {
		if line == "" || strings.Contains(line, `msg="http request"`) {
			continue
		}
		if strings.Contains(line, "direct_typing") || strings.Contains(line, "typing_updated") || strings.Contains(line, "bob") || strings.Contains(line, "alice") || strings.Contains(line, "is_typing") {
			t.Fatalf("slog leaked DM typing details: %s", line)
		}
	}
	if strings.Contains(logBuf.String(), "direct_typing") || strings.Contains(logBuf.String(), "typing_updated") || strings.Contains(logBuf.String(), "is_typing") {
		t.Fatalf("slog leaked DM typing state: %s", logBuf.String())
	}
	for _, entry := range evLog.List("", 200) {
		raw, _ := json.Marshal(entry)
		if strings.Contains(string(raw), "typing") {
			t.Fatalf("eventLog leaked typing details: %s", raw)
		}
	}
	auditPage, err := auditStore.Query(ctx, audit.Query{Limit: 100})
	if err != nil {
		t.Fatal(err)
	}
	for _, entry := range auditPage.Entries {
		raw, _ := json.Marshal(entry)
		if strings.Contains(string(raw), "typing") {
			t.Fatalf("auditStore leaked typing details: %s", raw)
		}
	}
}

func TestTypingRateLimiter_OverrideAndDisable(t *testing.T) {
	newServer := func(limit int) (http.Handler, *channel.Channel, *livekit.Minter, *bytes.Buffer, *events.Log) {
		var logBuf bytes.Buffer
		logger := slog.New(slog.NewTextHandler(&logBuf, nil))
		cfg := config.Config{
			GuestDirectMessages: true,
			ListenAddr:          ":0",
			LiveKitURL:          "ws://localhost:7880",
			LiveKitAPIKey:       "devkey",
			LiveKitAPISecret:    "secret-test-key",
			ServerName:          "Mumbo",
			ServerVersion:       "0.1.0",
			ProtocolVersion:     "1",
			TokenTTL:            time.Hour,
		}
		chStore := channel.NewStore()
		ch, err := chStore.Create(channel.CreateRequest{ParentID: channel.RootChannelID, Name: "RL"})
		if err != nil {
			t.Fatal(err)
		}
		minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
		if err != nil {
			t.Fatal(err)
		}
		evLog := events.NewLog(64)
		h := NewHandlerWithOptions(cfg, chStore, minter, minter, logger,
			WithEventLog(evLog),
			WithTypingRateLimiter(limit),
		)
		return h, &ch, minter, &logBuf, evLog
	}

	// Tight limit returns 429 + Retry-After, and DM rate limit writes zero logs.
	h, ch, minter, logBuf, evLog := newServer(2)
	aliceAuth := mintBearerForTest(t, minter, "alice", ch.RoomName())
	for i := 0; i < 2; i++ {
		req := httptest.NewRequest(http.MethodPost, "/api/v1/direct-messages/bob/typing", strings.NewReader(`{}`))
		req.Header.Set("Authorization", aliceAuth)
		w := httptest.NewRecorder()
		h.ServeHTTP(w, req)
		if w.Code != http.StatusOK {
			t.Fatalf("DM typing #%d status=%d want 200", i+1, w.Code)
		}
	}
	req := httptest.NewRequest(http.MethodPost, "/api/v1/direct-messages/bob/typing", strings.NewReader(`{}`))
	req.Header.Set("Authorization", aliceAuth)
	w := httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusTooManyRequests || w.Header().Get("Retry-After") == "" {
		t.Fatalf("expected 429 + Retry-After on DM typing, got status=%d Retry-After=%q", w.Code, w.Header().Get("Retry-After"))
	}
	for _, line := range strings.Split(strings.TrimSpace(logBuf.String()), "\n") {
		if line == "" || strings.Contains(line, `msg="http request"`) {
			continue
		}
		t.Fatalf("DM typing rate limit leaked handler log: %s", line)
	}
	if strings.Contains(logBuf.String(), "rate_limit") || strings.Contains(logBuf.String(), "direct_typing") || strings.Contains(logBuf.String(), "is_typing") || len(evLog.List("", 50)) != 0 {
		t.Fatalf("DM typing rate limit leaked logs: slog=%q events=%v", logBuf.String(), evLog.List("", 50))
	}

	// Non-positive disables limiting.
	hDisabled, ch2, minter2, _, _ := newServer(0)
	bobAuth := mintBearerForTest(t, minter2, "bob", ch2.RoomName())
	for i := 0; i < 10; i++ {
		req := httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+ch2.ID+"/typing", strings.NewReader(`{}`))
		req.Header.Set("Authorization", bobAuth)
		w := httptest.NewRecorder()
		hDisabled.ServeHTTP(w, req)
		if w.Code != http.StatusOK {
			t.Fatalf("disabled limiter failed on req %d: status=%d", i, w.Code)
		}
	}
}
