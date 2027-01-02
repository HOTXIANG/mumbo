package api

import (
	"context"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/acl"
	"github.com/mumbo-org/mumbo/server/internal/audiomix"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/presence"
	"github.com/mumbo-org/mumbo/server/internal/rbac"
	"github.com/mumbo-org/mumbo/server/internal/users"
)

func mixerSnapshot(room string) livekit.ParticipantSnapshot {
	return livekit.ParticipantSnapshot{
		Identity: livekit.MixerIdentity,
		RoomName: room,
		Hidden:   true,
		Tracks:   []livekit.TrackSnapshot{{SID: "TR_MIX_ALICE", Type: "audio", Source: "microphone"}},
	}
}

func TestACLSyncNeverKicksOrMutesMixer(t *testing.T) {
	store := channel.NewStore()
	ch, err := store.Create(channel.CreateRequest{Name: "Restricted"})
	if err != nil {
		t.Fatalf("create: %v", err)
	}
	rooms := &aclSyncMockRoomManager{
		participants: map[string][]livekit.ParticipantSnapshot{
			ch.RoomName(): {
				mixerSnapshot(ch.RoomName()),
				{Identity: "guest-user", RoomName: ch.RoomName(), Tracks: []livekit.TrackSnapshot{{SID: "TR_GUEST", Type: "audio", Source: "microphone"}}},
			},
		},
		removeErrFor: map[string]error{},
		updateErrFor: map[string]error{},
	}
	minter, err := livekit.NewMinter(testAPIKey, testAPISecret, time.Hour)
	if err != nil {
		t.Fatalf("minter: %v", err)
	}
	cfg := config.Config{
		ListenAddr: ":0", LiveKitURL: "ws://localhost:7880", LiveKitAPIKey: testAPIKey, LiveKitAPISecret: testAPISecret,
		TokenTTL: time.Hour, AdminEnabled: true, AdminBootstrapToken: "mixer-acl-admin-token",
	}
	h := NewHandlerWithOptions(cfg, store, minter, minter, nil, WithRoomManager(rooms), WithPresenceTracker(presence.NewTracker()))

	for _, body := range []string{
		`{"inherit_parent_acl":true,"rules":[{"id":"mute-all","target_type":"everyone","deny":["speak"]}]}`,
		`{"inherit_parent_acl":true,"rules":[{"id":"lock","target_type":"everyone","deny":["enter"]}]}`,
	} {
		req := httptest.NewRequest(http.MethodPut, "/api/v1/admin/channels/"+ch.ID+"/acl", strings.NewReader(body))
		req.Header.Set("Authorization", "Bearer "+cfg.AdminBootstrapToken)
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		if rec.Code != http.StatusOK {
			t.Fatalf("PUT acl: %d %s", rec.Code, rec.Body.String())
		}
	}
	if !slices.Contains(rooms.removed, ch.RoomName()+":guest-user") || !slices.Contains(rooms.mutedTracks, ch.RoomName()+":guest-user:TR_GUEST") {
		t.Fatalf("guest must still be restricted: removed=%v muted=%v", rooms.removed, rooms.mutedTracks)
	}
	for _, r := range rooms.removed {
		if strings.Contains(r, livekit.MixerIdentity) {
			t.Fatalf("mixer kicked by ACL sync: %v", rooms.removed)
		}
	}
	for _, m := range rooms.mutedTracks {
		if strings.Contains(m, livekit.MixerIdentity) {
			t.Fatalf("mixer track muted by ACL sync: %v", rooms.mutedTracks)
		}
	}
	for _, u := range rooms.updated {
		if livekit.IsMixerIdentity(u.Identity) {
			t.Fatalf("mixer permissions rewritten by ACL sync: %+v", u)
		}
	}
}

func TestRBACIdentitySyncAndPermissionApplySkipMixer(t *testing.T) {
	store := channel.NewStore()
	ch, err := store.Create(channel.CreateRequest{Name: "Voice"})
	if err != nil {
		t.Fatalf("create: %v", err)
	}
	rooms := &aclSyncMockRoomManager{
		participants: map[string][]livekit.ParticipantSnapshot{ch.RoomName(): {mixerSnapshot(ch.RoomName())}},
		removeErrFor: map[string]error{},
		updateErrFor: map[string]error{},
	}
	s := &Server{
		channels: store,
		rooms:    rooms,
		acl:      acl.NewMemoryStore(),
		rbac:     rbac.NewMemoryStore(),
		users:    users.NewMemoryStore(),
		logger:   slog.New(slog.NewTextHandler(io.Discard, nil)),
	}
	if _, errs := s.syncIdentityPermissions(context.Background(), livekit.MixerIdentity); len(errs) != 0 {
		t.Fatalf("sync errors: %+v", errs)
	}
	if errs := s.applyParticipantPermissions(context.Background(), ch, mixerSnapshot(ch.RoomName()), acl.EffectivePermissions{}); len(errs) != 0 {
		t.Fatalf("apply errors: %+v", errs)
	}
	if len(rooms.removed) != 0 || len(rooms.updated) != 0 || len(rooms.mutedTracks) != 0 {
		t.Fatalf("mixer touched: removed=%v updated=%v muted=%v", rooms.removed, rooms.updated, rooms.mutedTracks)
	}
}

func TestTokenRefreshFallsBackToStoredPreferredMode(t *testing.T) {
	env := newMixerTestEnv(t, nil)
	env.heartbeat(t, "mixer-a")
	base := "/api/v1/channels/" + env.plain.ID + "/token"
	if tok := mintChannelToken(t, env, base, map[string]any{"identity": "bob", "preferred_audio_mix_mode": "direct"}); tok.AudioMix.Reason != "client_override" {
		t.Fatalf("mint direct: %+v", tok.AudioMix)
	}
	for _, path := range []string{base + "/refresh", base} {
		tok := mintChannelToken(t, env, path, map[string]any{"identity": "bob"})
		if tok.AudioMix.Mode != "direct" || tok.AudioMix.Reason != "client_override" {
			t.Fatalf("%s without preferred mode must honor stored direct: %+v", path, tok.AudioMix)
		}
	}
	// A preference set via PUT is honored too, and an explicit request wins.
	carol := bearer(env.joinToken(t, "carol", env.plain.RoomName()))
	if rec := env.request(t, http.MethodPut, env.prefsPath(env.plain), map[string]any{"mode": "direct"}, carol); rec.Code != http.StatusOK {
		t.Fatalf("PUT: %d %s", rec.Code, rec.Body.String())
	}
	if tok := mintChannelToken(t, env, base+"/refresh", map[string]any{"identity": "carol"}); tok.AudioMix.Mode != "direct" {
		t.Fatalf("stored PUT mode ignored: %+v", tok.AudioMix)
	}
	if tok := mintChannelToken(t, env, base+"/refresh", map[string]any{"identity": "carol", "preferred_audio_mix_mode": "mixed"}); tok.AudioMix.Mode != "mixed" || tok.AudioMix.Reason != "default" {
		t.Fatalf("explicit mixed must win: %+v", tok.AudioMix)
	}
	if tok := mintChannelToken(t, env, base+"/refresh", map[string]any{"identity": "carol"}); tok.AudioMix.Mode != "mixed" {
		t.Fatalf("explicit mixed must now be stored: %+v", tok.AudioMix)
	}
	// Token, GET preferences, and assignments agree for bob.
	env.webhook("bob", env.plain.RoomName(), "participant_joined")
	rec := env.request(t, http.MethodGet, env.prefsPath(env.plain), nil, bearer(env.joinToken(t, "bob", env.plain.RoomName())))
	var got audioMixPreferencesResponse
	decodeMixerJSON(t, rec, &got)
	if got.Mode != "direct" {
		t.Fatalf("GET prefs = %+v", got)
	}
	// With only direct listener bob live, zero-idle-mixer skips the room.
	if resp := env.assignments(t, "worker_id=mixer-a"); len(resp.Assignments) != 0 {
		t.Fatalf("all-direct room must not be assigned: %+v", resp.Assignments)
	}
	// Once mixed listener carol joins, the room is assigned and lists bob as direct.
	env.webhook("carol", env.plain.RoomName(), "participant_joined")
	foundBob := false
	for _, l := range env.assignments(t, "worker_id=mixer-a").Assignments[0].Listeners {
		if l.Identity == "bob" {
			foundBob = true
			if l.Mode != "direct" {
				t.Fatalf("assignment mode = %+v", l)
			}
		}
	}
	if !foundBob {
		t.Fatal("bob must be listed in the owning mixer's assignment")
	}
}

func TestMixerRoomTokenAndAckRequireRoomOwnership(t *testing.T) {
	env := newMixerTestEnv(t, nil)
	env.heartbeat(t, "mixer-a")
	env.heartbeat(t, "mixer-b")
	room := env.plain.RoomName()
	owner := env.mgr.OwnerForRoom("default", room)
	other := "mixer-a"
	if owner == "mixer-a" {
		other = "mixer-b"
	}
	expectErrorCode(t, env.mixerCall(t, http.MethodPost, "/api/v1/internal/mixer/room-token", map[string]any{"worker_id": other, "channel_id": env.plain.ID}), http.StatusConflict, "room_not_owned")
	if rec := env.mixerCall(t, http.MethodPost, "/api/v1/internal/mixer/room-token", map[string]any{"worker_id": owner, "channel_id": env.plain.ID}); rec.Code != http.StatusOK {
		t.Fatalf("owner room-token: %d %s", rec.Code, rec.Body.String())
	}
	if _, err := env.mgr.Update(room, "alice", nil, map[string]audiomix.SpeakerPreference{}); err != nil {
		t.Fatalf("Update: %v", err)
	}
	ack := func(worker string) map[string]any {
		return map[string]any{"worker_id": worker, "room_name": room, "listener_identity": "alice", "applied_revision": 1}
	}
	expectErrorCode(t, env.mixerCall(t, http.MethodPost, "/api/v1/internal/mixer/ack", ack(other)), http.StatusConflict, "room_not_owned")
	if p := env.mgr.Get(room, "alice"); p.AppliedRevision != 0 {
		t.Fatalf("non-owner ack must not apply: %+v", p)
	}
	if rec := env.mixerCall(t, http.MethodPost, "/api/v1/internal/mixer/ack", ack(owner)); rec.Code != http.StatusOK {
		t.Fatalf("owner ack: %d %s", rec.Code, rec.Body.String())
	}
	expectErrorCode(t, env.mixerCall(t, http.MethodPost, "/api/v1/internal/mixer/ack", map[string]any{"worker_id": owner, "room_name": "mumbo-unknown-room", "listener_identity": "alice", "applied_revision": 0}), http.StatusNotFound, "channel_not_found")
}

func TestAudioMixDeleteWithoutStoredPreferencesIsNoop(t *testing.T) {
	env := newMixerTestEnv(t, nil)
	env.heartbeat(t, "mixer-a")
	gen := env.mgr.Generation()
	alice := bearer(env.joinToken(t, "alice", env.plain.RoomName()))
	rec := env.request(t, http.MethodDelete, env.prefsPath(env.plain), nil, alice)
	if rec.Code != http.StatusOK {
		t.Fatalf("DELETE: %d %s", rec.Code, rec.Body.String())
	}
	var got audioMixPreferencesResponse
	decodeMixerJSON(t, rec, &got)
	if got.Revision != 0 || got.SyncState != "applied" || len(env.mgr.ListRoom(env.plain.RoomName())) != 0 || env.mgr.Generation() != gen {
		t.Fatalf("DELETE on empty state must not allocate or wake: %+v gen=%d/%d", got, env.mgr.Generation(), gen)
	}
}

type evictionRoomManager struct {
	*aclSyncMockRoomManager
	mu      sync.Mutex
	evicted []string
}

func (m *evictionRoomManager) RemoveParticipant(_ context.Context, roomName, identity string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.evicted = append(m.evicted, roomName+":"+identity)
	return nil
}

func (m *evictionRoomManager) snapshot() []string {
	m.mu.Lock()
	defer m.mu.Unlock()
	return slices.Clone(m.evicted)
}

func TestChannelSwitchToE2EEEvictsMixer(t *testing.T) {
	store := channel.NewStore()
	ch, err := store.Create(channel.CreateRequest{Name: "Going Private"})
	if err != nil {
		t.Fatalf("create: %v", err)
	}
	rooms := &evictionRoomManager{aclSyncMockRoomManager: &aclSyncMockRoomManager{participants: map[string][]livekit.ParticipantSnapshot{}}}
	minter, err := livekit.NewMinter(testAPIKey, testAPISecret, time.Hour)
	if err != nil {
		t.Fatalf("minter: %v", err)
	}
	cfg := config.Config{ListenAddr: ":0", LiveKitURL: "ws://localhost:7880", LiveKitAPIKey: testAPIKey, LiveKitAPISecret: testAPISecret, TokenTTL: time.Hour, MixerEnabled: true, MixerSharedSecret: testMixerSecret}
	_ = NewHandlerWithOptions(cfg, store, minter, minter, nil, WithRoomManager(rooms))

	name := "Renamed"
	if _, err := store.Update(ch.ID, channel.UpdateRequest{Name: &name}); err != nil {
		t.Fatalf("rename: %v", err)
	}
	time.Sleep(50 * time.Millisecond)
	if len(rooms.snapshot()) != 0 {
		t.Fatalf("non-E2EE update must not evict: %v", rooms.snapshot())
	}
	enabled := true
	if _, err := store.Update(ch.ID, channel.UpdateRequest{E2EEEnabled: &enabled}); err != nil {
		t.Fatalf("enable e2ee: %v", err)
	}
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) && !slices.Contains(rooms.snapshot(), ch.RoomName()+":"+livekit.MixerIdentity) {
		time.Sleep(10 * time.Millisecond)
	}
	if got := rooms.snapshot(); len(got) != 1 || got[0] != ch.RoomName()+":"+livekit.MixerIdentity {
		t.Fatalf("mixer not evicted exactly once after E2EE switch: %v", got)
	}
	// Later updates of an already-E2EE channel must not evict again.
	renamed := "Still Private"
	if _, err := store.Update(ch.ID, channel.UpdateRequest{Name: &renamed}); err != nil {
		t.Fatalf("rename e2ee: %v", err)
	}
	time.Sleep(50 * time.Millisecond)
	if got := rooms.snapshot(); len(got) != 1 {
		t.Fatalf("already-E2EE update must not re-evict: %v", got)
	}
}

func TestAdminModerationRejectsMixerTarget(t *testing.T) {
	env := newMixerTestEnv(t, nil)
	admin := bearer(testMixerAdminBootstrp)
	room := env.plain.RoomName()
	for _, tc := range []struct {
		method, path string
		body         any
	}{
		{http.MethodPost, "/api/v1/admin/rooms/" + room + "/participants/mumbo-mixer/kick", map[string]any{"reason": "test"}},
		{http.MethodPost, "/api/v1/admin/rooms/" + room + "/participants/mumbo-mixer/mute", map[string]any{"muted": true}},
		{http.MethodPost, "/api/v1/admin/rooms/" + room + "/participants/mumbo-mixer/deafen", map[string]any{"deafened": true}},
		{http.MethodPost, "/api/v1/admin/rooms/" + room + "/participants/mumbo-mixer/subscriptions", map[string]any{"track_sids": []string{"TR_X"}, "subscribe": false}},
		{http.MethodPost, "/api/v1/admin/rooms/" + room + "/participants/mumbo-mixer/move", map[string]any{"target_channel_id": env.idle.ID}},
	} {
		expectErrorCode(t, env.request(t, tc.method, tc.path, tc.body, admin), http.StatusForbidden, "reserved_identity")
	}
}

func TestTokenDescriptorFallsBackWhenPreferenceStoreFull(t *testing.T) {
	env := newMixerTestEnvWithManager(t, nil, audiomix.Options{MaxPreferences: 1})
	env.heartbeat(t, "mixer-a")
	base := "/api/v1/channels/" + env.plain.ID + "/token"
	// Fill the only slot with a live listener so nothing can be evicted.
	mintChannelToken(t, env, base, map[string]any{"identity": "alice", "preferred_audio_mix_mode": "direct"})
	env.webhook("alice", env.plain.RoomName(), "participant_joined")
	tok := mintChannelToken(t, env, base, map[string]any{"identity": "bob", "preferred_audio_mix_mode": "direct"})
	if tok.AudioMix.Mode != "mixed" || tok.AudioMix.Reason != "default" {
		t.Fatalf("unstored direct request must report the mode the mixer will apply: %+v", tok.AudioMix)
	}
	if p := env.mgr.Get(env.plain.RoomName(), "alice"); p.Mode != "direct" {
		t.Fatalf("live listener must not be evicted: %+v", p)
	}
}
