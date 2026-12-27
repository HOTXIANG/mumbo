package api

import (
	"bytes"
	"context"
	"encoding/json"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/acl"
	"github.com/mumbo-org/mumbo/server/internal/audit"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/message"
	"github.com/mumbo-org/mumbo/server/internal/observability"
	"github.com/mumbo-org/mumbo/server/internal/policy"
	"github.com/mumbo-org/mumbo/server/internal/retention"
)

func doGETAuthReq(t *testing.T, h http.Handler, path, bearer string) *httptest.ResponseRecorder {
	t.Helper()
	req := httptest.NewRequest(http.MethodGet, path, nil)
	if bearer != "" {
		req.Header.Set("Authorization", "Bearer "+bearer)
	}
	w := httptest.NewRecorder()
	h.ServeHTTP(w, req)
	return w
}

func TestChannelAndDirectMessageSearchSecurityValidationAndZeroQueryLeak(t *testing.T) {
	var logBuf bytes.Buffer
	logger := slog.New(slog.NewTextHandler(&logBuf, &slog.HandlerOptions{Level: slog.LevelDebug}))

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
		MessageRetentionTTL: 30 * 24 * time.Hour,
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
	evLog := events.NewLog(64)
	audStore := audit.NewMemoryStore()
	msgStore := message.NewMemoryStore()
	aclStore := acl.NewMemoryStore()
	polStore := policy.NewMemoryStore()
	retStore := retention.NewMemoryStore(retention.StoreOptions{MaxTTL: 90 * 24 * time.Hour})
	metrics := observability.NewMetrics(time.Now().UTC())

	// Deny enter on general to "outsider".
	if _, err := aclStore.Put(context.Background(), acl.PutInput{
		ChannelID:        general.ID,
		InheritParentACL: true,
		Rules: []acl.Rule{
			{
				ID:         "deny-outsider-enter",
				TargetType: acl.TargetIdentity,
				Target:     "outsider",
				Deny:       []acl.Permission{acl.PermEnter},
			},
		},
	}); err != nil {
		t.Fatal(err)
	}

	h := NewHandlerWithOptions(cfg, chStore, minter, minter, logger,
		WithEventLog(evLog),
		WithAuditStore(audStore),
		WithMessageStore(msgStore),
		WithACLStore(aclStore),
		WithPolicyStore(polStore),
		WithRetentionStore(retStore),
		WithMetrics(metrics),
		WithMessageRateLimiter(20),
	)

	aliceTok := mintBearerForTest(t, minter, "alice", general.RoomName())
	bobTok := mintBearerForTest(t, minter, "bob", general.RoomName())
	carolTok := mintBearerForTest(t, minter, "carol", general.RoomName())
	outsiderTok := mintBearerForTest(t, minter, "outsider", general.RoomName())
	lockedTok := mintBearerForTest(t, minter, "alice", locked.RoomName())

	const secretNeedle = "SECRET_SEARCH_NEEDLE_xyz_98765"

	// Seed channel messages (including literal %, _, \, Chinese/English mixed, reaction, deleted).
	m1, _, err := msgStore.Create(message.CreateInput{
		ClientMsgID:    "d0000000-0000-4000-8000-000000000001",
		Scope:          message.ScopeChannel,
		ChannelID:      general.ID,
		SenderIdentity: "alice",
		Body:           "Hello 你好 " + secretNeedle + " 100% foo_bar C:\\logs",
		AttachmentIDs:  []string{"att_00000000000000000000000000000001"},
	})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := msgStore.AddReaction(message.ReactionInput{
		MessageID: m1.ID,
		Scope:     message.ScopeChannel,
		ChannelID: general.ID,
		Identity:  "bob",
		Emoji:     "👍",
	}); err != nil {
		t.Fatal(err)
	}
	if _, _, err := msgStore.Create(message.CreateInput{
		ClientMsgID:    "d0000000-0000-4000-8000-000000000002",
		Scope:          message.ScopeChannel,
		ChannelID:      general.ID,
		SenderIdentity: "bob",
		Body:           "hello 1000 fooXbar C:logs",
	}); err != nil {
		t.Fatal(err)
	}
	delMsg, _, err := msgStore.Create(message.CreateInput{
		ClientMsgID:    "d0000000-0000-4000-8000-000000000003",
		Scope:          message.ScopeChannel,
		ChannelID:      general.ID,
		SenderIdentity: "alice",
		Body:           "deleted " + secretNeedle,
	})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := msgStore.Delete(message.DeleteInput{ID: delMsg.ID, Scope: message.ScopeChannel, ChannelID: general.ID}); err != nil {
		t.Fatal(err)
	}
	// Message in password-protected channel.
	if _, _, err := msgStore.Create(message.CreateInput{
		ClientMsgID:    "d0000000-0000-4000-8000-000000000004",
		Scope:          message.ScopeChannel,
		ChannelID:      locked.ID,
		SenderIdentity: "alice",
		Body:           "locked secret " + secretNeedle,
	}); err != nil {
		t.Fatal(err)
	}
	// Direct messages between alice and bob.
	dm1, _, err := msgStore.Create(message.CreateInput{
		ClientMsgID:       "d0000000-0000-4000-8000-000000000005",
		Scope:             message.ScopeDirect,
		SenderIdentity:    "alice",
		RecipientIdentity: "bob",
		Body:              "DM 私聊 " + secretNeedle + " 50%_ok\\",
		AttachmentIDs:     []string{"att_00000000000000000000000000000002"},
	})
	if err != nil {
		t.Fatal(err)
	}
	if _, _, err := msgStore.Create(message.CreateInput{
		ClientMsgID:       "d0000000-0000-4000-8000-000000000006",
		Scope:             message.ScopeDirect,
		SenderIdentity:    "bob",
		RecipientIdentity: "alice",
		Body:              "DM reply 你好世界",
	}); err != nil {
		t.Fatal(err)
	}

	// 1. Auth & access checks.
	if w := doGETAuthReq(t, h, "/api/v1/channels/"+general.ID+"/messages/search?q=hello", ""); w.Code != http.StatusUnauthorized {
		t.Fatalf("missing token status=%d want 401", w.Code)
	}
	if w := doGETAuthReq(t, h, "/api/v1/channels/"+general.ID+"/messages/search?q=hello", outsiderTok); w.Code != http.StatusForbidden {
		t.Fatalf("denied enter status=%d want 403", w.Code)
	}
	if w := doGETAuthReq(t, h, "/api/v1/channels/"+locked.ID+"/messages/search?q="+url.QueryEscape(secretNeedle), bobTok); w.Code != http.StatusForbidden {
		t.Fatalf("wrong channel token on password channel status=%d want 403 (%s)", w.Code, w.Body.String())
	}
	if w := doGETAuthReq(t, h, "/api/v1/channels/"+locked.ID+"/messages/search?q="+url.QueryEscape(secretNeedle), lockedTok); w.Code != http.StatusOK {
		t.Fatalf("authorized locked channel search status=%d want 200 (%s)", w.Code, w.Body.String())
	}

	// 2. Channel search returns matching message with reactions attached, excludes deleted.
	w := doGETAuthReq(t, h, "/api/v1/channels/"+general.ID+"/messages/search?q="+url.QueryEscape(secretNeedle)+"&has=image&from=alice", bobTok)
	if w.Code != http.StatusOK {
		t.Fatalf("channel search status=%d want 200 (%s)", w.Code, w.Body.String())
	}
	var chResp messageListResponse
	if err := json.Unmarshal(w.Body.Bytes(), &chResp); err != nil {
		t.Fatal(err)
	}
	if len(chResp.Messages) != 1 || chResp.Messages[0].ID != m1.ID {
		t.Fatalf("unexpected channel search result: %+v", chResp.Messages)
	}
	if len(chResp.Messages[0].Reactions) != 1 || chResp.Messages[0].Reactions[0].Emoji != "👍" || !chResp.Messages[0].Reactions[0].ReactedByMe {
		t.Fatalf("expected attached reaction with reacted_by_me=true, got %+v", chResp.Messages[0].Reactions)
	}

	// Literal wildcard check via HTTP.
	for _, q := range []string{"100%", "foo_bar", `C:\logs`} {
		rw := doGETAuthReq(t, h, "/api/v1/channels/"+general.ID+"/messages/search?q="+url.QueryEscape(q), aliceTok)
		if rw.Code != http.StatusOK {
			t.Fatalf("literal %q status=%d (%s)", q, rw.Code, rw.Body.String())
		}
		var rr messageListResponse
		_ = json.Unmarshal(rw.Body.Bytes(), &rr)
		if len(rr.Messages) != 1 || rr.Messages[0].ID != m1.ID {
			t.Fatalf("literal %q matched %+v want [%s]", q, rr.Messages, m1.ID)
		}
	}

	// 3. DM search: participant succeeds with Cache-Control: no-store, from=alice/bob allowed, third-party blocked.
	dmW := doGETAuthReq(t, h, "/api/v1/direct-messages/alice/search?q="+url.QueryEscape(secretNeedle)+"&from=alice", bobTok)
	if dmW.Code != http.StatusOK {
		t.Fatalf("DM search status=%d want 200 (%s)", dmW.Code, dmW.Body.String())
	}
	if got := dmW.Header().Get("Cache-Control"); got != "no-store" {
		t.Fatalf("DM search Cache-Control=%q want no-store", got)
	}
	var dmResp directMessageListResponse
	if err := json.Unmarshal(dmW.Body.Bytes(), &dmResp); err != nil {
		t.Fatal(err)
	}
	if len(dmResp.Messages) != 1 || dmResp.Messages[0].ID != dm1.ID {
		t.Fatalf("unexpected DM search result: %+v", dmResp.Messages)
	}
	// Third-party from filter -> 403.
	if rw := doGETAuthReq(t, h, "/api/v1/direct-messages/alice/search?q=DM&from=carol", bobTok); rw.Code != http.StatusForbidden {
		t.Fatalf("third-party from status=%d want 403", rw.Code)
	}
	// Carol cannot read alice/bob DM messages and cannot probe cursor.
	carolW := doGETAuthReq(t, h, "/api/v1/direct-messages/bob/search?q="+url.QueryEscape(secretNeedle), carolTok)
	if carolW.Code != http.StatusOK {
		t.Fatalf("carol own DM search status=%d want 200", carolW.Code)
	}
	var carolResp directMessageListResponse
	_ = json.Unmarshal(carolW.Body.Bytes(), &carolResp)
	if len(carolResp.Messages) != 0 {
		t.Fatalf("carol leaked alice-bob DM: %+v", carolResp.Messages)
	}
	if rw := doGETAuthReq(t, h, "/api/v1/direct-messages/bob/search?q=DM&before="+dm1.ID, carolTok); rw.Code != http.StatusBadRequest {
		t.Fatalf("cross-DM cursor probe status=%d want 400", rw.Code)
	}

	// 4. Validation errors (empty, whitespace, >100 runes, unsupported has, invalid limit).
	overlong := secretNeedle + strings.Repeat("x", 101)
	for _, path := range []string{
		"/api/v1/channels/" + general.ID + "/messages/search",
		"/api/v1/channels/" + general.ID + "/messages/search?q=",
		"/api/v1/channels/" + general.ID + "/messages/search?q=%20%20",
		"/api/v1/channels/" + general.ID + "/messages/search?q=" + url.QueryEscape(overlong),
		"/api/v1/channels/" + general.ID + "/messages/search?q=hello&has=video",
		"/api/v1/channels/" + general.ID + "/messages/search?q=hello&limit=101",
		"/api/v1/direct-messages/bob/search?q=" + url.QueryEscape(overlong),
	} {
		rw := doGETAuthReq(t, h, path, aliceTok)
		if rw.Code != http.StatusBadRequest {
			t.Fatalf("%s status=%d want 400 (%s)", path, rw.Code, rw.Body.String())
		}
		if strings.Contains(rw.Body.String(), secretNeedle) {
			t.Fatalf("400 response echoed secret search query: %s", rw.Body.String())
		}
	}
	// Exactly 100 Chinese characters -> 200.
	if rw := doGETAuthReq(t, h, "/api/v1/channels/"+general.ID+"/messages/search?q="+url.QueryEscape(strings.Repeat("中", 100)), aliceTok); rw.Code != http.StatusOK {
		t.Fatalf("100-rune Chinese query status=%d want 200 (%s)", rw.Code, rw.Body.String())
	}

	// 5. Rate limit triggers 429 without leaking q.
	saw429 := false
	for i := 0; i < 25; i++ {
		rw := doGETAuthReq(t, h, "/api/v1/channels/"+general.ID+"/messages/search?q="+url.QueryEscape(secretNeedle), aliceTok)
		if rw.Code == http.StatusTooManyRequests {
			saw429 = true
			break
		}
	}
	if !saw429 {
		t.Fatal("expected HTTP 429 rate_limited on repeated search requests")
	}

	// 6. Zero leakage assertions: secretNeedle MUST NOT appear in logs, events, audit, or metrics!
	if strings.Contains(logBuf.String(), secretNeedle) {
		t.Fatalf("HTTP logs leaked search query text: %s", logBuf.String())
	}
	for _, ev := range evLog.List("", 200) {
		raw, _ := json.Marshal(ev)
		if strings.Contains(string(raw), secretNeedle) {
			t.Fatalf("eventLog leaked search query text: %s", raw)
		}
	}
	if page, err := audStore.Query(context.Background(), audit.Query{Limit: 100}); err == nil {
		for _, entry := range page.Entries {
			raw, _ := json.Marshal(entry)
			if strings.Contains(string(raw), secretNeedle) {
				t.Fatalf("auditStore leaked search query text: %s", raw)
			}
		}
	}
	metricsText := string(metrics.Render())
	if strings.Contains(metricsText, secretNeedle) {
		t.Fatalf("Prometheus metrics leaked search query text: %s", metricsText)
	}
	if !strings.Contains(metricsText, `route="/api/v1/channels/{id}/messages/search"`) {
		t.Fatalf("expected channel search route template in metrics:\n%s", metricsText)
	}
	if !strings.Contains(metricsText, `route="/api/v1/direct-messages/{identity}/search"`) {
		t.Fatalf("expected DM search route template in metrics:\n%s", metricsText)
	}
}
