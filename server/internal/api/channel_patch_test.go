package api

import (
	"bytes"
	"encoding/json"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/presence"
)

func newChannelPatchTestServer(t *testing.T) (http.Handler, *channel.Store, *presence.Tracker, *events.Log, *PublicEventHub, *bytes.Buffer) {
	t.Helper()
	var logBuf bytes.Buffer
	logger := slog.New(slog.NewJSONHandler(&logBuf, nil))
	cfg := config.Config{
		ListenAddr:       ":0",
		LiveKitURL:       "ws://localhost:7880",
		LiveKitAPIKey:    testAPIKey,
		LiveKitAPISecret: testAPISecret,
		ServerName:       "Mumbo Test",
		ServerVersion:    "0.1.0-test",
		ProtocolVersion:  "1",
		TokenTTL:         10 * time.Minute,
	}
	store := channel.NewStore()
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	pt := presence.NewTracker()
	evLog := events.NewLog(64)
	pubHub := NewPublicEventHub(64)
	ownerOpts, ownerAuth := newChannelOwnerOptions(t)
	h := withChannelOwner(NewHandlerWithOptions(
		cfg,
		store,
		minter,
		minter,
		logger,
		append(ownerOpts,
			WithPresenceTracker(pt),
			WithEventLog(evLog),
			WithPublicEventHub(pubHub),
		)...,
	), ownerAuth)
	return h, store, pt, evLog, pubHub, &logBuf
}

func doJSONRequest(t *testing.T, h http.Handler, method, path string, body any) *httptest.ResponseRecorder {
	t.Helper()
	var buf bytes.Buffer
	if body != nil {
		if err := json.NewEncoder(&buf).Encode(body); err != nil {
			t.Fatalf("encode request body: %v", err)
		}
	}
	req := httptest.NewRequest(method, path, &buf)
	req.Header.Set("Content-Type", "application/json")
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	return rec
}

func assertNoSecretLeak(t *testing.T, label, payload string, secrets ...string) {
	t.Helper()
	if strings.Contains(payload, `"password"`) || strings.Contains(payload, `"password_hash"`) {
		t.Fatalf("%s leaked password field key: %s", label, payload)
	}
	for _, s := range secrets {
		if s != "" && strings.Contains(payload, s) {
			t.Fatalf("%s leaked secret %q: %s", label, s, payload)
		}
	}
}

func TestChannelPatchAndPasswordEnforcement(t *testing.T) {
	h, _, pt, evLog, pubHub, logBuf := newChannelPatchTestServer(t)

	_, _, sub := pubHub.subscribeWithReplay(0, 32, []string{PublicEventChannelCreated, PublicEventChannelUpdated})
	defer sub.close()

	const (
		initialSecret = "s3cr3t-init-pw-9876"
		rotatedSecret = "r0t4t3d-pw-5432"
	)

	// 1. Atomic POST /api/v1/channels with password and temporary flag.
	rec := doJSONRequest(t, h, http.MethodPost, "/api/v1/channels", map[string]any{
		"parent_id":   "root",
		"name":        "Vault",
		"description": "Protected room",
		"position":    2,
		"max_users":   2,
		"temporary":   true,
		"password":    initialSecret,
	})
	if rec.Code != http.StatusCreated {
		t.Fatalf("POST channel: want 201, got %d (%s)", rec.Code, rec.Body.String())
	}
	assertNoSecretLeak(t, "POST /api/v1/channels", rec.Body.String(), initialSecret)

	var created channel.Channel
	if err := json.Unmarshal(rec.Body.Bytes(), &created); err != nil {
		t.Fatalf("decode created channel: %v", err)
	}
	if !created.HasPassword || !created.Temporary {
		t.Fatalf("expected has_password=true and temporary=true, got %+v", created)
	}

	// GET /api/v1/channels exposes has_password without leaking password or hash.
	listRec := doJSONRequest(t, h, http.MethodGet, "/api/v1/channels", nil)
	if listRec.Code != http.StatusOK {
		t.Fatalf("GET channels: want 200, got %d", listRec.Code)
	}
	assertNoSecretLeak(t, "GET /api/v1/channels", listRec.Body.String(), initialSecret)

	// 2. Token gate: missing -> 403 channel_password_required; wrong -> 403 invalid_channel_password; valid -> 200.
	tokMissing := doJSONRequest(t, h, http.MethodPost, "/api/v1/channels/"+created.ID+"/token", map[string]any{
		"identity": "alice",
	})
	if tokMissing.Code != http.StatusForbidden {
		t.Fatalf("missing password token: want 403, got %d (%s)", tokMissing.Code, tokMissing.Body.String())
	}
	var errEnv errorEnvelope
	if err := json.Unmarshal(tokMissing.Body.Bytes(), &errEnv); err != nil || errEnv.Error.Code != "channel_password_required" {
		t.Fatalf("expected channel_password_required, got %s", tokMissing.Body.String())
	}

	tokWrong := doJSONRequest(t, h, http.MethodPost, "/api/v1/channels/"+created.ID+"/token", map[string]any{
		"identity": "alice",
		"password": "wrong-password",
	})
	if tokWrong.Code != http.StatusForbidden {
		t.Fatalf("wrong password token: want 403, got %d (%s)", tokWrong.Code, tokWrong.Body.String())
	}
	errEnv = errorEnvelope{}
	if err := json.Unmarshal(tokWrong.Body.Bytes(), &errEnv); err != nil || errEnv.Error.Code != "invalid_channel_password" {
		t.Fatalf("expected invalid_channel_password, got %s", tokWrong.Body.String())
	}

	tokOK := doJSONRequest(t, h, http.MethodPost, "/api/v1/channels/"+created.ID+"/token", map[string]any{
		"identity": "alice",
		"password": initialSecret,
	})
	if tokOK.Code != http.StatusOK {
		t.Fatalf("valid password token: want 200, got %d (%s)", tokOK.Code, tokOK.Body.String())
	}
	assertNoSecretLeak(t, "POST /token", tokOK.Body.String(), initialSecret)

	// 3. PATCH without password keeps existing password; shrink max_users below online users is allowed.
	pt.HandleWebhookEvent(presence.WebhookEvent{
		Event: "participant_joined",
		Room:  presence.WebhookRoom{Name: created.RoomName()},
		Participant: presence.WebhookParticipant{
			Identity: "alice",
			Name:     "Alice",
		},
	}, func(string) string { return created.ID })
	pt.HandleWebhookEvent(presence.WebhookEvent{
		Event: "participant_joined",
		Room:  presence.WebhookRoom{Name: created.RoomName()},
		Participant: presence.WebhookParticipant{
			Identity: "bob",
			Name:     "Bob",
		},
	}, func(string) string { return created.ID })

	patchKeep := doJSONRequest(t, h, http.MethodPatch, "/api/v1/channels/"+created.ID, map[string]any{
		"description": "Updated vault",
		"max_users":   1,
	})
	if patchKeep.Code != http.StatusOK {
		t.Fatalf("PATCH keep password: want 200, got %d (%s)", patchKeep.Code, patchKeep.Body.String())
	}
	assertNoSecretLeak(t, "PATCH keep", patchKeep.Body.String(), initialSecret)
	var afterKeep channel.Channel
	if err := json.Unmarshal(patchKeep.Body.Bytes(), &afterKeep); err != nil {
		t.Fatalf("decode afterKeep: %v", err)
	}
	if !afterKeep.HasPassword || afterKeep.Description != "Updated vault" || afterKeep.MaxUsers != 1 {
		t.Fatalf("unexpected afterKeep: %+v", afterKeep)
	}

	// Existing password still works; new user blocked by shrunk max_users (409 channel_full).
	tokFull := doJSONRequest(t, h, http.MethodPost, "/api/v1/channels/"+created.ID+"/token", map[string]any{
		"identity": "charlie",
		"password": initialSecret,
	})
	if tokFull.Code != http.StatusConflict {
		t.Fatalf("shrunk channel new join: want 409, got %d (%s)", tokFull.Code, tokFull.Body.String())
	}
	// Existing online participants are not kicked.
	if pt.RoomParticipantCount(created.RoomName()) != 2 {
		t.Fatalf("expected 2 existing participants to remain after shrink, got %d", pt.RoomParticipantCount(created.RoomName()))
	}

	// 4. PATCH rotating password replaces hash atomically.
	patchRotate := doJSONRequest(t, h, http.MethodPatch, "/api/v1/channels/"+created.ID, map[string]any{
		"password": rotatedSecret,
	})
	if patchRotate.Code != http.StatusOK {
		t.Fatalf("PATCH rotate: want 200, got %d (%s)", patchRotate.Code, patchRotate.Body.String())
	}
	assertNoSecretLeak(t, "PATCH rotate", patchRotate.Body.String(), initialSecret, rotatedSecret)

	// Old password now fails with 403 invalid_channel_password.
	if rec := doJSONRequest(t, h, http.MethodPost, "/api/v1/channels/"+created.ID+"/token", map[string]any{
		"identity": "alice",
		"password": initialSecret,
	}); rec.Code != http.StatusForbidden {
		t.Fatalf("old password after rotate: want 403, got %d", rec.Code)
	}
	// New password succeeds for existing participant (rejoin bypasses full check).
	if rec := doJSONRequest(t, h, http.MethodPost, "/api/v1/channels/"+created.ID+"/token", map[string]any{
		"identity": "alice",
		"password": rotatedSecret,
	}); rec.Code != http.StatusOK {
		t.Fatalf("new password after rotate: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}

	// 5. Conflicting password + clear_password rejected with 400.
	if rec := doJSONRequest(t, h, http.MethodPatch, "/api/v1/channels/"+created.ID, map[string]any{
		"password":       "conflict-secret",
		"clear_password": true,
	}); rec.Code != http.StatusBadRequest {
		t.Fatalf("conflict password+clear: want 400, got %d", rec.Code)
	}

	// 6. Clear password via clear_password: true.
	patchClear := doJSONRequest(t, h, http.MethodPatch, "/api/v1/channels/"+created.ID, map[string]any{
		"clear_password": true,
		"max_users":      0,
	})
	if patchClear.Code != http.StatusOK {
		t.Fatalf("PATCH clear_password: want 200, got %d (%s)", patchClear.Code, patchClear.Body.String())
	}
	var afterClear channel.Channel
	if err := json.Unmarshal(patchClear.Body.Bytes(), &afterClear); err != nil {
		t.Fatalf("decode afterClear: %v", err)
	}
	if afterClear.HasPassword {
		t.Fatalf("expected has_password=false after clear_password, got %+v", afterClear)
	}
	if rec := doJSONRequest(t, h, http.MethodPost, "/api/v1/channels/"+created.ID+"/token", map[string]any{
		"identity": "charlie",
	}); rec.Code != http.StatusOK {
		t.Fatalf("token after clear_password: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}

	// 7. Re-set then clear via empty string "".
	if rec := doJSONRequest(t, h, http.MethodPatch, "/api/v1/channels/"+created.ID, map[string]any{
		"password": rotatedSecret,
	}); rec.Code != http.StatusOK {
		t.Fatalf("PATCH re-set password: want 200, got %d", rec.Code)
	}
	if rec := doJSONRequest(t, h, http.MethodPatch, "/api/v1/channels/"+created.ID, map[string]any{
		"password": "",
	}); rec.Code != http.StatusOK {
		t.Fatalf("PATCH clear via empty string: want 200, got %d", rec.Code)
	}
	if rec := doJSONRequest(t, h, http.MethodPost, "/api/v1/channels/"+created.ID+"/token", map[string]any{
		"identity": "dave",
	}); rec.Code != http.StatusOK {
		t.Fatalf("token after empty string clear: want 200, got %d", rec.Code)
	}

	// 8. Root protection, cycle detection (409), duplicate sibling (409), and 404.
	if rec := doJSONRequest(t, h, http.MethodPatch, "/api/v1/channels/root", map[string]any{
		"name": "NotRoot",
	}); rec.Code != http.StatusBadRequest {
		t.Fatalf("root rename: want 400, got %d (%s)", rec.Code, rec.Body.String())
	}
	if rec := doJSONRequest(t, h, http.MethodPatch, "/api/v1/channels/root", map[string]any{
		"parent_id": created.ID,
	}); rec.Code != http.StatusBadRequest {
		t.Fatalf("root reparent: want 400, got %d (%s)", rec.Code, rec.Body.String())
	}
	if rec := doJSONRequest(t, h, http.MethodPatch, "/api/v1/channels/root", map[string]any{
		"description": "Root updated",
		"password":    rotatedSecret,
	}); rec.Code != http.StatusOK {
		t.Fatalf("root description+password: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}
	if rec := doJSONRequest(t, h, http.MethodPatch, "/api/v1/channels/root", map[string]any{
		"clear_password": true,
	}); rec.Code != http.StatusOK {
		t.Fatalf("root clear password: want 200, got %d", rec.Code)
	}

	// Create child -> grandchild to test descendant cycle detection -> 409 channel_cycle.
	childRec := doJSONRequest(t, h, http.MethodPost, "/api/v1/channels", map[string]any{
		"parent_id": created.ID,
		"name":      "Child",
	})
	var child channel.Channel
	if err := json.Unmarshal(childRec.Body.Bytes(), &child); err != nil {
		t.Fatalf("decode child: %v", err)
	}
	sibRec := doJSONRequest(t, h, http.MethodPost, "/api/v1/channels", map[string]any{
		"parent_id": "root",
		"name":      "Sibling",
	})
	var sib channel.Channel
	if err := json.Unmarshal(sibRec.Body.Bytes(), &sib); err != nil {
		t.Fatalf("decode sibling: %v", err)
	}

	for _, parentID := range []string{created.ID, child.ID} {
		cycRec := doJSONRequest(t, h, http.MethodPatch, "/api/v1/channels/"+created.ID, map[string]any{
			"parent_id": parentID,
		})
		if cycRec.Code != http.StatusConflict {
			t.Fatalf("cycle PATCH parent=%s: want 409, got %d (%s)", parentID, cycRec.Code, cycRec.Body.String())
		}
		errEnv = errorEnvelope{}
		if err := json.Unmarshal(cycRec.Body.Bytes(), &errEnv); err != nil || errEnv.Error.Code != "channel_cycle" {
			t.Fatalf("expected channel_cycle, got %s", cycRec.Body.String())
		}
	}

	if rec := doJSONRequest(t, h, http.MethodPatch, "/api/v1/channels/"+sib.ID, map[string]any{
		"name": "vault",
	}); rec.Code != http.StatusConflict {
		t.Fatalf("duplicate sibling name: want 409, got %d", rec.Code)
	}
	if rec := doJSONRequest(t, h, http.MethodPatch, "/api/v1/channels/missing", map[string]any{
		"name": "Nope",
	}); rec.Code != http.StatusNotFound {
		t.Fatalf("missing channel: want 404, got %d", rec.Code)
	}
	if rec := doJSONRequest(t, h, http.MethodPatch, "/api/v1/channels/"+sib.ID, map[string]any{
		"parent_id": "missing-parent",
	}); rec.Code != http.StatusNotFound {
		t.Fatalf("missing parent: want 404, got %d", rec.Code)
	}

	// 9. Verify zero secret leakage across SSE frames, event ring buffer, and logs.
	seenUpdated := false
	for {
		select {
		case ev := <-sub.events:
			raw, err := json.Marshal(ev)
			if err != nil {
				t.Fatalf("marshal SSE event: %v", err)
			}
			assertNoSecretLeak(t, "SSE "+ev.Type, string(raw), initialSecret, rotatedSecret, "conflict-secret")
			if ev.Type == PublicEventChannelUpdated && ev.ChannelID == created.ID {
				seenUpdated = true
			}
		default:
			goto doneSSE
		}
	}
doneSSE:
	if !seenUpdated {
		t.Fatal("expected at least one channel_updated SSE event for updated channel")
	}

	evRaw, err := json.Marshal(evLog.List("", 100))
	if err != nil {
		t.Fatalf("marshal event log: %v", err)
	}
	assertNoSecretLeak(t, "event log", string(evRaw), initialSecret, rotatedSecret, "conflict-secret")
	assertNoSecretLeak(t, "slog output", logBuf.String(), initialSecret, rotatedSecret, "conflict-secret")
}
