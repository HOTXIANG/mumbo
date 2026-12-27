package api

import (
	"context"
	"encoding/json"
	"net/http"
	"net/url"
	"strings"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/acl"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/message"
)

func TestChannelAndDirectReactionsPermissionsPrivacyAndEvents(t *testing.T) {
	cfg := config.Config{
		ListenAddr:          ":0",
		LiveKitURL:          "ws://localhost:7880",
		LiveKitAPIKey:       "devkey",
		LiveKitAPISecret:    "secret-test-key",
		ServerName:          "Mumbo",
		ServerVersion:       "0.1.0",
		ProtocolVersion:     "1",
		TokenTTL:            time.Hour,
		GuestDirectMessages: true,
	}
	chStore := channel.NewStore()
	general, err := chStore.Create(channel.CreateRequest{ParentID: channel.RootChannelID, Name: "General"})
	if err != nil {
		t.Fatal(err)
	}
	locked, err := chStore.Create(channel.CreateRequest{ParentID: channel.RootChannelID, Name: "Locked", Password: "pw"})
	if err != nil {
		t.Fatal(err)
	}
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatal(err)
	}
	hub := NewPublicEventHub(64)
	evLog := events.NewLog(64)
	msgStore := message.NewMemoryStore()
	aclStore := acl.NewMemoryStore()

	// Deny text_message to "muted" in General.
	if _, err := aclStore.Put(context.Background(), acl.PutInput{
		ChannelID:        general.ID,
		InheritParentACL: true,
		Rules: []acl.Rule{
			{
				ID:         "deny-muted-text",
				TargetType: acl.TargetIdentity,
				Target:     "muted",
				Deny:       []acl.Permission{acl.PermTextMessage},
			},
		},
	}); err != nil {
		t.Fatal(err)
	}

	h := NewHandlerWithOptions(cfg, chStore, minter, minter, nil,
		WithPublicEventHub(hub),
		WithEventLog(evLog),
		WithMessageStore(msgStore),
		WithACLStore(aclStore),
		WithMessageRateLimiter(50),
	)

	aliceTok := mintBearerForTest(t, minter, "alice", general.RoomName())
	bobTok := mintBearerForTest(t, minter, "bob", general.RoomName())
	carolTok := mintBearerForTest(t, minter, "carol", general.RoomName())
	mutedTok := mintBearerForTest(t, minter, "muted", general.RoomName())
	lockedTok := mintBearerForTest(t, minter, "alice", locked.RoomName())

	// Create a channel message and a password-protected channel message.
	createW := doJSONAuthReq(t, h, http.MethodPost, "/api/v1/channels/"+general.ID+"/messages", aliceTok, map[string]any{
		"client_msg_id": "20000000-0000-4000-8000-000000000001",
		"body":          "hello reactions",
	})
	if createW.Code != http.StatusCreated {
		t.Fatalf("create channel msg failed: %d %s", createW.Code, createW.Body.String())
	}
	var created messageMutationResponse
	if err := json.Unmarshal(createW.Body.Bytes(), &created); err != nil {
		t.Fatal(err)
	}
	msgID := created.Message.ID

	lockedCreateW := doJSONAuthReq(t, h, http.MethodPost, "/api/v1/channels/"+locked.ID+"/messages", lockedTok, map[string]any{
		"client_msg_id": "20000000-0000-4000-8000-000000000002",
		"body":          "secret room msg",
	})
	if lockedCreateW.Code != http.StatusCreated {
		t.Fatalf("create locked msg failed: %d %s", lockedCreateW.Code, lockedCreateW.Body.String())
	}
	var lockedCreated messageMutationResponse
	if err := json.Unmarshal(lockedCreateW.Body.Bytes(), &lockedCreated); err != nil {
		t.Fatal(err)
	}

	// Permission checks (#732): muted gets 403, non-member on password channel gets 403.
	if w := doJSONAuthReq(t, h, http.MethodPut, "/api/v1/channels/"+general.ID+"/messages/"+msgID+"/reactions/"+url.PathEscape("👍"), mutedTok, nil); w.Code != http.StatusForbidden {
		t.Fatalf("muted reaction status=%d want 403 (%s)", w.Code, w.Body.String())
	}
	if w := doJSONAuthReq(t, h, http.MethodPut, "/api/v1/channels/"+locked.ID+"/messages/"+lockedCreated.Message.ID+"/reactions/"+url.PathEscape("👍"), bobTok, nil); w.Code != http.StatusForbidden {
		t.Fatalf("non-member locked reaction status=%d want 403 (%s)", w.Code, w.Body.String())
	}

	// Validation: plain text, multi-emoji, encoded slash, digit, oversized, whitespace -> 400.
	for _, bad := range []string{
		"hello",
		url.PathEscape("👍😀"),
		"%2F",
		url.PathEscape("1"),
		url.PathEscape(strings.Repeat("👍", 20)),
		url.PathEscape(" 👍 "),
	} {
		w := doJSONAuthReq(t, h, http.MethodPut, "/api/v1/channels/"+general.ID+"/messages/"+msgID+"/reactions/"+bad, aliceTok, nil)
		if w.Code != http.StatusBadRequest {
			t.Fatalf("expected 400 for emoji %q, got %d (%s)", bad, w.Code, w.Body.String())
		}
	}
	// Malformed percent-encoding %ZZ returns 400 via both middleware and helper.
	badReq := &http.Request{
		Method: http.MethodPut,
		URL: &url.URL{
			Path:    "/api/v1/channels/" + general.ID + "/messages/" + msgID + "/reactions/%ZZ",
			RawPath: "/api/v1/channels/" + general.ID + "/messages/" + msgID + "/reactions/%ZZ",
		},
		Header: http.Header{"Authorization": []string{aliceTok}},
	}
	if _, err := extractReactionEmojiParam(badReq); err == nil {
		t.Fatalf("expected error for malformed percent-escape %%ZZ")
	}
	if w := doJSONAuthReq(t, h, http.MethodPut, "/api/v1/channels/"+general.ID+"/messages/"+msgID+"/reactions/", aliceTok, nil); w.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 for empty emoji segment, got %d (%s)", w.Code, w.Body.String())
	}

	// Subscribe SSE streams for alice, bob, carol.
	_, _, aliceSub := hub.subscribeWithReplayForIdentity(0, 16, []string{PublicEventMessageReactionsUpdated}, "alice")
	defer aliceSub.close()
	_, _, bobSub := hub.subscribeWithReplayForIdentity(0, 16, []string{PublicEventMessageReactionsUpdated}, "bob")
	defer bobSub.close()
	_, _, carolSub := hub.subscribeWithReplayForIdentity(0, 16, []string{PublicEventMessageReactionsUpdated}, "carol")
	defer carolSub.close()

	// Add skin-tone ZWJ reaction and verify idempotency + no reacted_by_me in SSE event.
	emoji := "👩🏽‍🚀"
	escaped := url.PathEscape(emoji)
	addW1 := doJSONAuthReq(t, h, http.MethodPut, "/api/v1/channels/"+general.ID+"/messages/"+msgID+"/reactions/"+escaped, aliceTok, nil)
	if addW1.Code != http.StatusOK {
		t.Fatalf("add reaction failed: %d %s", addW1.Code, addW1.Body.String())
	}
	var addResp1 messageReactionResponse
	if err := json.Unmarshal(addW1.Body.Bytes(), &addResp1); err != nil {
		t.Fatal(err)
	}
	if !addResp1.Changed || addResp1.Count != 1 || addResp1.Action != "added" || len(addResp1.Reactions) != 1 || !addResp1.Reactions[0].ReactedByMe {
		t.Fatalf("unexpected addResp1: %+v", addResp1)
	}

	// Duplicate PUT returns 200 changed=false and publishes NO second event.
	addW2 := doJSONAuthReq(t, h, http.MethodPut, "/api/v1/channels/"+general.ID+"/messages/"+msgID+"/reactions/"+escaped, aliceTok, nil)
	if addW2.Code != http.StatusOK {
		t.Fatalf("dup add reaction failed: %d %s", addW2.Code, addW2.Body.String())
	}
	var addResp2 messageReactionResponse
	if err := json.Unmarshal(addW2.Body.Bytes(), &addResp2); err != nil {
		t.Fatal(err)
	}
	if addResp2.Changed || addResp2.Count != 1 {
		t.Fatalf("expected changed=false count=1 on dup add: %+v", addResp2)
	}

	select {
	case ev := <-bobSub.events:
		raw, _ := json.Marshal(ev)
		if strings.Contains(string(raw), "reacted_by_me") {
			t.Fatalf("SSE event must NOT contain reacted_by_me: %s", raw)
		}
		if ev.Type != PublicEventMessageReactionsUpdated || ev.Reaction == nil || ev.Reaction.Emoji != emoji || ev.Reaction.Count != 1 || ev.Reaction.Actor != "alice" || ev.Reaction.Action != "added" || ev.Reaction.Scope != "channel" {
			t.Fatalf("unexpected channel reaction event: %+v", ev)
		}
	case <-time.After(time.Second):
		t.Fatal("timed out waiting for channel reaction event")
	}
	select {
	case ev := <-bobSub.events:
		t.Fatalf("duplicate PUT must not emit second event, got %+v", ev)
	case <-time.After(40 * time.Millisecond):
	}
	// Drain alice/carol channel events.
	<-aliceSub.events
	<-carolSub.events

	// List messages returns viewer-specific reacted_by_me.
	listAlice := doJSONAuthReq(t, h, http.MethodGet, "/api/v1/channels/"+general.ID+"/messages", aliceTok, nil)
	if !strings.Contains(listAlice.Body.String(), `"reacted_by_me":true`) {
		t.Fatalf("expected reacted_by_me:true for alice: %s", listAlice.Body.String())
	}
	listBob := doJSONAuthReq(t, h, http.MethodGet, "/api/v1/channels/"+general.ID+"/messages", bobTok, nil)
	if !strings.Contains(listBob.Body.String(), `"reacted_by_me":false`) {
		t.Fatalf("expected reacted_by_me:false for bob: %s", listBob.Body.String())
	}

	// Direct message reactions: event MUST reach ONLY alice and bob, NOT carol, and never enter eventLog.
	dmCreateW := doJSONAuthReq(t, h, http.MethodPost, "/api/v1/direct-messages/bob", aliceTok, map[string]any{
		"client_msg_id": "20000000-0000-4000-8000-000000000003",
		"body":          "private hello",
	})
	if dmCreateW.Code != http.StatusCreated {
		t.Fatalf("create dm failed: %d %s", dmCreateW.Code, dmCreateW.Body.String())
	}
	var dmCreated messageMutationResponse
	if err := json.Unmarshal(dmCreateW.Body.Bytes(), &dmCreated); err != nil {
		t.Fatal(err)
	}
	dmMsgID := dmCreated.Message.ID

	// Third-party carol cannot react to alice<->bob DM (returns 404).
	if w := doJSONAuthReq(t, h, http.MethodPut, "/api/v1/direct-messages/alice/messages/"+dmMsgID+"/reactions/"+url.PathEscape("❤️"), carolTok, nil); w.Code != http.StatusNotFound {
		t.Fatalf("expected 404 for third-party DM reaction, got %d (%s)", w.Code, w.Body.String())
	}

	evLogBefore := len(evLog.List("message_reactions_updated", 50))
	dmAddW := doJSONAuthReq(t, h, http.MethodPut, "/api/v1/direct-messages/alice/messages/"+dmMsgID+"/reactions/"+url.PathEscape("❤️"), bobTok, nil)
	if dmAddW.Code != http.StatusOK {
		t.Fatalf("dm add reaction failed: %d %s", dmAddW.Code, dmAddW.Body.String())
	}
	if dmAddW.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("expected Cache-Control: no-store on DM reaction response")
	}

	for _, sub := range []*publicEventSub{aliceSub, bobSub} {
		select {
		case ev := <-sub.events:
			raw, _ := json.Marshal(ev)
			if strings.Contains(string(raw), "reacted_by_me") {
				t.Fatalf("DM SSE event must NOT contain reacted_by_me: %s", raw)
			}
			if ev.ID != 0 || ev.Reaction == nil || ev.Reaction.Scope != "direct" || ev.Reaction.Emoji != "❤️" || ev.Reaction.Actor != "bob" || ev.Reaction.Action != "added" {
				t.Fatalf("unexpected DM reaction event: %+v", ev)
			}
		case <-time.After(time.Second):
			t.Fatal("timed out waiting for private DM reaction event")
		}
	}
	select {
	case ev := <-carolSub.events:
		t.Fatalf("third-party carol MUST NOT receive DM reaction event: %+v", ev)
	case <-time.After(50 * time.Millisecond):
	}
	if got := len(evLog.List("message_reactions_updated", 50)); got != evLogBefore {
		t.Fatalf("DM reaction must not be logged to eventLog: before=%d after=%d", evLogBefore, got)
	}

	// Verify 409 on 21st distinct emoji, 200 on existing emoji at cap, and DELETE idempotency.
	capMsgW := doJSONAuthReq(t, h, http.MethodPost, "/api/v1/channels/"+general.ID+"/messages", aliceTok, map[string]any{
		"client_msg_id": "20000000-0000-4000-8000-000000000004",
		"body":          "cap test msg",
	})
	if capMsgW.Code != http.StatusCreated {
		t.Fatalf("create cap msg failed: %d %s", capMsgW.Code, capMsgW.Body.String())
	}
	var capCreated messageMutationResponse
	if err := json.Unmarshal(capMsgW.Body.Bytes(), &capCreated); err != nil {
		t.Fatal(err)
	}
	capEmojis := []string{
		"😀", "😃", "😄", "😁", "😆", "😅", "🤣", "😂", "🙂", "😉",
		"😊", "😇", "🥰", "😍", "🤩", "😘", "😗", "😚", "😙", "😋",
	}
	for _, em := range capEmojis {
		if w := doJSONAuthReq(t, h, http.MethodPut, "/api/v1/channels/"+general.ID+"/messages/"+capCreated.Message.ID+"/reactions/"+url.PathEscape(em), aliceTok, nil); w.Code != http.StatusOK {
			t.Fatalf("cap PUT %s failed: %d %s", em, w.Code, w.Body.String())
		}
	}
	if w := doJSONAuthReq(t, h, http.MethodPut, "/api/v1/channels/"+general.ID+"/messages/"+capCreated.Message.ID+"/reactions/"+url.PathEscape("😛"), bobTok, nil); w.Code != http.StatusConflict {
		t.Fatalf("expected 409 on 21st distinct emoji, got %d (%s)", w.Code, w.Body.String())
	}
	if w := doJSONAuthReq(t, h, http.MethodPut, "/api/v1/channels/"+general.ID+"/messages/"+capCreated.Message.ID+"/reactions/"+url.PathEscape(capEmojis[0]), bobTok, nil); w.Code != http.StatusOK {
		t.Fatalf("expected 200 adding existing emoji at cap, got %d (%s)", w.Code, w.Body.String())
	}
	delPath := "/api/v1/channels/" + general.ID + "/messages/" + capCreated.Message.ID + "/reactions/" + url.PathEscape(capEmojis[0])
	delW1 := doJSONAuthReq(t, h, http.MethodDelete, delPath, bobTok, nil)
	if delW1.Code != http.StatusOK || !strings.Contains(delW1.Body.String(), `"changed":true`) {
		t.Fatalf("first DELETE reaction failed: %d %s", delW1.Code, delW1.Body.String())
	}
	delW2 := doJSONAuthReq(t, h, http.MethodDelete, delPath, bobTok, nil)
	if delW2.Code != http.StatusOK || !strings.Contains(delW2.Body.String(), `"changed":false`) {
		t.Fatalf("repeat DELETE reaction should be idempotent: %d %s", delW2.Code, delW2.Body.String())
	}

	// Verify 404 on deleted message.
	if w := doJSONAuthReq(t, h, http.MethodDelete, "/api/v1/channels/"+general.ID+"/messages/"+msgID, aliceTok, nil); w.Code != http.StatusOK {
		t.Fatalf("delete msg failed: %d %s", w.Code, w.Body.String())
	}
	if w := doJSONAuthReq(t, h, http.MethodPut, "/api/v1/channels/"+general.ID+"/messages/"+msgID+"/reactions/"+escaped, aliceTok, nil); w.Code != http.StatusNotFound {
		t.Fatalf("expected 404 reacting to deleted msg, got %d (%s)", w.Code, w.Body.String())
	}
}
