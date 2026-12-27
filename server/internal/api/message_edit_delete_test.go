package api

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/acl"
	"github.com/mumbo-org/mumbo/server/internal/attachments"
	"github.com/mumbo-org/mumbo/server/internal/audit"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/message"
	"github.com/mumbo-org/mumbo/server/internal/rbac"
	"github.com/mumbo-org/mumbo/server/internal/users"
)

func seedTestAttachment(t *testing.T, store attachments.Store, uploader string) string {
	t.Helper()
	id := attachments.NewID()
	meta := attachments.Metadata{
		ID:               id,
		MIMEType:         "image/png",
		ThumbMIMEType:    "image/jpeg",
		Width:            10,
		Height:           10,
		ThumbWidth:       10,
		ThumbHeight:      10,
		SizeBytes:        4,
		ThumbSizeBytes:   4,
		ETag:             "etag-" + id,
		ThumbETag:        "tetag-" + id,
		UploaderIdentity: uploader,
		CreatedAt:        time.Now().UTC(),
		ExpiresAt:        time.Now().UTC().Add(time.Hour),
	}
	if _, err := store.Put(context.Background(), meta, []byte("orig"), []byte("thmb")); err != nil {
		t.Fatalf("seed attachment %s: %v", id, err)
	}
	return id
}

func doJSONAuthReq(t *testing.T, h http.Handler, method, path, token string, body any) *httptest.ResponseRecorder {
	t.Helper()
	var buf bytes.Buffer
	if body != nil {
		if err := json.NewEncoder(&buf).Encode(body); err != nil {
			t.Fatalf("encode request body: %v", err)
		}
	}
	req := httptest.NewRequest(method, path, &buf)
	req.Header.Set("Content-Type", "application/json")
	if token != "" {
		req.Header.Set("Authorization", token)
	}
	w := httptest.NewRecorder()
	h.ServeHTTP(w, req)
	return w
}

func TestChannelMessageEditDeletePermissionsTombstoneAndReplayScrub(t *testing.T) {
	cfg := config.Config{
		ListenAddr:       ":0",
		LiveKitURL:       "ws://localhost:7880",
		LiveKitAPIKey:    "devkey",
		LiveKitAPISecret: "secret-test-key",
		ServerName:       "Mumbo",
		ServerVersion:    "0.1.0",
		ProtocolVersion:  "1",
		TokenTTL:         time.Hour,
	}
	chStore := channel.NewStore()
	general, err := chStore.Create(channel.CreateRequest{ParentID: channel.RootChannelID, Name: "General"})
	if err != nil {
		t.Fatal(err)
	}
	other, err := chStore.Create(channel.CreateRequest{ParentID: channel.RootChannelID, Name: "Other"})
	if err != nil {
		t.Fatal(err)
	}
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatal(err)
	}
	hub := NewPublicEventHub(64)
	evLog := events.NewLog(64)
	attStore := attachments.NewMemoryStore(attachments.StoreOptions{})
	msgStore := message.NewMemoryStore()
	aclStore := acl.NewMemoryStore()
	rbacStore := rbac.NewMemoryStore()
	userStore := users.NewMemoryStore()

	// Seed users: mod has Moderator role (manage_messages by default), bob is plain member.
	if _, err := userStore.Create(context.Background(), users.CreateInput{
		Identity: "usr_mod", DisplayName: "Mod", Roles: []string{rbac.RoleModerator},
	}); err != nil {
		t.Fatal(err)
	}
	if _, err := userStore.Create(context.Background(), users.CreateInput{
		Identity: "bob", DisplayName: "Bob", Roles: []string{rbac.RoleMember},
	}); err != nil {
		t.Fatal(err)
	}

	h := NewHandlerWithOptions(cfg, chStore, minter, minter, nil,
		WithPublicEventHub(hub),
		WithEventLog(evLog),
		WithAttachmentStore(attStore),
		WithMessageStore(msgStore),
		WithACLStore(aclStore),
		WithRBACStore(rbacStore),
		WithUserStore(userStore),
	)

	aliceTok := mintBearerForTest(t, minter, "alice", general.RoomName())
	bobTok := mintBearerForTest(t, minter, "bob", general.RoomName())
	modTok := mintBearerForTest(t, minter, "usr_mod", general.RoomName())

	// Capture event ID before message creation so we can verify replay scrubbing.
	hub.mu.RLock()
	beforeCreateID := hub.nextID - 1
	hub.mu.RUnlock()

	// Alice posts a message with an attachment and mention.
	attID := seedTestAttachment(t, attStore, "alice")
	createW := doJSONAuthReq(t, h, http.MethodPost, "/api/v1/channels/"+general.ID+"/messages", aliceTok, map[string]any{
		"client_msg_id":      "10000000-0000-4000-8000-000000000001",
		"body":               "initial secret text @bob",
		"mention_identities": []string{"bob"},
		"attachment_ids":     []string{attID},
	})
	if createW.Code != http.StatusCreated {
		t.Fatalf("create failed: %d %s", createW.Code, createW.Body.String())
	}
	var created messageMutationResponse
	if err := json.Unmarshal(createW.Body.Bytes(), &created); err != nil {
		t.Fatal(err)
	}
	msgID := created.Message.ID
	msgSeq := created.Message.Seq

	// Bob sets read cursor at msgID (unread=0).
	rcW := doJSONAuthReq(t, h, http.MethodPut, "/api/v1/channels/"+general.ID+"/read-cursor", bobTok, map[string]any{
		"last_read_message_id": msgID,
	})
	if rcW.Code != http.StatusOK {
		t.Fatalf("set read cursor failed: %d %s", rcW.Code, rcW.Body.String())
	}

	// Wrong channel ID returns 404 (no existence leak).
	if w := doJSONAuthReq(t, h, http.MethodPatch, "/api/v1/channels/"+other.ID+"/messages/"+msgID, aliceTok, map[string]any{"body": "nope"}); w.Code != http.StatusNotFound {
		t.Fatalf("wrong channel PATCH status=%d want 404", w.Code)
	}
	if w := doJSONAuthReq(t, h, http.MethodDelete, "/api/v1/channels/"+other.ID+"/messages/"+msgID, modTok, nil); w.Code != http.StatusNotFound {
		t.Fatalf("wrong channel DELETE status=%d want 404", w.Code)
	}

	// Non-author Bob gets 403 on both PATCH and DELETE.
	if w := doJSONAuthReq(t, h, http.MethodPatch, "/api/v1/channels/"+general.ID+"/messages/"+msgID, bobTok, map[string]any{"body": "nope"}); w.Code != http.StatusForbidden {
		t.Fatalf("bob PATCH status=%d want 403", w.Code)
	}
	if w := doJSONAuthReq(t, h, http.MethodDelete, "/api/v1/channels/"+general.ID+"/messages/"+msgID, bobTok, nil); w.Code != http.StatusForbidden {
		t.Fatalf("bob DELETE status=%d want 403", w.Code)
	}

	// Moderator with manage_messages CANNOT edit Alice's message (403).
	if w := doJSONAuthReq(t, h, http.MethodPatch, "/api/v1/channels/"+general.ID+"/messages/"+msgID, modTok, map[string]any{"body": "mod edit"}); w.Code != http.StatusForbidden {
		t.Fatalf("mod PATCH status=%d want 403", w.Code)
	}

	// Raw HTML validation is reused on PATCH.
	if w := doJSONAuthReq(t, h, http.MethodPatch, "/api/v1/channels/"+general.ID+"/messages/"+msgID, aliceTok, map[string]any{"body": "<script>alert(1)</script>"}); w.Code != http.StatusBadRequest {
		t.Fatalf("raw HTML PATCH status=%d want 400", w.Code)
	}

	// Alice edits her message: edited_at set, attachment preserved, unread NOT bumped, message_updated emitted.
	_, _, sub := hub.subscribeWithReplay(0, 16, []string{PublicEventMessageUpdated, PublicEventMessageDeleted})
	defer sub.close()

	updW := doJSONAuthReq(t, h, http.MethodPatch, "/api/v1/channels/"+general.ID+"/messages/"+msgID, aliceTok, map[string]any{
		"body":               "edited secret text @mod",
		"mention_identities": []string{"usr_mod"},
	})
	if updW.Code != http.StatusOK {
		t.Fatalf("alice PATCH failed: %d %s", updW.Code, updW.Body.String())
	}
	var updated messageMutationResponse
	if err := json.Unmarshal(updW.Body.Bytes(), &updated); err != nil {
		t.Fatal(err)
	}
	if updated.Message.Body != "edited secret text @mod" || updated.Message.EditedAt == nil || updated.Message.Seq != msgSeq || len(updated.Message.AttachmentIDs) != 1 {
		t.Fatalf("unexpected updated message: %+v", updated.Message)
	}
	if cur, err := msgStore.GetReadCursor("bob", general.ID); err != nil || cur.UnreadCount != 0 {
		t.Fatalf("edit must not bump unread count: %+v err=%v", cur, err)
	}
	select {
	case ev := <-sub.events:
		if ev.Type != PublicEventMessageUpdated || ev.Message == nil || ev.Message.Body != "edited secret text @mod" {
			t.Fatalf("unexpected update event: %+v", ev)
		}
	case <-time.After(time.Second):
		t.Fatal("timed out waiting for message_updated event")
	}

	// Moderator deletes Alice's message (manage_messages).
	delW := doJSONAuthReq(t, h, http.MethodDelete, "/api/v1/channels/"+general.ID+"/messages/"+msgID, modTok, nil)
	if delW.Code != http.StatusOK {
		t.Fatalf("mod DELETE failed: %d %s", delW.Code, delW.Body.String())
	}
	var delResp messageDeleteResponse
	if err := json.Unmarshal(delW.Body.Bytes(), &delResp); err != nil {
		t.Fatal(err)
	}
	if !delResp.Deleted || delResp.AlreadyDeleted || delResp.Message.DeletedAt == nil || delResp.Message.ID != msgID || delResp.Message.Seq != msgSeq ||
		delResp.Message.Body != "" || len(delResp.Message.MentionIdentities) != 0 || len(delResp.Message.AttachmentIDs) != 0 {
		t.Fatalf("unexpected tombstone delete response: %+v", delResp)
	}
	select {
	case ev := <-sub.events:
		if ev.Type != PublicEventMessageDeleted || ev.Message == nil || ev.Message.Body != "" || ev.Message.DeletedAt == nil {
			t.Fatalf("unexpected delete event: %+v", ev)
		}
	case <-time.After(time.Second):
		t.Fatal("timed out waiting for message_deleted event")
	}

	// Unreferenced attachment must be deleted.
	if _, err := attStore.GetMetadata(context.Background(), attID); !errors.Is(err, attachments.ErrNotFound) {
		t.Fatalf("expected unreferenced attachment %s deleted, got err=%v", attID, err)
	}

	// Repeating DELETE is idempotent and emits NO second event.
	delW2 := doJSONAuthReq(t, h, http.MethodDelete, "/api/v1/channels/"+general.ID+"/messages/"+msgID, aliceTok, nil)
	if delW2.Code != http.StatusOK {
		t.Fatalf("repeat DELETE failed: %d %s", delW2.Code, delW2.Body.String())
	}
	var delResp2 messageDeleteResponse
	if err := json.Unmarshal(delW2.Body.Bytes(), &delResp2); err != nil {
		t.Fatal(err)
	}
	if !delResp2.AlreadyDeleted || !delResp2.Message.DeletedAt.Equal(*delResp.Message.DeletedAt) {
		t.Fatalf("repeat DELETE should be idempotent: first=%+v second=%+v", delResp, delResp2)
	}
	select {
	case ev := <-sub.events:
		t.Fatalf("repeat DELETE must not publish second event, got %+v", ev)
	case <-time.After(50 * time.Millisecond):
	}

	// Editing a deleted tombstone returns 409 message_deleted.
	if w := doJSONAuthReq(t, h, http.MethodPatch, "/api/v1/channels/"+general.ID+"/messages/"+msgID, aliceTok, map[string]any{"body": "resurrect"}); w.Code != http.StatusConflict {
		t.Fatalf("PATCH deleted tombstone status=%d want 409", w.Code)
	}

	// Replaying SSE events from before creation must NOT leak original OR edited text!
	if beforeCreateID == 0 {
		beforeCreateID = 1
	}
	replayed, _, replaySub := hub.subscribeWithReplay(beforeCreateID, 16, nil)
	replaySub.close()
	rawReplayed, _ := json.Marshal(replayed)
	if strings.Contains(string(rawReplayed), "initial secret text") || strings.Contains(string(rawReplayed), "edited secret text") {
		t.Fatalf("replay buffer leaked deleted text via subscribeWithReplay: %s", rawReplayed)
	}
	hub.mu.RLock()
	rawItems, _ := json.Marshal(hub.items)
	hub.mu.RUnlock()
	if strings.Contains(string(rawItems), "initial secret text") || strings.Contains(string(rawItems), "edited secret text") {
		t.Fatalf("replay buffer leaked deleted text: %s", rawItems)
	}

	// History & eventLog must not contain deleted text.
	histW := doJSONAuthReq(t, h, http.MethodGet, "/api/v1/channels/"+general.ID+"/messages", bobTok, nil)
	if strings.Contains(histW.Body.String(), "initial secret text") || strings.Contains(histW.Body.String(), "edited secret text") {
		t.Fatalf("history leaked deleted text: %s", histW.Body.String())
	}
	for _, ev := range evLog.List("", 100) {
		eb, _ := json.Marshal(ev)
		if strings.Contains(string(eb), "initial secret text") || strings.Contains(string(eb), "edited secret text") {
			t.Fatalf("eventLog leaked message text: %s", eb)
		}
	}

	// Read cursor remains valid after delete.
	if cur, err := msgStore.GetReadCursor("bob", general.ID); err != nil || cur.LastReadMessageID != msgID || cur.LastReadSeq != msgSeq || cur.UnreadCount != 0 {
		t.Fatalf("read cursor regressed after delete: %+v err=%v", cur, err)
	}
}

func TestTreeBroadcastDeletePerCopyPreservesSharedAttachmentUntilLastCopyDeleted(t *testing.T) {
	cfg := config.Config{
		ListenAddr:       ":0",
		LiveKitURL:       "ws://localhost:7880",
		LiveKitAPIKey:    "devkey",
		LiveKitAPISecret: "secret-test-key",
		ServerName:       "Mumbo",
		ServerVersion:    "0.1.0",
		ProtocolVersion:  "1",
		TokenTTL:         time.Hour,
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
	attStore := attachments.NewMemoryStore(attachments.StoreOptions{})
	h := NewHandlerWithOptions(cfg, chStore, minter, minter, nil, WithAttachmentStore(attStore))

	aliceTok := mintBearerForTest(t, minter, "alice", parent.RoomName())
	attID := seedTestAttachment(t, attStore, "alice")
	w := doJSONAuthReq(t, h, http.MethodPost, "/api/v1/channels/"+parent.ID+"/messages/tree", aliceTok, map[string]any{
		"client_msg_id":  "20000000-0000-4000-8000-000000000001",
		"body":           "tree hello",
		"attachment_ids": []string{attID},
	})
	if w.Code != http.StatusCreated {
		t.Fatalf("tree broadcast failed: %d %s", w.Code, w.Body.String())
	}
	var tb treeBroadcastResponse
	if err := json.Unmarshal(w.Body.Bytes(), &tb); err != nil {
		t.Fatal(err)
	}
	if len(tb.Messages) != 2 {
		t.Fatalf("expected 2 tree copies, got %d", len(tb.Messages))
	}
	parentMsg, childMsg := tb.Messages[0], tb.Messages[1]
	if parentMsg.ChannelID != parent.ID {
		parentMsg, childMsg = childMsg, parentMsg
	}

	// Edit parent copy only; child copy remains untouched.
	updW := doJSONAuthReq(t, h, http.MethodPatch, "/api/v1/channels/"+parent.ID+"/messages/"+parentMsg.ID, aliceTok, map[string]any{
		"body": "parent edited",
	})
	if updW.Code != http.StatusOK {
		t.Fatalf("edit parent copy failed: %d %s", updW.Code, updW.Body.String())
	}
	childHist := doJSONAuthReq(t, h, http.MethodGet, "/api/v1/channels/"+child.ID+"/messages", aliceTok, nil)
	if !strings.Contains(childHist.Body.String(), "tree hello") {
		t.Fatalf("editing parent copy mutated child copy: %s", childHist.Body.String())
	}

	// Delete parent copy: shared attachment MUST remain because child copy still references it.
	if w := doJSONAuthReq(t, h, http.MethodDelete, "/api/v1/channels/"+parent.ID+"/messages/"+parentMsg.ID, aliceTok, nil); w.Code != http.StatusOK {
		t.Fatalf("delete parent copy failed: %d %s", w.Code, w.Body.String())
	}
	if _, err := attStore.GetMetadata(context.Background(), attID); err != nil {
		t.Fatalf("shared attachment deleted prematurely while child copy still referenced it: %v", err)
	}

	// Delete child copy: now attachment has zero refs and MUST be cleaned up.
	if w := doJSONAuthReq(t, h, http.MethodDelete, "/api/v1/channels/"+child.ID+"/messages/"+childMsg.ID, aliceTok, nil); w.Code != http.StatusOK {
		t.Fatalf("delete child copy failed: %d %s", w.Code, w.Body.String())
	}
	if _, err := attStore.GetMetadata(context.Background(), attID); !errors.Is(err, attachments.ErrNotFound) {
		t.Fatalf("expected shared attachment deleted after last copy removed, got err=%v", err)
	}
}

func TestDirectMessageEditDeletePrivacyAndNoManageMessagesBypass(t *testing.T) {
	var logBuf bytes.Buffer
	logger := slog.New(slog.NewTextHandler(&logBuf, nil))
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
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatal(err)
	}
	hub := NewPublicEventHub(64)
	evLog := events.NewLog(64)
	auditStore := audit.NewMemoryStore()
	userStore := users.NewMemoryStore()
	rbacStore := rbac.NewMemoryStore()

	// Grant bob Owner role (has manage_messages everywhere in channels), still MUST NOT apply to DMs.
	if _, err := userStore.Create(context.Background(), users.CreateInput{
		Identity: "bob", DisplayName: "Bob", Roles: []string{rbac.RoleOwner},
	}); err != nil {
		t.Fatal(err)
	}

	h := NewHandlerWithOptions(cfg, chStore, minter, minter, logger,
		WithPublicEventHub(hub),
		WithEventLog(evLog),
		WithAuditStore(auditStore),
		WithUserStore(userStore),
		WithRBACStore(rbacStore),
	)

	aliceTok := mintBearerForTest(t, minter, "alice", "mumbo-root")
	bobTok := mintBearerForTest(t, minter, "bob", "mumbo-root")
	charlieTok := mintBearerForTest(t, minter, "charlie", "mumbo-root")

	_, _, aliceSub := hub.subscribeWithReplayForIdentity(0, 16, nil, "alice")
	_, _, bobSub := hub.subscribeWithReplayForIdentity(0, 16, nil, "bob")
	_, _, charlieSub := hub.subscribeWithReplayForIdentity(0, 16, nil, "charlie")
	_, _, anonSub := hub.subscribeWithReplayForIdentity(0, 16, nil, "")
	defer aliceSub.close()
	defer bobSub.close()
	defer charlieSub.close()
	defer anonSub.close()

	createW := doJSONAuthReq(t, h, http.MethodPost, "/api/v1/direct-messages/bob", aliceTok, map[string]any{
		"client_msg_id": "30000000-0000-4000-8000-000000000001",
		"body":          "dm original secret",
	})
	if createW.Code != http.StatusCreated {
		t.Fatalf("create DM failed: %d %s", createW.Code, createW.Body.String())
	}
	var created messageMutationResponse
	if err := json.Unmarshal(createW.Body.Bytes(), &created); err != nil {
		t.Fatal(err)
	}
	dmID := created.Message.ID
	// Drain create + auto-advance read_cursor_updated events from alice/bob.
	for _, s := range []*publicEventSub{aliceSub, bobSub} {
		ev1 := <-s.events
		if ev1.Type != PublicEventDirectMessageCreated {
			t.Fatalf("expected %s, got %+v", PublicEventDirectMessageCreated, ev1)
		}
		ev2 := <-s.events
		if ev2.Type != PublicEventReadCursorUpdated {
			t.Fatalf("expected %s, got %+v", PublicEventReadCursorUpdated, ev2)
		}
	}

	// Wrong peer identity returns 404.
	if w := doJSONAuthReq(t, h, http.MethodPatch, "/api/v1/direct-messages/charlie/messages/"+dmID, aliceTok, map[string]any{"body": "nope"}); w.Code != http.StatusNotFound {
		t.Fatalf("wrong DM peer PATCH status=%d want 404", w.Code)
	}
	if w := doJSONAuthReq(t, h, http.MethodDelete, "/api/v1/direct-messages/charlie/messages/"+dmID, aliceTok, nil); w.Code != http.StatusNotFound {
		t.Fatalf("wrong DM peer DELETE status=%d want 404", w.Code)
	}

	// Owner-role recipient Bob CANNOT edit or delete Alice's DM (403).
	if w := doJSONAuthReq(t, h, http.MethodPatch, "/api/v1/direct-messages/alice/messages/"+dmID, bobTok, map[string]any{"body": "bob hijack"}); w.Code != http.StatusForbidden {
		t.Fatalf("bob owner PATCH DM status=%d want 403", w.Code)
	}
	if w := doJSONAuthReq(t, h, http.MethodDelete, "/api/v1/direct-messages/alice/messages/"+dmID, bobTok, nil); w.Code != http.StatusForbidden {
		t.Fatalf("bob owner DELETE DM status=%d want 403", w.Code)
	}
	// Third-party Charlie gets 404 (not in conversation with Alice/Bob).
	if w := doJSONAuthReq(t, h, http.MethodDelete, "/api/v1/direct-messages/bob/messages/"+dmID, charlieTok, nil); w.Code != http.StatusNotFound {
		t.Fatalf("charlie DELETE DM status=%d want 404", w.Code)
	}

	// mention_all on DM PATCH is rejected.
	if w := doJSONAuthReq(t, h, http.MethodPatch, "/api/v1/direct-messages/bob/messages/"+dmID, aliceTok, map[string]any{"body": "x", "mention_all": true}); w.Code != http.StatusBadRequest {
		t.Fatalf("DM PATCH mention_all status=%d want 400", w.Code)
	}

	// Alice edits DM: ephemeral direct_message_updated reaches ONLY alice and bob.
	updW := doJSONAuthReq(t, h, http.MethodPatch, "/api/v1/direct-messages/bob/messages/"+dmID, aliceTok, map[string]any{
		"body": "dm edited secret",
	})
	if updW.Code != http.StatusOK || updW.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("alice PATCH DM failed: code=%d cc=%q body=%s", updW.Code, updW.Header().Get("Cache-Control"), updW.Body.String())
	}
	for _, s := range []*publicEventSub{aliceSub, bobSub} {
		select {
		case ev := <-s.events:
			if ev.ID != 0 || ev.Type != PublicEventDirectMessageUpdated || ev.Message == nil || ev.Message.Body != "dm edited secret" {
				t.Fatalf("unexpected DM update event: %+v", ev)
			}
		case <-time.After(time.Second):
			t.Fatal("timed out waiting for direct_message_updated")
		}
	}

	// Alice deletes DM: ephemeral direct_message_deleted reaches ONLY alice and bob.
	delW := doJSONAuthReq(t, h, http.MethodDelete, "/api/v1/direct-messages/bob/messages/"+dmID, aliceTok, nil)
	if delW.Code != http.StatusOK || delW.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("alice DELETE DM failed: code=%d cc=%q body=%s", delW.Code, delW.Header().Get("Cache-Control"), delW.Body.String())
	}
	for _, s := range []*publicEventSub{aliceSub, bobSub} {
		select {
		case ev := <-s.events:
			if ev.ID != 0 || ev.Type != PublicEventDirectMessageDeleted || ev.Message == nil || ev.Message.Body != "" || ev.Message.DeletedAt == nil {
				t.Fatalf("unexpected DM delete event: %+v", ev)
			}
		case <-time.After(time.Second):
			t.Fatal("timed out waiting for direct_message_deleted")
		}
	}

	// Charlie and anonymous MUST receive ZERO events!
	for name, s := range map[string]*publicEventSub{"charlie": charlieSub, "anon": anonSub} {
		select {
		case ev := <-s.events:
			t.Fatalf("%s leaked private DM event: %+v", name, ev)
		case <-time.After(50 * time.Millisecond):
		}
	}

	// Zero DM leakage in ring buffer, eventLog, auditStore, or slog.
	hub.mu.RLock()
	hubLen := len(hub.items)
	hub.mu.RUnlock()
	if hubLen != 0 {
		t.Fatalf("expected public ring buffer empty for DMs, got %d items", hubLen)
	}
	if len(evLog.List("", 100)) != 0 {
		t.Fatalf("expected zero eventLog entries for DM lifecycle, got %+v", evLog.List("", 100))
	}
	auditPage, err := auditStore.Query(context.Background(), audit.Query{Limit: 100})
	if err != nil || len(auditPage.Entries) != 0 {
		t.Fatalf("expected zero audit entries for DM lifecycle, got %d err=%v", len(auditPage.Entries), err)
	}
	for _, line := range strings.Split(strings.TrimSpace(logBuf.String()), "\n") {
		if line == "" || strings.Contains(line, `msg="http request"`) {
			continue
		}
		if strings.Contains(line, "dm original secret") || strings.Contains(line, "dm edited secret") || strings.Contains(line, dmID) {
			t.Fatalf("slog leaked DM details: %s", line)
		}
	}

	// Sanity check DM conversation preview is cleared after tombstone delete.
	convW := doJSONAuthReq(t, h, http.MethodGet, "/api/v1/direct-messages", aliceTok, nil)
	if strings.Contains(convW.Body.String(), "dm original secret") || strings.Contains(convW.Body.String(), "dm edited secret") {
		t.Fatalf("DM inbox leaked deleted text: %s", convW.Body.String())
	}

	// PublicEventHub.Publish refuses direct_message_updated / direct_message_deleted directly.
	if ev := hub.Publish(PublicEvent{Type: PublicEventDirectMessageUpdated}); ev.ID != 0 {
		t.Fatalf("hub.Publish must refuse %s", PublicEventDirectMessageUpdated)
	}
	if ev := hub.Publish(PublicEvent{Type: PublicEventDirectMessageDeleted}); ev.ID != 0 {
		t.Fatalf("hub.Publish must refuse %s", PublicEventDirectMessageDeleted)
	}
}
