package api

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/livekit/protocol/auth"

	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
)

func TestPublicCreateTokenAttributesAndPrivilegeEscalationGuards(t *testing.T) {
	h := newTestHandler(t)

	// Valid attributes are accepted and minted into the JWT claims.
	rec := doJSON(t, h, http.MethodPost, "/api/v1/channels/root/token", map[string]any{
		"identity":     "alice",
		"display_name": "Alice",
		"metadata":     `{"note":"hi"}`,
		"attributes":   map[string]string{"role": "speaker", "lang": "en"},
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("valid token with attributes: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}
	var tok joinTokenResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &tok); err != nil {
		t.Fatalf("decode token response: %v", err)
	}
	verifier, err := auth.ParseAPIToken(tok.Token)
	if err != nil {
		t.Fatalf("ParseAPIToken: %v", err)
	}
	_, claims, err := verifier.Verify(testAPISecret)
	if err != nil {
		t.Fatalf("Verify: %v", err)
	}
	if claims.Attributes["role"] != "speaker" || claims.Attributes["lang"] != "en" {
		t.Fatalf("unexpected attributes in JWT: %+v", claims.Attributes)
	}
	if claims.Video.Hidden || claims.Video.Agent || claims.Video.Recorder || claims.Video.CanSubscribeMetrics != nil {
		t.Fatalf("public token must not grant privileged flags: %+v", claims.Video)
	}

	// Reserved lk. prefix and oversized attributes rejected with 400.
	badAttrCases := []struct {
		name  string
		attrs map[string]string
	}{
		{"lk lowercase", map[string]string{"lk.region": "us"}},
		{"lk uppercase", map[string]string{"LK.region": "us"}},
		{"empty key", map[string]string{"": "v"}},
		{"oversized", map[string]string{"data": strings.Repeat("a", livekit.MaxAttributesBytes)}},
	}
	for _, tc := range badAttrCases {
		t.Run("reject_attr_"+tc.name, func(t *testing.T) {
			r := doJSON(t, h, http.MethodPost, "/api/v1/channels/root/token", map[string]any{
				"identity":   "alice",
				"attributes": tc.attrs,
			})
			if r.Code != http.StatusBadRequest {
				t.Fatalf("%s: want 400, got %d (%s)", tc.name, r.Code, r.Body.String())
			}
			var env errorEnvelope
			if err := json.Unmarshal(r.Body.Bytes(), &env); err != nil || env.Error.Code != "invalid_attributes" {
				t.Fatalf("%s: expected invalid_attributes, got %s", tc.name, r.Body.String())
			}
		})
	}

	// Multi-byte UTF-8 metadata exceeding 2048 bytes (even if < 2048 runes) rejected with 400.
	metaRec := doJSON(t, h, http.MethodPost, "/api/v1/channels/root/token", map[string]any{
		"identity": "alice",
		"metadata": strings.Repeat("😀", 600),
	})
	if metaRec.Code != http.StatusBadRequest {
		t.Fatalf("oversized utf8 metadata: want 400, got %d (%s)", metaRec.Code, metaRec.Body.String())
	}

	// Ordinary callers cannot self-escalate privileged VideoGrant fields.
	escalationFields := []map[string]any{
		{"identity": "eve", "agent": true},
		{"identity": "eve", "recorder": true},
		{"identity": "eve", "hidden": true},
		{"identity": "eve", "can_subscribe_metrics": true},
		{"identity": "eve", "can_publish_sources": []string{"screen_share"}},
		{"identity": "eve", "can_update_own_metadata": true},
		{"identity": "eve", "can_publish": true},
		{"identity": "eve", "can_subscribe": false},
		{"identity": "eve", "can_publish_data": false},
	}
	for _, body := range escalationFields {
		r := doJSON(t, h, http.MethodPost, "/api/v1/channels/root/token", body)
		if r.Code != http.StatusBadRequest {
			t.Fatalf("privilege escalation attempt %v: want 400, got %d (%s)", body, r.Code, r.Body.String())
		}
	}
}

func sendRoleJSON(t *testing.T, h http.Handler, method, path, role string, body any) *httptest.ResponseRecorder {
	t.Helper()
	var buf bytes.Buffer
	if body != nil {
		if err := json.NewEncoder(&buf).Encode(body); err != nil {
			t.Fatalf("encode body: %v", err)
		}
	}
	req := httptest.NewRequest(method, path, &buf)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if role != "" {
		req.AddCookie(&http.Cookie{Name: adminauth.SessionCookieName, Value: "sess-" + role})
		req.Header.Set("X-CSRF-Token", "csrf-"+role)
	}
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	return rec
}

func TestAdminGrantMetadataSubscriptionsAndPrivilegedTokenEndpoints(t *testing.T) {
	store := channel.NewStore()
	minter, err := livekit.NewMinter(testAPIKey, testAPISecret, time.Hour)
	if err != nil {
		t.Fatalf("livekit.NewMinter: %v", err)
	}

	sessStore := &roleSessionStore{sessions: make(map[string]adminauth.Session)}
	adminSvc, err := adminauth.NewService(adminauth.Options{
		BootstrapToken: "bootstrap-secret-token-1234",
		Store:          sessStore,
		CookiePath:     adminauth.SharedCookiePath,
	})
	if err != nil {
		t.Fatalf("adminauth.NewService: %v", err)
	}
	now := time.Now().UTC()
	for _, role := range []adminauth.Role{adminauth.RoleViewer, adminauth.RoleModerator, adminauth.RoleAdmin} {
		_ = sessStore.Create(t.Context(), adminauth.Session{
			ID:         "sess-" + string(role),
			Subject:    string(role) + "-user",
			Role:       role,
			AuthMethod: adminauth.AuthMethodSession,
			CSRFToken:  "csrf-" + string(role),
			ExpiresAt:  now.Add(time.Hour),
		})
	}

	mockRooms := &mockModerationRoomManager{
		rooms: []livekit.RoomSnapshot{
			{Name: "mumbo-root", NumParticipants: 1, MaxParticipants: 10, Metadata: `{"topic":"lobby"}`},
		},
		participants: map[string][]livekit.ParticipantSnapshot{
			"mumbo-root": {
				{
					Identity:            "agent-1",
					Name:                "Agent",
					RoomName:            "mumbo-root",
					Metadata:            `{"kind":"agent"}`,
					Attributes:          map[string]string{"role": "assistant"},
					CanSubscribe:        true,
					CanPublish:          true,
					CanPublishData:      true,
					CanPublishSources:   []string{"microphone"},
					CanUpdateMetadata:   true,
					CanSubscribeMetrics: true,
					Hidden:              true,
					Agent:               true,
					JoinedAt:            now,
				},
			},
		},
	}

	cfg := config.Config{
		ServerName:          "Mumbo Test",
		ServerVersion:       "0.1.0",
		ProtocolVersion:     "1",
		LiveKitURL:          "ws://127.0.0.1:7880",
		AdminEnabled:        true,
		AdminBootstrapToken: "bootstrap-secret-token-1234",
	}
	eventLog := events.NewLog(64)
	dedicated := NewAdminHandlerWithOptions(
		cfg,
		adminSvc,
		nil,
		WithChannelStore(store),
		WithTokenMinter(minter),
		WithRoomManager(mockRooms),
		WithEventLog(eventLog),
	)

	// Note: dedicated handler doesn't take minter directly via Option; verify via shared mount too.
	shared := NewHandlerWithOptions(
		cfg,
		store,
		minter,
		minter,
		nil,
		WithAdminService(adminSvc),
		WithRoomManager(mockRooms),
		WithEventLog(eventLog),
	)

	// GET /api/v1/admin/rooms exposes room metadata.
	roomsRec := sendRoleJSON(t, dedicated, http.MethodGet, "/api/v1/admin/rooms", "viewer", nil)
	if roomsRec.Code != http.StatusOK {
		t.Fatalf("GET rooms: want 200, got %d (%s)", roomsRec.Code, roomsRec.Body.String())
	}
	var roomsResp adminRoomsResponse
	if err := json.Unmarshal(roomsRec.Body.Bytes(), &roomsResp); err != nil {
		t.Fatalf("decode rooms: %v", err)
	}
	if len(roomsResp.Rooms) != 1 || roomsResp.Rooms[0].Metadata != `{"topic":"lobby"}` {
		t.Fatalf("expected room metadata in summary, got %+v", roomsResp.Rooms)
	}

	// GET /api/v1/admin/rooms/{roomName}/participants exposes attributes/metadata/role flags.
	partsRec := sendRoleJSON(t, dedicated, http.MethodGet, "/api/v1/admin/rooms/mumbo-root/participants", "viewer", nil)
	if partsRec.Code != http.StatusOK {
		t.Fatalf("GET participants: want 200, got %d (%s)", partsRec.Code, partsRec.Body.String())
	}
	var partsResp adminRoomParticipantsResponse
	if err := json.Unmarshal(partsRec.Body.Bytes(), &partsResp); err != nil {
		t.Fatalf("decode participants: %v", err)
	}
	if len(partsResp.Participants) != 1 {
		t.Fatalf("expected 1 participant, got %+v", partsResp.Participants)
	}
	ap := partsResp.Participants[0]
	if ap.Metadata != `{"kind":"agent"}` || ap.Attributes["role"] != "assistant" ||
		!ap.Hidden || !ap.Agent || ap.Recorder ||
		!slices.Equal(ap.CanPublishSources, []string{"microphone"}) ||
		ap.CanUpdateMetadata == nil || !*ap.CanUpdateMetadata ||
		ap.CanSubscribeMetrics == nil || !*ap.CanSubscribeMetrics {
		t.Fatalf("unexpected admin participant summary: %+v", ap)
	}

	// PUT /api/v1/admin/rooms/{roomName}/metadata: viewer forbidden, moderator allowed.
	r := sendRoleJSON(t, dedicated, http.MethodPut, "/api/v1/admin/rooms/mumbo-root/metadata", "viewer", map[string]any{
		"metadata": `{"topic":"denied"}`,
	})
	if r.Code != http.StatusForbidden {
		t.Fatalf("viewer UpdateRoomMetadata: want 403, got %d", r.Code)
	}
	r = sendRoleJSON(t, dedicated, http.MethodPut, "/api/v1/admin/rooms/mumbo-root/metadata", "moderator", map[string]any{
		"metadata": strings.Repeat("x", livekit.MaxMetadataBytes+1),
	})
	if r.Code != http.StatusBadRequest {
		t.Fatalf("oversized UpdateRoomMetadata: want 400, got %d", r.Code)
	}
	r = sendRoleJSON(t, dedicated, http.MethodPut, "/api/v1/admin/rooms/mumbo-root/metadata", "moderator", map[string]any{
		"metadata": `{"topic":"stage"}`,
		"reason":   "switch to keynote",
	})
	if r.Code != http.StatusOK {
		t.Fatalf("moderator UpdateRoomMetadata: want 200, got %d (%s)", r.Code, r.Body.String())
	}
	var metaResp adminRoomMetadataResponse
	if err := json.Unmarshal(r.Body.Bytes(), &metaResp); err != nil || !metaResp.OK || metaResp.Metadata != `{"topic":"stage"}` {
		t.Fatalf("unexpected metadata response: %s (err=%v)", r.Body.String(), err)
	}
	mockRooms.updateMetaErr = livekit.ErrRoomNotFound
	r = sendRoleJSON(t, dedicated, http.MethodPut, "/api/v1/admin/rooms/missing/metadata", "moderator", map[string]any{
		"metadata": `{"topic":"x"}`,
	})
	if r.Code != http.StatusNotFound {
		t.Fatalf("missing room UpdateRoomMetadata: want 404, got %d", r.Code)
	}
	mockRooms.updateMetaErr = nil

	// POST /api/v1/admin/rooms/{roomName}/participants/{identity}/subscriptions.
	r = sendRoleJSON(t, dedicated, http.MethodPost, "/api/v1/admin/rooms/mumbo-root/participants/alice/subscriptions", "viewer", map[string]any{
		"track_sids": []string{"TR_1"},
		"subscribe":  false,
	})
	if r.Code != http.StatusForbidden {
		t.Fatalf("viewer UpdateSubscriptions: want 403, got %d", r.Code)
	}
	r = sendRoleJSON(t, dedicated, http.MethodPost, "/api/v1/admin/rooms/mumbo-root/participants/alice/subscriptions", "moderator", map[string]any{
		"track_sids": []string{},
		"subscribe":  false,
	})
	if r.Code != http.StatusBadRequest {
		t.Fatalf("empty track_sids: want 400, got %d", r.Code)
	}
	r = sendRoleJSON(t, dedicated, http.MethodPost, "/api/v1/admin/rooms/mumbo-root/participants/alice/subscriptions", "moderator", map[string]any{
		"track_sids": []string{" TR_1 ", "TR_2", "TR_1"},
		"subscribe":  false,
		"reason":     "isolate audio",
	})
	if r.Code != http.StatusOK {
		t.Fatalf("moderator UpdateSubscriptions: want 200, got %d (%s)", r.Code, r.Body.String())
	}
	var subsResp adminUpdateSubscriptionsResponse
	if err := json.Unmarshal(r.Body.Bytes(), &subsResp); err != nil || !subsResp.OK || !slices.Equal(subsResp.TrackSIDs, []string{"TR_1", "TR_2"}) || subsResp.Subscribe {
		t.Fatalf("unexpected subscriptions response: %s (err=%v)", r.Body.String(), err)
	}
	mockRooms.updateSubsErr = livekit.ErrParticipantNotFound
	r = sendRoleJSON(t, dedicated, http.MethodPost, "/api/v1/admin/rooms/mumbo-root/participants/missing/subscriptions", "moderator", map[string]any{
		"track_sids": []string{"TR_1"},
		"subscribe":  true,
	})
	if r.Code != http.StatusNotFound {
		t.Fatalf("missing participant UpdateSubscriptions: want 404, got %d", r.Code)
	}
	mockRooms.updateSubsErr = nil

	// POST /api/v1/admin/channels/{id}/token requires admin role and mints fine-grained claims.
	r = sendRoleJSON(t, shared, http.MethodPost, "/api/v1/admin/channels/root/token", "moderator", map[string]any{
		"identity": "bot-1",
		"agent":    true,
	})
	if r.Code != http.StatusForbidden {
		t.Fatalf("moderator privileged token: want 403, got %d", r.Code)
	}
	r = sendRoleJSON(t, shared, http.MethodPost, "/api/v1/admin/channels/root/token", "admin", map[string]any{
		"identity":   "bot-1",
		"attributes": map[string]string{"lk.bad": "x"},
	})
	if r.Code != http.StatusBadRequest {
		t.Fatalf("admin token reserved lk. prefix: want 400, got %d", r.Code)
	}
	r = sendRoleJSON(t, shared, http.MethodPost, "/api/v1/admin/channels/root/token", "admin", map[string]any{
		"identity":            "bot-1",
		"can_publish_sources": []string{"invalid_source"},
	})
	if r.Code != http.StatusBadRequest {
		t.Fatalf("admin token invalid publish source: want 400, got %d", r.Code)
	}
	r = sendRoleJSON(t, shared, http.MethodPost, "/api/v1/admin/channels/root/token", "admin", map[string]any{
		"identity":                "recorder-1",
		"display_name":            "Recorder",
		"metadata":                `{"svc":"rec"}`,
		"attributes":              map[string]string{"role": "recorder"},
		"can_publish":             false,
		"can_subscribe":           true,
		"can_publish_data":        false,
		"can_publish_sources":     []string{"microphone", "screen_share"},
		"can_update_own_metadata": true,
		"can_subscribe_metrics":   true,
		"hidden":                  true,
		"agent":                   true,
		"recorder":                true,
	})
	if r.Code != http.StatusOK {
		t.Fatalf("admin privileged token: want 200, got %d (%s)", r.Code, r.Body.String())
	}
	var privTok joinTokenResponse
	if err := json.Unmarshal(r.Body.Bytes(), &privTok); err != nil {
		t.Fatalf("decode privileged token: %v", err)
	}
	verifier, err := auth.ParseAPIToken(privTok.Token)
	if err != nil {
		t.Fatalf("ParseAPIToken privileged: %v", err)
	}
	_, claims, err := verifier.Verify(testAPISecret)
	if err != nil {
		t.Fatalf("Verify privileged: %v", err)
	}
	if !claims.Video.Hidden || !claims.Video.Agent || !claims.Video.Recorder ||
		!claims.Video.GetCanSubscribeMetrics() || !claims.Video.GetCanUpdateOwnMetadata() ||
		claims.Video.GetCanPublish() || !claims.Video.GetCanSubscribe() || claims.Video.GetCanPublishData() ||
		!slices.Equal(claims.Video.CanPublishSources, []string{"microphone", "screen_share"}) ||
		claims.Attributes["role"] != "recorder" {
		t.Fatalf("unexpected privileged JWT claims: video=%+v attrs=%+v", claims.Video, claims.Attributes)
	}

	// POST /api/v1/admin/channels/{id}/token works on dedicated admin listener too.
	dedTok := sendRoleJSON(t, dedicated, http.MethodPost, "/api/v1/admin/channels/root/token", "admin", map[string]any{
		"identity": "agent-ded",
		"agent":    true,
	})
	if dedTok.Code != http.StatusOK {
		t.Fatalf("dedicated admin privileged token: want 200, got %d (%s)", dedTok.Code, dedTok.Body.String())
	}

	// Ensure minted JWT is never leaked in diagnostic event log and audit actions were recorded.
	seenActions := map[string]bool{}
	for _, ev := range eventLog.List("", 64) {
		seenActions[ev.Type] = true
		raw, _ := json.Marshal(ev)
		if strings.Contains(string(raw), privTok.Token) {
			t.Fatalf("minted JWT leaked into event log: %s", string(raw))
		}
	}
	for _, want := range []string{"room_metadata_updated", "participant_subscriptions_updated", "privileged_token_minted"} {
		if !seenActions[want] {
			t.Fatalf("expected audit event %q in event log, got %v", want, seenActions)
		}
	}
}
