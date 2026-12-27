package api

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/livekit/protocol/auth"
	lkproto "github.com/livekit/protocol/livekit"
	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/presence"
)

type mockModerationRoomManager struct {
	mu            sync.Mutex
	rooms         []livekit.RoomSnapshot
	participants  map[string][]livekit.ParticipantSnapshot
	listRoomsErr  error
	listPartErr   error
	removeErr     error
	muteErr       error
	updateErr     error
	moveErr       error
	rpcErr        error
	rpcResp       string
	updateMetaErr error
	updateSubsErr error

	removedCalls []string
	muteCalls    []struct {
		room, identity, trackSID string
		muted                    bool
	}
	updateCalls []livekit.UpdateParticipantRequest
	moveCalls   []struct {
		from, identity, to string
	}
	rpcCalls []struct {
		room, identity, method, payload string
		timeoutMs                       uint32
	}
	updateMetaCalls []struct {
		room, metadata string
	}
	updateSubsCalls []struct {
		room, identity string
		trackSIDs      []string
		subscribe      bool
	}
}

func (m *mockModerationRoomManager) EnsureRoom(_ context.Context, _ string, _ int) error { return nil }
func (m *mockModerationRoomManager) DeleteRoom(_ context.Context, _ string) error        { return nil }

func (m *mockModerationRoomManager) ListRooms(_ context.Context) ([]livekit.RoomSnapshot, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.listRoomsErr != nil {
		return nil, m.listRoomsErr
	}
	return append([]livekit.RoomSnapshot(nil), m.rooms...), nil
}

func (m *mockModerationRoomManager) ListParticipants(_ context.Context, roomName string) ([]livekit.ParticipantSnapshot, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.listPartErr != nil {
		return nil, m.listPartErr
	}
	return append([]livekit.ParticipantSnapshot(nil), m.participants[roomName]...), nil
}

func (m *mockModerationRoomManager) RemoveParticipant(_ context.Context, roomName, identity string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.removedCalls = append(m.removedCalls, roomName+"/"+identity)
	return m.removeErr
}

func (m *mockModerationRoomManager) MutePublishedTrack(_ context.Context, roomName, identity, trackSID string, muted bool) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.muteCalls = append(m.muteCalls, struct {
		room, identity, trackSID string
		muted                    bool
	}{roomName, identity, trackSID, muted})
	if m.muteErr != nil {
		return m.muteErr
	}
	for i := range m.participants[roomName] {
		if m.participants[roomName][i].Identity == identity {
			m.participants[roomName][i].IsMuted = muted
			for j := range m.participants[roomName][i].AudioTracks {
				if m.participants[roomName][i].AudioTracks[j].SID == trackSID {
					m.participants[roomName][i].AudioTracks[j].Muted = muted
				}
			}
		}
	}
	return nil
}

func (m *mockModerationRoomManager) UpdateParticipant(_ context.Context, req livekit.UpdateParticipantRequest) (*livekit.ParticipantSnapshot, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.updateCalls = append(m.updateCalls, req)
	if m.updateErr != nil {
		return nil, m.updateErr
	}
	for i := range m.participants[req.RoomName] {
		p := &m.participants[req.RoomName][i]
		if p.Identity == req.Identity {
			if req.Permission != nil {
				if req.Permission.CanSubscribe != nil {
					p.CanSubscribe = *req.Permission.CanSubscribe
				}
				if req.Permission.CanPublish != nil {
					p.CanPublish = *req.Permission.CanPublish
				}
			}
			cp := *p
			return &cp, nil
		}
	}
	return nil, livekit.ErrParticipantNotFound
}

func (m *mockModerationRoomManager) MoveParticipant(_ context.Context, roomName, identity, destinationRoom string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.moveCalls = append(m.moveCalls, struct {
		from, identity, to string
	}{roomName, identity, destinationRoom})
	return m.moveErr
}

func (m *mockModerationRoomManager) PerformRpc(_ context.Context, roomName, destinationIdentity, method, payload string, responseTimeoutMs uint32) (string, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.rpcCalls = append(m.rpcCalls, struct {
		room, identity, method, payload string
		timeoutMs                       uint32
	}{roomName, destinationIdentity, method, payload, responseTimeoutMs})
	if m.rpcErr != nil {
		return "", m.rpcErr
	}
	return m.rpcResp, nil
}

func (m *mockModerationRoomManager) UpdateRoomMetadata(_ context.Context, roomName, metadata string) (*livekit.RoomSnapshot, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.updateMetaCalls = append(m.updateMetaCalls, struct {
		room, metadata string
	}{roomName, metadata})
	if m.updateMetaErr != nil {
		return nil, m.updateMetaErr
	}
	for i := range m.rooms {
		if m.rooms[i].Name == roomName {
			m.rooms[i].Metadata = metadata
			cp := m.rooms[i]
			return &cp, nil
		}
	}
	return &livekit.RoomSnapshot{Name: roomName, Metadata: metadata}, nil
}

func (m *mockModerationRoomManager) UpdateSubscriptions(_ context.Context, roomName, identity string, trackSIDs []string, subscribe bool) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.updateSubsCalls = append(m.updateSubsCalls, struct {
		room, identity string
		trackSIDs      []string
		subscribe      bool
	}{roomName, identity, append([]string(nil), trackSIDs...), subscribe})
	return m.updateSubsErr
}

func (m *mockModerationRoomManager) SendData(_ context.Context, _ string, _ []byte, _ lkproto.DataPacket_Kind, _ string, _ []string) error {
	return nil
}

type roleSessionStore struct {
	mu       sync.Mutex
	sessions map[string]adminauth.Session
}

func (s *roleSessionStore) Create(_ context.Context, sess adminauth.Session) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.sessions[sess.ID] = sess
	return nil
}

func (s *roleSessionStore) Get(_ context.Context, id string) (adminauth.Session, bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	sess, ok := s.sessions[id]
	return sess, ok, nil
}

func (s *roleSessionStore) Delete(_ context.Context, id string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	delete(s.sessions, id)
	return nil
}

func doAdminRequest(t *testing.T, h http.Handler, method, path, cookieVal, csrfToken string, body any) *httptest.ResponseRecorder {
	t.Helper()
	var buf *bytes.Reader
	if body != nil {
		raw, err := json.Marshal(body)
		if err != nil {
			t.Fatalf("marshal body: %v", err)
		}
		buf = bytes.NewReader(raw)
	} else {
		buf = bytes.NewReader(nil)
	}
	req := httptest.NewRequest(method, path, buf)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if cookieVal != "" {
		req.AddCookie(&http.Cookie{Name: adminauth.SessionCookieName, Value: cookieVal})
	}
	if csrfToken != "" {
		req.Header.Set(adminauth.CSRFHeaderName, csrfToken)
	}
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	return rec
}

func TestAdminRoomsModerationAndChannelPatch(t *testing.T) {
	dataPath := filepath.Join(t.TempDir(), "channels.json")
	persist, err := channel.NewJSONFilePersistence(dataPath)
	if err != nil {
		t.Fatalf("NewJSONFilePersistence: %v", err)
	}
	store, err := channel.NewPersistentStore(persist)
	if err != nil {
		t.Fatalf("NewPersistentStore: %v", err)
	}
	teamCh, err := store.Create(channel.CreateRequest{ParentID: channel.RootChannelID, Name: "Team", MaxUsers: 1})
	if err != nil {
		t.Fatalf("create team channel: %v", err)
	}

	cfg := config.Config{
		ListenAddr:          ":0",
		LiveKitURL:          "ws://localhost:7880",
		LiveKitAPIKey:       testAPIKey,
		LiveKitAPISecret:    testAPISecret,
		ServerName:          "Mumbo Test",
		ServerVersion:       "0.1.0",
		ProtocolVersion:     "1",
		TokenTTL:            time.Hour,
		AdminEnabled:        true,
		AdminBootstrapToken: "test-bootstrap-token-41",
	}
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}

	sessStore := &roleSessionStore{sessions: map[string]adminauth.Session{
		"viewer-sess": {
			ID:         "viewer-sess",
			Subject:    "viewer-op",
			Role:       adminauth.RoleViewer,
			CSRFToken:  "viewer-csrf",
			AuthMethod: adminauth.AuthMethodSession,
			ExpiresAt:  time.Now().Add(time.Hour),
		},
		"mod-sess": {
			ID:         "mod-sess",
			Subject:    "mod-op",
			Role:       adminauth.RoleModerator,
			CSRFToken:  "mod-csrf",
			AuthMethod: adminauth.AuthMethodSession,
			ExpiresAt:  time.Now().Add(time.Hour),
		},
	}}
	adminSvc, err := adminauth.NewService(adminauth.Options{
		BootstrapToken: cfg.AdminBootstrapToken,
		Store:          sessStore,
		CookiePath:     adminauth.SharedCookiePath,
	})
	if err != nil {
		t.Fatalf("NewService: %v", err)
	}

	tracker := presence.NewTracker()
	mcpPresence := events.NewPresenceStoreWithBackend(tracker)
	mockRooms := &mockModerationRoomManager{
		rooms: []livekit.RoomSnapshot{
			{Name: "mumbo-root", NumParticipants: 1, MaxParticipants: 0},
			{Name: teamCh.RoomName(), NumParticipants: 1, MaxParticipants: 1},
		},
		participants: map[string][]livekit.ParticipantSnapshot{
			"mumbo-root": {
				{
					Identity:     "alice",
					Name:         "Alice",
					RoomName:     "mumbo-root",
					IsMuted:      false,
					CanSubscribe: true,
					CanPublish:   true,
					AudioTracks:  []livekit.TrackSnapshot{{SID: "TR_A1", Type: "audio", Muted: false}},
					JoinedAt:     time.Date(2026, 12, 24, 12, 0, 0, 0, time.UTC),
				},
			},
			teamCh.RoomName(): {
				{
					Identity:     "bob",
					Name:         "Bob",
					RoomName:     teamCh.RoomName(),
					IsMuted:      true,
					CanSubscribe: true,
					CanPublish:   true,
					AudioTracks:  []livekit.TrackSnapshot{{SID: "TR_B1", Type: "audio", Muted: true}},
					JoinedAt:     time.Date(2026, 12, 24, 12, 1, 0, 0, time.UTC),
				},
			},
		},
	}

	// Populate presence via webhook (single source of truth for tracker & mcpPresence).
	tracker.HandleWebhookEvent(presence.WebhookEvent{
		Event:       "participant_joined",
		Room:        presence.WebhookRoom{Name: "mumbo-root"},
		Participant: presence.WebhookParticipant{Identity: "alice", Name: "Alice"},
	}, func(rn string) string {
		if ch, ok := store.GetByRoomName(rn); ok {
			return ch.ID
		}
		return ""
	})
	tracker.HandleWebhookEvent(presence.WebhookEvent{
		Event:       "participant_joined",
		Room:        presence.WebhookRoom{Name: teamCh.RoomName()},
		Participant: presence.WebhookParticipant{Identity: "bob", Name: "Bob"},
	}, func(rn string) string {
		if ch, ok := store.GetByRoomName(rn); ok {
			return ch.ID
		}
		return ""
	})
	if mcpPresence.ActiveRoomCount() != 2 {
		t.Fatalf("expected bridged mcpPresence ActiveRoomCount=2, got %d", mcpPresence.ActiveRoomCount())
	}

	var auditMu sync.Mutex
	var auditEvents []AuditEntry
	h := NewHandlerWithOptions(
		cfg, store, minter, minter, nil,
		WithAdminService(adminSvc),
		WithRoomManager(mockRooms),
		WithPresenceTracker(tracker),
		WithPresenceStore(mcpPresence),
		WithAuditHook(func(_ context.Context, e AuditEntry) {
			auditMu.Lock()
			auditEvents = append(auditEvents, e)
			auditMu.Unlock()
		}),
	)

	// Unauthenticated request rejected.
	if rec := doAdminRequest(t, h, http.MethodGet, "/api/v1/admin/rooms", "", "", nil); rec.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 unauthenticated, got %d", rec.Code)
	}

	// Viewer can read rooms and participants without secrets.
	rec := doAdminRequest(t, h, http.MethodGet, "/api/v1/admin/rooms", "viewer-sess", "", nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("viewer GET rooms: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}
	if strings.Contains(rec.Body.String(), testAPISecret) || strings.Contains(rec.Body.String(), "test-bootstrap-token-41") {
		t.Fatal("admin rooms response leaked secret material")
	}
	var roomsResp adminRoomsResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &roomsResp); err != nil {
		t.Fatalf("decode roomsResp: %v", err)
	}
	if roomsResp.Source != events.PresenceSourceLiveKitPoll || roomsResp.Stale || roomsResp.ActiveCount != 2 || roomsResp.TotalUsers != 2 {
		t.Fatalf("unexpected roomsResp: %+v", roomsResp)
	}

	rec = doAdminRequest(t, h, http.MethodGet, "/api/v1/admin/rooms/mumbo-root/participants", "viewer-sess", "", nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("viewer GET participants: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}
	var partResp adminRoomParticipantsResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &partResp); err != nil {
		t.Fatalf("decode partResp: %v", err)
	}
	if len(partResp.Participants) != 1 || partResp.Participants[0].Identity != "alice" || partResp.Source != events.PresenceSourceLiveKitPoll || partResp.Stale {
		t.Fatalf("unexpected partResp: %+v", partResp)
	}

	// SFU poll error falls back to cached presence with stale=true and warning.
	mockRooms.listPartErr = errors.New("sfu unreachable")
	rec = doAdminRequest(t, h, http.MethodGet, "/api/v1/admin/rooms/mumbo-root/participants", "viewer-sess", "", nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("fallback GET participants: want 200, got %d", rec.Code)
	}
	var partFallback adminRoomParticipantsResponse
	_ = json.Unmarshal(rec.Body.Bytes(), &partFallback)
	if !partFallback.Stale || partFallback.Warning == "" || len(partFallback.Participants) != 1 {
		t.Fatalf("expected stale participant fallback, got %+v", partFallback)
	}
	mockRooms.listPartErr = nil

	mockRooms.listRoomsErr = errors.New("sfu unreachable")
	rec = doAdminRequest(t, h, http.MethodGet, "/api/v1/admin/rooms", "viewer-sess", "", nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("fallback GET rooms: want 200, got %d", rec.Code)
	}
	var fallbackResp adminRoomsResponse
	_ = json.Unmarshal(rec.Body.Bytes(), &fallbackResp)
	if !fallbackResp.Stale || fallbackResp.Warning == "" || fallbackResp.ActiveCount != 2 {
		t.Fatalf("expected stale fallback with cached rooms, got %+v", fallbackResp)
	}
	mockRooms.listRoomsErr = nil

	// Viewer denied on moderation and PATCH channel (403).
	if rec := doAdminRequest(t, h, http.MethodPost, "/api/v1/admin/rooms/mumbo-root/participants/alice/kick", "viewer-sess", "viewer-csrf", map[string]any{"reason": "nope"}); rec.Code != http.StatusForbidden {
		t.Fatalf("viewer kick: want 403, got %d", rec.Code)
	}
	if rec := doAdminRequest(t, h, http.MethodPatch, "/api/v1/admin/channels/"+teamCh.ID, "viewer-sess", "viewer-csrf", map[string]any{"description": "denied"}); rec.Code != http.StatusForbidden {
		t.Fatalf("viewer PATCH channel: want 403, got %d", rec.Code)
	}

	// Deafen / undeafen state transition invariant on unmuted Alice.
	rec = doAdminRequest(t, h, http.MethodPost, "/api/v1/admin/rooms/mumbo-root/participants/alice/deafen", "mod-sess", "mod-csrf", map[string]any{"deafened": true, "reason": "cooldown"})
	if rec.Code != http.StatusOK {
		t.Fatalf("deafen alice: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}
	var modResp adminModerationResponse
	_ = json.Unmarshal(rec.Body.Bytes(), &modResp)
	if modResp.Muted == nil || !*modResp.Muted || modResp.Deafened == nil || !*modResp.Deafened || modResp.WasMutedBeforeDeafen == nil || *modResp.WasMutedBeforeDeafen {
		t.Fatalf("unexpected deafen response: %+v", modResp)
	}
	if last := mockRooms.updateCalls[len(mockRooms.updateCalls)-1]; last.Permission == nil || last.Permission.CanSubscribe == nil || *last.Permission.CanSubscribe || last.Permission.CanPublish == nil || *last.Permission.CanPublish {
		t.Fatalf("expected deafen to set CanSubscribe=false and CanPublish=false, got %+v", last.Permission)
	}
	// Public presence exposes server_muted and server_deafened synchronously.
	presRec := doAdminRequest(t, h, http.MethodGet, "/api/v1/presence", "", "", nil)
	if presRec.Code != http.StatusOK {
		t.Fatalf("GET presence: want 200, got %d", presRec.Code)
	}
	var presResp presenceResponse
	_ = json.Unmarshal(presRec.Body.Bytes(), &presResp)
	foundAlice := false
	for _, p := range presResp.Participants {
		if p.Identity == "alice" {
			foundAlice = true
			if !p.IsMuted || !p.ServerMuted || !p.ServerDeafened {
				t.Fatalf("expected alice server_muted=true, server_deafened=true in /api/v1/presence, got %+v", p)
			}
		}
	}
	if !foundAlice {
		t.Fatalf("alice missing from /api/v1/presence: %+v", presResp.Participants)
	}

	// Reconnecting deafened user requesting /token receives JWT with canPublish=false and canSubscribe=false.
	tracker.HandleWebhookEvent(presence.WebhookEvent{
		Event:       "participant_left",
		Room:        presence.WebhookRoom{Name: "mumbo-root"},
		Participant: presence.WebhookParticipant{Identity: "alice"},
	}, func(rn string) string {
		if ch, ok := store.GetByRoomName(rn); ok {
			return ch.ID
		}
		return ""
	})
	tokRec := doAdminRequest(t, h, http.MethodPost, "/api/v1/channels/root/token", "", "", map[string]any{"identity": "alice", "display_name": "Alice"})
	if tokRec.Code != http.StatusOK {
		t.Fatalf("POST token for deafened alice: want 200, got %d (%s)", tokRec.Code, tokRec.Body.String())
	}
	var tokResp joinTokenResponse
	_ = json.Unmarshal(tokRec.Body.Bytes(), &tokResp)
	verifier, err := auth.ParseAPIToken(tokResp.Token)
	if err != nil {
		t.Fatalf("ParseAPIToken: %v", err)
	}
	_, claims, err := verifier.Verify(cfg.LiveKitAPISecret)
	if err != nil {
		t.Fatalf("verify JWT: %v", err)
	}
	if claims.Video == nil || claims.Video.CanPublish == nil || *claims.Video.CanPublish || claims.Video.CanSubscribe == nil || *claims.Video.CanSubscribe {
		t.Fatalf("expected deafened reconnect JWT to enforce canPublish=false and canSubscribe=false, got %+v", claims.Video)
	}
	// Restore alice into tracker for the rest of the test flow.
	tracker.HandleWebhookEvent(presence.WebhookEvent{
		Event:       "participant_joined",
		Room:        presence.WebhookRoom{Name: "mumbo-root"},
		Participant: presence.WebhookParticipant{Identity: "alice", Name: "Alice"},
	}, func(rn string) string {
		if ch, ok := store.GetByRoomName(rn); ok {
			return ch.ID
		}
		return ""
	})

	// Re-deafen is idempotent and preserves was_muted_before_deafen=false.
	rec = doAdminRequest(t, h, http.MethodPost, "/api/v1/admin/rooms/mumbo-root/participants/alice/deafen", "mod-sess", "mod-csrf", map[string]any{"deafened": true})
	if rec.Code != http.StatusOK {
		t.Fatalf("re-deafen alice: want 200, got %d", rec.Code)
	}
	_ = json.Unmarshal(rec.Body.Bytes(), &modResp)
	if modResp.WasMutedBeforeDeafen == nil || *modResp.WasMutedBeforeDeafen {
		t.Fatalf("re-deafen overwrote was_muted_before_deafen: %+v", modResp)
	}

	// Unmuting while deafened returns 409 Conflict and preserves muted=true, deafened=true.
	rec = doAdminRequest(t, h, http.MethodPost, "/api/v1/admin/rooms/mumbo-root/participants/alice/mute", "mod-sess", "mod-csrf", map[string]any{"muted": false})
	if rec.Code != http.StatusConflict {
		t.Fatalf("unmute while deafened: want 409, got %d (%s)", rec.Code, rec.Body.String())
	}

	// Undeafen restores muted=false, can_subscribe=true, and can_publish=true.
	rec = doAdminRequest(t, h, http.MethodPost, "/api/v1/admin/rooms/mumbo-root/participants/alice/deafen", "mod-sess", "mod-csrf", map[string]any{"deafened": false})
	if rec.Code != http.StatusOK {
		t.Fatalf("undeafen alice: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}
	_ = json.Unmarshal(rec.Body.Bytes(), &modResp)
	if modResp.Muted == nil || *modResp.Muted || modResp.Deafened == nil || *modResp.Deafened || modResp.CanSubscribe == nil || !*modResp.CanSubscribe {
		t.Fatalf("unexpected undeafen response: %+v", modResp)
	}
	if last := mockRooms.updateCalls[len(mockRooms.updateCalls)-1]; last.Permission == nil || last.Permission.CanSubscribe == nil || !*last.Permission.CanSubscribe || last.Permission.CanPublish == nil || !*last.Permission.CanPublish {
		t.Fatalf("expected undeafen to restore CanSubscribe=true and CanPublish=true, got %+v", last.Permission)
	}

	// Explicit server-mute enforces CanPublish=false on SFU and /token reconnect.
	rec = doAdminRequest(t, h, http.MethodPost, "/api/v1/admin/rooms/mumbo-root/participants/alice/mute", "mod-sess", "mod-csrf", map[string]any{"muted": true})
	if rec.Code != http.StatusOK {
		t.Fatalf("mute alice: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}
	if last := mockRooms.updateCalls[len(mockRooms.updateCalls)-1]; last.Permission == nil || last.Permission.CanPublish == nil || *last.Permission.CanPublish {
		t.Fatalf("expected mute to set CanPublish=false, got %+v", last.Permission)
	}
	tokRec = doAdminRequest(t, h, http.MethodPost, "/api/v1/channels/root/token", "", "", map[string]any{"identity": "alice", "display_name": "Alice"})
	_ = json.Unmarshal(tokRec.Body.Bytes(), &tokResp)
	verifier, _ = auth.ParseAPIToken(tokResp.Token)
	_, claims, _ = verifier.Verify(cfg.LiveKitAPISecret)
	if claims.Video == nil || claims.Video.CanPublish == nil || *claims.Video.CanPublish || claims.Video.CanSubscribe == nil || !*claims.Video.CanSubscribe {
		t.Fatalf("expected muted reconnect JWT to enforce canPublish=false and canSubscribe=true, got %+v", claims.Video)
	}
	// Clear alice's server mute for subsequent move/kick checks.
	rec = doAdminRequest(t, h, http.MethodPost, "/api/v1/admin/rooms/mumbo-root/participants/alice/mute", "mod-sess", "mod-csrf", map[string]any{"muted": false})
	if rec.Code != http.StatusOK {
		t.Fatalf("unmute alice: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}

	// Deafen muted Bob, then undeafen -> restores muted=true and CanPublish=false.
	rec = doAdminRequest(t, h, http.MethodPost, "/api/v1/admin/rooms/"+teamCh.RoomName()+"/participants/bob/deafen", "mod-sess", "mod-csrf", map[string]any{"deafened": true})
	if rec.Code != http.StatusOK {
		t.Fatalf("deafen bob: want 200, got %d", rec.Code)
	}
	rec = doAdminRequest(t, h, http.MethodPost, "/api/v1/admin/rooms/"+teamCh.RoomName()+"/participants/bob/deafen", "mod-sess", "mod-csrf", map[string]any{"deafened": false})
	if rec.Code != http.StatusOK {
		t.Fatalf("undeafen bob: want 200, got %d", rec.Code)
	}
	_ = json.Unmarshal(rec.Body.Bytes(), &modResp)
	if modResp.Muted == nil || !*modResp.Muted {
		t.Fatalf("expected Bob mute=true restored after undeafen, got %+v", modResp)
	}
	if last := mockRooms.updateCalls[len(mockRooms.updateCalls)-1]; last.Permission == nil || last.Permission.CanSubscribe == nil || !*last.Permission.CanSubscribe || last.Permission.CanPublish == nil || *last.Permission.CanPublish {
		t.Fatalf("expected Bob undeafen to restore CanSubscribe=true and keep CanPublish=false, got %+v", last.Permission)
	}

	// Move Alice into full Team channel (max_users=1, occupied by Bob) -> 409 before SFU call.
	rec = doAdminRequest(t, h, http.MethodPost, "/api/v1/admin/rooms/mumbo-root/participants/alice/move", "mod-sess", "mod-csrf", map[string]any{"target_channel_id": teamCh.ID, "reason": "regroup"})
	if rec.Code != http.StatusConflict {
		t.Fatalf("move to full channel: want 409, got %d (%s)", rec.Code, rec.Body.String())
	}
	if len(mockRooms.moveCalls) != 0 {
		t.Fatalf("MoveParticipant must not be called when target channel is full, got %v", mockRooms.moveCalls)
	}

	// Expand Team max_users via PATCH /api/v1/admin/channels/{id}, then move Alice.
	rec = doAdminRequest(t, h, http.MethodPatch, "/api/v1/admin/channels/"+teamCh.ID, "mod-sess", "mod-csrf", map[string]any{"max_users": 4, "description": "Squad"})
	if rec.Code != http.StatusOK {
		t.Fatalf("PATCH channel: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}

	// Toggle media ACL flags via PATCH /api/v1/admin/channels/{id} and verify audit changed_fields.
	rec = doAdminRequest(t, h, http.MethodPatch, "/api/v1/admin/channels/"+teamCh.ID, "mod-sess", "mod-csrf", map[string]any{
		"allow_screen_share": true,
		"allow_video":        true,
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("PATCH channel media flags: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}
	var updatedTeam channel.Channel
	if err := json.Unmarshal(rec.Body.Bytes(), &updatedTeam); err != nil {
		t.Fatalf("decode updated channel: %v", err)
	}
	if !updatedTeam.AllowScreenShare || !updatedTeam.AllowVideo {
		t.Fatalf("expected updated media flags true, got %+v", updatedTeam)
	}
	auditMu.Lock()
	var foundMediaAudit bool
	for _, ev := range auditEvents {
		if ev.Action != "channel_updated" || ev.TargetID != teamCh.ID {
			continue
		}
		fields, _ := ev.Metadata["changed_fields"].([]string)
		hasScreen, hasVideo := false, false
		for _, f := range fields {
			if f == "allow_screen_share" {
				hasScreen = true
			}
			if f == "allow_video" {
				hasVideo = true
			}
		}
		if hasScreen && hasVideo {
			foundMediaAudit = true
			break
		}
	}
	auditMu.Unlock()
	if !foundMediaAudit {
		t.Fatal("expected channel_updated audit entry with allow_screen_share and allow_video in changed_fields")
	}

	// Root rename & self-cycle rejected with 400.
	if rec := doAdminRequest(t, h, http.MethodPatch, "/api/v1/admin/channels/root", "mod-sess", "mod-csrf", map[string]any{"name": "NotRoot"}); rec.Code != http.StatusBadRequest {
		t.Fatalf("root rename: want 400, got %d", rec.Code)
	}
	if rec := doAdminRequest(t, h, http.MethodPatch, "/api/v1/admin/channels/"+teamCh.ID, "mod-sess", "mod-csrf", map[string]any{"parent_id": teamCh.ID}); rec.Code != http.StatusBadRequest {
		t.Fatalf("cycle PATCH: want 400, got %d", rec.Code)
	}

	// Move Alice when SFU returns Unimplemented -> OSS PerformRpc fallback succeeds with move_mode=rpc_switch.
	mockRooms.moveErr = livekit.ErrUnsupportedRPC
	mockRooms.rpcErr = nil
	mockRooms.rpcResp = `{"accepted":true}`
	rec = doAdminRequest(t, h, http.MethodPost, "/api/v1/admin/rooms/mumbo-root/participants/alice/move", "mod-sess", "mod-csrf", map[string]any{"target_channel_id": teamCh.ID})
	if rec.Code != http.StatusOK {
		t.Fatalf("move unsupported RPC fallback: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}
	var rpcMoveResp adminModerationResponse
	_ = json.Unmarshal(rec.Body.Bytes(), &rpcMoveResp)
	if rpcMoveResp.MoveMode != livekit.MoveModeRPCSwitch || rpcMoveResp.RequestID == "" {
		t.Fatalf("expected rpc_switch move response, got %+v", rpcMoveResp)
	}

	// Move Alice succeeds via MoveParticipant -> move_mode=sfu_move and updates tracker.
	mockRooms.moveErr = nil
	rec = doAdminRequest(t, h, http.MethodPost, "/api/v1/admin/rooms/mumbo-root/participants/alice/move", "mod-sess", "mod-csrf", map[string]any{"target_channel_id": teamCh.ID, "reason": "moved"})
	if rec.Code != http.StatusOK {
		t.Fatalf("move alice: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}
	var sfuMoveResp adminModerationResponse
	_ = json.Unmarshal(rec.Body.Bytes(), &sfuMoveResp)
	if sfuMoveResp.MoveMode != livekit.MoveModeSFU {
		t.Fatalf("expected sfu_move move response, got %+v", sfuMoveResp)
	}
	if !tracker.HasParticipant(teamCh.RoomName(), "alice") || tracker.HasParticipant("mumbo-root", "alice") {
		t.Fatal("expected tracker to reflect moved participant")
	}

	// Kick Alice -> removes from tracker and records audit hook.
	rec = doAdminRequest(t, h, http.MethodPost, "/api/v1/admin/rooms/"+teamCh.RoomName()+"/participants/alice/kick", "mod-sess", "mod-csrf", map[string]any{"reason": "rule violation"})
	if rec.Code != http.StatusOK {
		t.Fatalf("kick alice: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}
	if tracker.HasParticipant(teamCh.RoomName(), "alice") {
		t.Fatal("expected kicked participant removed from tracker")
	}

	// Dedicated admin listener wired with NewAdminHandlerWithOptions serves room/channel routes.
	dedicated := NewAdminHandlerWithOptions(
		cfg, adminSvc, nil,
		WithChannelStore(store),
		WithRoomManager(mockRooms),
		WithPresenceTracker(tracker),
		WithPresenceStore(mcpPresence),
	)
	if rec := doAdminRequest(t, dedicated, http.MethodGet, "/api/v1/admin/rooms", "viewer-sess", "", nil); rec.Code != http.StatusOK {
		t.Fatalf("dedicated GET rooms: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}
	if rec := doAdminRequest(t, dedicated, http.MethodPatch, "/api/v1/admin/channels/"+teamCh.ID, "mod-sess", "mod-csrf", map[string]any{"description": "Updated"}); rec.Code != http.StatusOK {
		t.Fatalf("dedicated PATCH channel: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}

	auditMu.Lock()
	gotAudit := len(auditEvents)
	auditMu.Unlock()
	if gotAudit < 6 {
		t.Fatalf("expected audit hook events for moderation & channel updates, got %d", gotAudit)
	}
}
