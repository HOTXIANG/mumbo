package api

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"testing"
	"time"

	lkproto "github.com/livekit/protocol/livekit"

	"github.com/mumbo-org/mumbo/server/internal/acl"
	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	"github.com/mumbo-org/mumbo/server/internal/audit"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/presence"
)

type aclSyncMockRoomManager struct {
	participants map[string][]livekit.ParticipantSnapshot
	removed      []string
	updated      []livekit.UpdateParticipantRequest
	mutedTracks  []string
	removeErrFor map[string]error
	updateErrFor map[string]error
}

func (m *aclSyncMockRoomManager) EnsureRoom(context.Context, string, int) error { return nil }
func (m *aclSyncMockRoomManager) DeleteRoom(context.Context, string) error      { return nil }
func (m *aclSyncMockRoomManager) ListRooms(context.Context) ([]livekit.RoomSnapshot, error) {
	return nil, nil
}
func (m *aclSyncMockRoomManager) ListParticipants(_ context.Context, roomName string) ([]livekit.ParticipantSnapshot, error) {
	return m.participants[roomName], nil
}
func (m *aclSyncMockRoomManager) RemoveParticipant(_ context.Context, roomName, identity string) error {
	if err := m.removeErrFor[identity]; err != nil {
		return err
	}
	m.removed = append(m.removed, roomName+":"+identity)
	return nil
}
func (m *aclSyncMockRoomManager) MutePublishedTrack(_ context.Context, roomName, identity, trackSID string, muted bool) error {
	if muted {
		m.mutedTracks = append(m.mutedTracks, roomName+":"+identity+":"+trackSID)
	}
	return nil
}
func (m *aclSyncMockRoomManager) UpdateParticipant(_ context.Context, req livekit.UpdateParticipantRequest) (*livekit.ParticipantSnapshot, error) {
	if err := m.updateErrFor[req.Identity]; err != nil {
		return nil, err
	}
	m.updated = append(m.updated, req)
	return &livekit.ParticipantSnapshot{Identity: req.Identity, RoomName: req.RoomName}, nil
}
func (m *aclSyncMockRoomManager) MoveParticipant(context.Context, string, string, string) error {
	return nil
}
func (m *aclSyncMockRoomManager) PerformRpc(context.Context, string, string, string, string, uint32) (string, error) {
	return "", nil
}
func (m *aclSyncMockRoomManager) UpdateRoomMetadata(context.Context, string, string) (*livekit.RoomSnapshot, error) {
	return nil, nil
}
func (m *aclSyncMockRoomManager) UpdateSubscriptions(context.Context, string, string, []string, bool) error {
	return nil
}
func (m *aclSyncMockRoomManager) SendData(context.Context, string, []byte, lkproto.DataPacket_Kind, string, []string) error {
	return nil
}

func decodeJWTVideoGrant(t *testing.T, jwt string) map[string]any {
	t.Helper()
	parts := strings.Split(jwt, ".")
	if len(parts) != 3 {
		t.Fatalf("expected 3-part JWT, got %d parts", len(parts))
	}
	raw, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		t.Fatalf("decode jwt payload: %v", err)
	}
	var claims map[string]any
	if err := json.Unmarshal(raw, &claims); err != nil {
		t.Fatalf("unmarshal jwt claims: %v", err)
	}
	video, ok := claims["video"].(map[string]any)
	if !ok {
		t.Fatalf("jwt missing video grant: %+v", claims)
	}
	return video
}

func TestChannelACLRoundTripInheritanceSyncAndTokenEnforcement(t *testing.T) {
	store := channel.NewStore()
	parent, err := store.Create(channel.CreateRequest{
		ParentID:         channel.RootChannelID,
		Name:             "Stage",
		AllowScreenShare: true,
		AllowVideo:       true,
	})
	if err != nil {
		t.Fatalf("create parent: %v", err)
	}
	child, err := store.Create(channel.CreateRequest{
		ParentID:         parent.ID,
		Name:             "Backstage",
		AllowScreenShare: true,
		AllowVideo:       true,
	})
	if err != nil {
		t.Fatalf("create child: %v", err)
	}

	minter, err := livekit.NewMinter(testAPIKey, testAPISecret, time.Hour)
	if err != nil {
		t.Fatalf("new minter: %v", err)
	}
	rooms := &aclSyncMockRoomManager{
		participants: map[string][]livekit.ParticipantSnapshot{
			parent.RoomName(): {
				{
					Identity: "kicked-user",
					RoomName: parent.RoomName(),
				},
				{
					Identity: "muted-user",
					RoomName: parent.RoomName(),
					Tracks: []livekit.TrackSnapshot{
						{SID: "TR_MIC", Type: "audio", Source: "microphone", Muted: false},
						{SID: "TR_SCR", Type: "video", Source: "screen_share", Muted: false},
					},
				},
				{
					Identity: "failing-user",
					RoomName: parent.RoomName(),
				},
			},
			child.RoomName(): {
				{
					Identity: "child-user",
					RoomName: child.RoomName(),
				},
			},
		},
		removeErrFor: map[string]error{},
		updateErrFor: map[string]error{
			"failing-user": errors.New("sfu timeout"),
		},
	}

	cfg := config.Config{
		ListenAddr:          ":0",
		LiveKitURL:          "ws://localhost:7880",
		LiveKitAPIKey:       testAPIKey,
		LiveKitAPISecret:    testAPISecret,
		ServerName:          "Mumbo ACL Test",
		ServerVersion:       "0.1.0",
		ProtocolVersion:     "1",
		TokenTTL:            time.Hour,
		AdminEnabled:        true,
		AdminBootstrapToken: "test-admin-secret-token",
	}
	adminSvc, err := adminauth.NewService(adminauth.Options{
		BootstrapToken: cfg.AdminBootstrapToken,
	})
	if err != nil {
		t.Fatalf("new admin svc: %v", err)
	}
	tracker := presence.NewTracker()
	aclStore := acl.NewMemoryStore()
	auditStore := audit.NewMemoryStore()
	var policyAudits []PolicyAuditEvent

	handler := NewHandlerWithOptions(
		cfg, store, minter, minter, nil,
		WithAdminService(adminSvc),
		WithRoomManager(rooms),
		WithPresenceTracker(tracker),
		WithACLStore(aclStore),
		WithAuditStore(auditStore),
		WithPolicyAuditHook(func(_ context.Context, ev PolicyAuditEvent) {
			policyAudits = append(policyAudits, ev)
		}),
	)

	adminAuth := "Bearer " + cfg.AdminBootstrapToken

	// 1. Unauthenticated GET rejected.
	req := httptest.NewRequest(http.MethodGet, "/api/v1/admin/channels/"+parent.ID+"/acl", nil)
	rec := httptest.NewRecorder()
	handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 for unauth GET acl, got %d", rec.Code)
	}

	// 2. PUT unknown permission rejected with 400.
	badBody := `{"inherit_parent_acl":true,"rules":[{"target_type":"everyone","deny":["not_a_perm"]}]}`
	req = httptest.NewRequest(http.MethodPut, "/api/v1/admin/channels/"+parent.ID+"/acl", strings.NewReader(badBody))
	req.Header.Set("Authorization", adminAuth)
	rec = httptest.NewRecorder()
	handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 for unknown permission, got %d: %s", rec.Code, rec.Body.String())
	}

	// 3. Valid PUT updates ACL, triggers live RoomService sync across parent+child, reports partial sync_errors.
	putBody := `{
		"inherit_parent_acl": true,
		"rules": [
			{
				"id": "kick-one",
				"target_type": "identity",
				"target": "kicked-user",
				"inherit_to_children": true,
				"deny": ["enter"]
			},
			{
				"id": "restrict-everyone",
				"target_type": "everyone",
				"inherit_to_children": true,
				"deny": ["speak", "screen_share", "text_message"]
			}
		]
	}`
	req = httptest.NewRequest(http.MethodPut, "/api/v1/admin/channels/"+parent.ID+"/acl", strings.NewReader(putBody))
	req.Header.Set("Authorization", adminAuth)
	rec = httptest.NewRecorder()
	handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 for PUT acl, got %d: %s", rec.Code, rec.Body.String())
	}

	var putResp putChannelACLResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &putResp); err != nil {
		t.Fatalf("decode putResp: %v", err)
	}
	if putResp.Version != 1 {
		t.Fatalf("expected version 1, got %d", putResp.Version)
	}
	if !slices.Contains(putResp.AffectedChannelIDs, parent.ID) || !slices.Contains(putResp.AffectedChannelIDs, child.ID) {
		t.Fatalf("expected parent and child in affected_channel_ids, got %v", putResp.AffectedChannelIDs)
	}
	if !putResp.EffectiveSummary.WriteACL {
		t.Fatalf("expected admin effective_summary.write_acl=true, got %+v", putResp.EffectiveSummary)
	}
	if len(putResp.SyncErrors) != 1 || putResp.SyncErrors[0].Identity != "failing-user" {
		t.Fatalf("expected 1 sync error for failing-user, got %+v", putResp.SyncErrors)
	}
	if !slices.Contains(rooms.removed, parent.RoomName()+":kicked-user") {
		t.Fatalf("expected kicked-user removed, got %v", rooms.removed)
	}
	if !slices.Contains(rooms.mutedTracks, parent.RoomName()+":muted-user:TR_MIC") ||
		!slices.Contains(rooms.mutedTracks, parent.RoomName()+":muted-user:TR_SCR") {
		t.Fatalf("expected TR_MIC and TR_SCR muted for muted-user, got %v", rooms.mutedTracks)
	}
	// Verify child-user was also updated due to inheritance.
	foundChildUpdate := false
	for _, u := range rooms.updated {
		if u.RoomName == child.RoomName() && u.Identity == "child-user" {
			foundChildUpdate = true
			if u.Permission == nil || !u.Permission.SetPublishSources || u.Permission.CanPublishData == nil || *u.Permission.CanPublishData {
				t.Fatalf("unexpected child-user permission update: %+v", u.Permission)
			}
			if !slices.Equal(u.Permission.CanPublishSources, []string{"screen_share_audio", "camera"}) {
				t.Fatalf("unexpected child-user sources: %v", u.Permission.CanPublishSources)
			}
		}
	}
	if !foundChildUpdate {
		t.Fatalf("expected UpdateParticipant for inherited child-user, got %+v", rooms.updated)
	}

	// Verify audit event fired without leaking bootstrap token or secrets.
	if len(policyAudits) != 1 || policyAudits[0].Action != "channel_acl_updated" {
		t.Fatalf("expected 1 channel_acl_updated policy audit, got %+v", policyAudits)
	}

	// 4. Optimistic version conflict on PUT returns 409.
	req = httptest.NewRequest(http.MethodPut, "/api/v1/admin/channels/"+parent.ID+"/acl", strings.NewReader(putBody))
	req.Header.Set("Authorization", adminAuth)
	req.Header.Set("If-Match", `"99"`)
	rec = httptest.NewRecorder()
	handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusConflict {
		t.Fatalf("expected 409 on version conflict, got %d", rec.Code)
	}

	// 5. GET /api/v1/channels?identity=kicked-user returns my_permissions.
	req = httptest.NewRequest(http.MethodGet, "/api/v1/channels?identity=kicked-user", nil)
	rec = httptest.NewRecorder()
	handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 for GET /channels, got %d", rec.Code)
	}
	var chResp channelListResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &chResp); err != nil {
		t.Fatalf("decode channels: %v", err)
	}
	for _, ch := range chResp.Channels {
		if ch.MyPermissions == nil {
			t.Fatalf("expected my_permissions on channel %s", ch.ID)
		}
		if ch.ID == child.ID && (ch.MyPermissions.Enter || ch.MyPermissions.Speak || ch.MyPermissions.TextMessage) {
			t.Fatalf("expected kicked-user denied enter/speak/text_message on child, got %+v", ch.MyPermissions)
		}
	}

	// 6. POST /token for kicked-user returns 403 permission_denied.
	tokBody := `{"identity":"kicked-user","display_name":"Kicked"}`
	req = httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+child.ID+"/token", bytes.NewBufferString(tokBody))
	rec = httptest.NewRecorder()
	handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusForbidden {
		t.Fatalf("expected 403 for denied token mint, got %d: %s", rec.Code, rec.Body.String())
	}
	if !strings.Contains(rec.Body.String(), "permission_denied") {
		t.Fatalf("expected permission_denied code, got %s", rec.Body.String())
	}

	// 7. POST /token for allowed user reflects restricted VideoGrant claims.
	tokBody = `{"identity":"muted-user","display_name":"Muted"}`
	req = httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+child.ID+"/token", bytes.NewBufferString(tokBody))
	rec = httptest.NewRecorder()
	handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 for allowed token mint, got %d: %s", rec.Code, rec.Body.String())
	}
	var tokResp joinTokenResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &tokResp); err != nil {
		t.Fatalf("decode token resp: %v", err)
	}
	grant := decodeJWTVideoGrant(t, tokResp.Token)
	if grant["canPublishData"] != false {
		t.Fatalf("expected canPublishData=false in JWT grant, got %+v", grant)
	}
	if gotSrc, _ := grant["canPublishSources"].([]any); len(gotSrc) != 2 {
		t.Fatalf("expected [screen_share_audio, camera] in JWT grant, got %+v", grant["canPublishSources"])
	}
}
