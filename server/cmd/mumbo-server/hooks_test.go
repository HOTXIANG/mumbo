package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"

	lkproto "github.com/livekit/protocol/livekit"

	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	"github.com/mumbo-org/mumbo/server/internal/api"
	"github.com/mumbo-org/mumbo/server/internal/audit"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/policy"
	"github.com/mumbo-org/mumbo/server/internal/presence"
)

type removeCall struct {
	roomName string
	identity string
}

type fakeRoomManager struct {
	mu          sync.Mutex
	removeErrs  map[string]error
	removeCalls []removeCall
	removeFn    func(ctx context.Context, roomName, identity string) error
}

func (f *fakeRoomManager) EnsureRoom(context.Context, string, int) error { return nil }
func (f *fakeRoomManager) DeleteRoom(context.Context, string) error      { return nil }
func (f *fakeRoomManager) ListRooms(context.Context) ([]livekit.RoomSnapshot, error) {
	return nil, nil
}
func (f *fakeRoomManager) ListParticipants(context.Context, string) ([]livekit.ParticipantSnapshot, error) {
	return nil, nil
}
func (f *fakeRoomManager) RemoveParticipant(ctx context.Context, roomName, identity string) error {
	f.mu.Lock()
	f.removeCalls = append(f.removeCalls, removeCall{roomName: roomName, identity: identity})
	err := f.removeErrs[roomName]
	fn := f.removeFn
	f.mu.Unlock()
	if fn != nil {
		return fn(ctx, roomName, identity)
	}
	return err
}
func (f *fakeRoomManager) MutePublishedTrack(context.Context, string, string, string, bool) error {
	return nil
}
func (f *fakeRoomManager) UpdateParticipant(context.Context, livekit.UpdateParticipantRequest) (*livekit.ParticipantSnapshot, error) {
	return nil, nil
}
func (f *fakeRoomManager) MoveParticipant(context.Context, string, string, string) error {
	return nil
}
func (f *fakeRoomManager) PerformRpc(context.Context, string, string, string, string, uint32) (string, error) {
	return "", nil
}
func (f *fakeRoomManager) UpdateRoomMetadata(context.Context, string, string) (*livekit.RoomSnapshot, error) {
	return nil, nil
}
func (f *fakeRoomManager) UpdateSubscriptions(context.Context, string, string, []string, bool) error {
	return nil
}
func (f *fakeRoomManager) SendData(context.Context, string, []byte, lkproto.DataPacket_Kind, string, []string) error {
	return nil
}

func (f *fakeRoomManager) calls() []removeCall {
	f.mu.Lock()
	defer f.mu.Unlock()
	out := make([]removeCall, len(f.removeCalls))
	copy(out, f.removeCalls)
	return out
}

func TestNewAuditHookPersistsAndRedactsWithoutMutatingMetadata(t *testing.T) {
	store := audit.NewMemoryStore()
	logger := slog.New(slog.NewTextHandler(io.Discard, nil))
	hook := newAuditHook(store, logger)

	callerMeta := map[string]any{
		"track_count": 2,
		"token":       "super-secret-jwt-value",
		"nested": map[string]any{
			"api_key": "do-not-leak",
			"note":    "Bearer my-secret-token",
		},
	}
	origSnapshot := events.CloneMap(callerMeta)

	hook(context.Background(), api.AuditEntry{
		Action:     "participant_kicked",
		Actor:      "mod-alice",
		ActorRole:  "moderator",
		TargetType: "participant",
		TargetID:   "bob",
		RoomName:   "room-general",
		Reason:     "spam",
		Metadata:   callerMeta,
	})

	if !reflect.DeepEqual(callerMeta, origSnapshot) {
		t.Fatalf("caller metadata was mutated: got %#v, want %#v", callerMeta, origSnapshot)
	}
	if _, exists := callerMeta["target_type"]; exists {
		t.Fatalf("target_type leaked into caller metadata: %#v", callerMeta)
	}
	if _, exists := callerMeta["room_name"]; exists {
		t.Fatalf("room_name leaked into caller metadata: %#v", callerMeta)
	}

	page, err := store.Query(context.Background(), audit.Query{Action: "participant_kicked"})
	if err != nil {
		t.Fatalf("query audit store: %v", err)
	}
	if len(page.Entries) != 1 {
		t.Fatalf("expected 1 audit entry, got %d", len(page.Entries))
	}

	got := page.Entries[0]
	if got.Actor != "mod-alice" || got.Role != "moderator" || got.Target != "bob" || got.Reason != "spam" || got.Outcome != "success" {
		t.Fatalf("unexpected audit entry fields: %+v", got)
	}
	if got.Metadata["target_type"] != "participant" {
		t.Fatalf("expected target_type=participant, got %#v", got.Metadata["target_type"])
	}
	if got.Metadata["room_name"] != "room-general" {
		t.Fatalf("expected room_name=room-general, got %#v", got.Metadata["room_name"])
	}
	if got.Metadata["token"] != events.RedactedValue {
		t.Fatalf("expected token to be redacted, got %#v", got.Metadata["token"])
	}
	nested, ok := got.Metadata["nested"].(map[string]any)
	if !ok {
		t.Fatalf("expected nested map, got %T", got.Metadata["nested"])
	}
	if nested["api_key"] != events.RedactedValue {
		t.Fatalf("expected nested api_key redacted, got %#v", nested["api_key"])
	}
	if nested["note"] != "Bearer "+events.RedactedValue {
		t.Fatalf("expected nested Bearer token redacted, got %#v", nested["note"])
	}
}

func TestNewPolicyAuditHookPersistsRedactedDetailsWithoutMutation(t *testing.T) {
	store := audit.NewMemoryStore()
	logger := slog.New(slog.NewTextHandler(io.Discard, nil))
	hook := newPolicyAuditHook(store, logger)

	ts := time.Date(2026, 12, 24, 15, 4, 5, 0, time.UTC)
	details := map[string]any{
		"ban_id":         "ban-123",
		"identity":       "mallory",
		"ip_cidr_masked": "203.0.113.0/24",
		"authorization":  "Bearer top-secret",
	}
	origDetails := events.CloneMap(details)

	hook(context.Background(), api.PolicyAuditEvent{
		Action:    "ban_created",
		Actor:     "admin-1",
		ActorRole: "admin",
		Target:    "ban-123",
		Details:   details,
		Timestamp: ts,
	})

	if !reflect.DeepEqual(details, origDetails) {
		t.Fatalf("caller details map was mutated: got %#v, want %#v", details, origDetails)
	}

	page, err := store.Query(context.Background(), audit.Query{Action: "ban_created"})
	if err != nil {
		t.Fatalf("query audit store: %v", err)
	}
	if len(page.Entries) != 1 {
		t.Fatalf("expected 1 audit entry, got %d", len(page.Entries))
	}

	got := page.Entries[0]
	if !got.Timestamp.Equal(ts) {
		t.Fatalf("expected timestamp %v, got %v", ts, got.Timestamp)
	}
	if got.Actor != "admin-1" || got.Role != "admin" || got.Target != "ban-123" || got.Outcome != "success" {
		t.Fatalf("unexpected policy audit entry: %+v", got)
	}
	if got.Metadata["ip_cidr_masked"] != "203.0.113.0/24" {
		t.Fatalf("expected masked CIDR preserved, got %#v", got.Metadata["ip_cidr_masked"])
	}
	if got.Metadata["authorization"] != events.RedactedValue {
		t.Fatalf("expected authorization redacted, got %#v", got.Metadata["authorization"])
	}
}

func TestHooksHandleNilAndCanceledInputsSafely(t *testing.T) {
	var logBuf bytes.Buffer
	logger := slog.New(slog.NewTextHandler(&logBuf, nil))

	// Nil store/rooms/tracker/logger must not panic.
	newAuditHook(nil, nil)(context.Background(), api.AuditEntry{Action: "participant_kicked"})
	newPolicyAuditHook(nil, nil)(context.Background(), api.PolicyAuditEvent{Action: "ban_created"})

	n, err := newBanDisconnectHook(nil, nil, nil)(context.Background(), policy.Ban{ID: "b1", Identity: "alice"})
	if n != 0 || err != nil {
		t.Fatalf("expected (0, nil) for nil rooms/tracker, got (%d, %v)", n, err)
	}

	store := audit.NewMemoryStore()
	canceledCtx, cancel := context.WithCancel(context.Background())
	cancel()

	newAuditHook(store, logger)(canceledCtx, api.AuditEntry{Action: "participant_muted"})
	newPolicyAuditHook(store, logger)(canceledCtx, api.PolicyAuditEvent{Action: "ban_deleted"})

	tracker := presence.NewTracker()
	tracker.HandleWebhookEvent(presence.WebhookEvent{
		Event:       "participant_joined",
		Room:        presence.WebhookRoom{Name: "room-a"},
		Participant: presence.WebhookParticipant{Identity: "alice", Name: "Alice"},
	}, nil)
	rooms := &fakeRoomManager{}

	n, err = newBanDisconnectHook(rooms, tracker, logger)(canceledCtx, policy.Ban{ID: "b2", Identity: "alice"})
	if n != 0 || !errors.Is(err, context.Canceled) {
		t.Fatalf("expected (0, context.Canceled), got (%d, %v)", n, err)
	}
	if got := rooms.calls(); len(got) != 0 {
		t.Fatalf("expected no RemoveParticipant calls on canceled context, got %+v", got)
	}
}

func TestNewBanDisconnectHookMatchesCaseInsensitivelyAndHandlesPartialFailures(t *testing.T) {
	tracker := presence.NewTracker()
	join := func(room, id string) {
		tracker.HandleWebhookEvent(presence.WebhookEvent{
			Event:       "participant_joined",
			Room:        presence.WebhookRoom{Name: room},
			Participant: presence.WebhookParticipant{Identity: id, Name: id},
		}, nil)
	}
	join("room-1", "Alice")
	join("room-2", "ALICE")
	join("room-3", "alice")
	join("room-1", "bob")

	errBoom := errors.New("livekit rpc timeout")
	rooms := &fakeRoomManager{
		removeErrs: map[string]error{"room-2": errBoom},
	}
	logger := slog.New(slog.NewTextHandler(io.Discard, nil))
	hook := newBanDisconnectHook(rooms, tracker, logger)

	count, err := hook(context.Background(), policy.Ban{
		ID:       "ban-alice",
		Identity: "alice",
	})
	if count != 2 {
		t.Fatalf("expected 2 disconnected sessions, got %d", count)
	}
	if !errors.Is(err, errBoom) {
		t.Fatalf("expected joined error wrapping %v, got %v", errBoom, err)
	}

	if got := rooms.calls(); len(got) != 3 {
		t.Fatalf("expected 3 RemoveParticipant attempts, got %+v", got)
	}
	if tracker.HasParticipant("room-1", "Alice") {
		t.Fatal("expected Alice removed from room-1")
	}
	if !tracker.HasParticipant("room-2", "ALICE") {
		t.Fatal("expected ALICE kept in room-2 after RemoveParticipant error")
	}
	if tracker.HasParticipant("room-3", "alice") {
		t.Fatal("expected alice removed from room-3")
	}
	if !tracker.HasParticipant("room-1", "bob") {
		t.Fatal("expected bob untouched in room-1")
	}
}

func TestNewBanDisconnectHookIPOnlyBanReturnsZeroWithoutError(t *testing.T) {
	var logBuf bytes.Buffer
	logger := slog.New(slog.NewTextHandler(&logBuf, nil))
	tracker := presence.NewTracker()
	tracker.HandleWebhookEvent(presence.WebhookEvent{
		Event:       "participant_joined",
		Room:        presence.WebhookRoom{Name: "room-1"},
		Participant: presence.WebhookParticipant{Identity: "alice", Name: "Alice"},
	}, nil)
	rooms := &fakeRoomManager{}

	hook := newBanDisconnectHook(rooms, tracker, logger)
	count, err := hook(context.Background(), policy.Ban{
		ID:     "ban-ip-1",
		IPCIDR: "203.0.113.0/24",
	})
	if count != 0 || err != nil {
		t.Fatalf("expected (0, nil) for IP-only ban, got (%d, %v)", count, err)
	}
	if got := rooms.calls(); len(got) != 0 {
		t.Fatalf("expected no RemoveParticipant calls for IP-only ban, got %+v", got)
	}
	if strings.Contains(logBuf.String(), "203.0.113.0/24") {
		t.Fatalf("expected raw IP/CIDR not to be logged, got %q", logBuf.String())
	}
}

func TestWiredHooksEndToEndAdminHTTP(t *testing.T) {
	now := time.Date(2026, 12, 24, 16, 0, 0, 0, time.UTC)
	sessions := adminauth.NewMemorySessionStoreWithClock(func() time.Time { return now })
	if err := sessions.Create(context.Background(), adminauth.Session{
		ID:         "sess-mod",
		Subject:    "mod-operator",
		Role:       adminauth.RoleModerator,
		CSRFToken:  "csrf-mod",
		AuthMethod: adminauth.AuthMethodSession,
		CreatedAt:  now,
		ExpiresAt:  now.Add(time.Hour),
	}); err != nil {
		t.Fatalf("create session: %v", err)
	}

	cfg := config.Config{
		ListenAddr:          ":0",
		LiveKitURL:          "ws://localhost:7880",
		LiveKitAPIKey:       "devkey",
		LiveKitAPISecret:    "secret",
		ServerName:          "Mumbo Hook Integration Test",
		ServerVersion:       "0.1.0",
		ProtocolVersion:     "1",
		TokenTTL:            time.Hour,
		ShutdownTimeout:     2 * time.Second,
		AdminEnabled:        true,
		AdminBootstrapToken: "bootstrap-integration-token",
	}

	logger := slog.New(slog.NewTextHandler(io.Discard, nil))
	store := channel.NewStore()
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("livekit.NewMinter: %v", err)
	}
	auditStore := audit.NewMemoryStore()
	policyStore := policy.NewMemoryStore()
	tracker := presence.NewTracker()
	eventLog := events.NewLog(events.DefaultLogCapacity)
	rooms := &fakeRoomManager{}

	tracker.HandleWebhookEvent(presence.WebhookEvent{
		Event:       "participant_joined",
		Room:        presence.WebhookRoom{Name: "lobby"},
		Participant: presence.WebhookParticipant{Identity: "Alice", Name: "Alice"},
	}, nil)
	tracker.HandleWebhookEvent(presence.WebhookEvent{
		Event:       "participant_joined",
		Room:        presence.WebhookRoom{Name: "voice-1"},
		Participant: presence.WebhookParticipant{Identity: "alice", Name: "Alice"},
	}, nil)
	tracker.HandleWebhookEvent(presence.WebhookEvent{
		Event:       "participant_joined",
		Room:        presence.WebhookRoom{Name: "lobby"},
		Participant: presence.WebhookParticipant{Identity: "charlie", Name: "Charlie"},
	}, nil)

	adminSvc, err := adminauth.NewService(adminauth.Options{
		BootstrapToken: cfg.AdminBootstrapToken,
		Store:          sessions,
		CookiePath:     adminauth.SharedCookiePath,
		Clock:          func() time.Time { return now },
	})
	if err != nil {
		t.Fatalf("adminauth.NewService: %v", err)
	}

	handler := api.NewHandlerWithOptions(
		cfg,
		store,
		minter,
		minter,
		logger,
		api.WithChannelStore(store),
		api.WithTokenMinter(minter),
		api.WithRoomManager(rooms),
		api.WithPresenceTracker(tracker),
		api.WithEventLog(eventLog),
		api.WithAuditStore(auditStore),
		api.WithPolicyStore(policyStore),
		api.WithAdminService(adminSvc),
		api.WithAuditHook(newAuditHook(auditStore, logger)),
		api.WithPolicyAuditHook(newPolicyAuditHook(auditStore, logger)),
		api.WithDisconnectHook(newBanDisconnectHook(rooms, tracker, logger)),
		api.WithSharedAdminRoutes(true),
	)

	doReq := func(method, path, body string) *httptest.ResponseRecorder {
		t.Helper()
		var reader io.Reader
		if body != "" {
			reader = strings.NewReader(body)
		}
		req := httptest.NewRequest(method, path, reader)
		req.AddCookie(&http.Cookie{Name: adminauth.SessionCookieName, Value: "sess-mod"})
		if method != http.MethodGet {
			req.Header.Set("Content-Type", "application/json")
			req.Header.Set("X-CSRF-Token", "csrf-mod")
		}
		rec := httptest.NewRecorder()
		handler.ServeHTTP(rec, req)
		return rec
	}

	// 1. POST /api/v1/admin/bans with disconnect_active=true.
	banRec := doReq(http.MethodPost, "/api/v1/admin/bans", `{"identity":"alice","reason":"abuse","disconnect_active":true}`)
	if banRec.Code != http.StatusCreated {
		t.Fatalf("create ban status=%d body=%s", banRec.Code, banRec.Body.String())
	}
	var banResp struct {
		ID                string `json:"id"`
		DisconnectedCount *int   `json:"disconnected_count"`
	}
	if err := json.Unmarshal(banRec.Body.Bytes(), &banResp); err != nil {
		t.Fatalf("decode ban response: %v", err)
	}
	if banResp.DisconnectedCount == nil || *banResp.DisconnectedCount != 2 {
		t.Fatalf("expected disconnected_count=2, got %v", banResp.DisconnectedCount)
	}
	if tracker.HasParticipant("lobby", "Alice") || tracker.HasParticipant("voice-1", "alice") {
		t.Fatal("expected both active alice sessions removed from tracker")
	}

	// 2. POST /api/v1/admin/rooms/{roomName}/participants/{identity}/kick.
	kickRec := doReq(http.MethodPost, "/api/v1/admin/rooms/lobby/participants/charlie/kick", `{"reason":"disruptive"}`)
	if kickRec.Code != http.StatusOK {
		t.Fatalf("kick status=%d body=%s", kickRec.Code, kickRec.Body.String())
	}

	// 3. GET /api/v1/admin/audit should contain both ban_created and participant_kicked.
	auditRec := doReq(http.MethodGet, "/api/v1/admin/audit", "")
	if auditRec.Code != http.StatusOK {
		t.Fatalf("audit status=%d body=%s", auditRec.Code, auditRec.Body.String())
	}
	var page audit.Page
	if err := json.Unmarshal(auditRec.Body.Bytes(), &page); err != nil {
		t.Fatalf("decode audit page: %v", err)
	}

	var sawBan, sawKick bool
	for _, e := range page.Entries {
		switch e.Action {
		case "ban_created":
			if e.Target == banResp.ID && e.Actor == "mod-operator" && e.Role == "moderator" {
				sawBan = true
			}
		case "participant_kicked":
			if e.Target == "charlie" && e.Actor == "mod-operator" && e.Role == "moderator" && e.Reason == "disruptive" &&
				e.Metadata["target_type"] == "participant" && e.Metadata["room_name"] == "lobby" {
				sawKick = true
			}
		}
	}
	if !sawBan {
		t.Fatalf("expected ban_created entry in audit page, got %+v", page.Entries)
	}
	if !sawKick {
		t.Fatalf("expected participant_kicked entry in audit page, got %+v", page.Entries)
	}
}
