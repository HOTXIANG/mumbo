package api

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/http"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/audiomix"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
)

var mixerInternalRoutes = []struct {
	method string
	path   string
	body   any
}{
	{http.MethodPost, "/api/v1/internal/mixer/heartbeat", map[string]any{"worker_id": "mixer-a"}},
	{http.MethodGet, "/api/v1/internal/mixer/assignments?worker_id=mixer-a", nil},
	{http.MethodPost, "/api/v1/internal/mixer/room-token", map[string]any{"worker_id": "mixer-a", "channel_id": "x"}},
	{http.MethodPost, "/api/v1/internal/mixer/ack", map[string]any{"worker_id": "mixer-a", "room_name": "mumbo-x", "listener_identity": "alice", "applied_revision": 0}},
}

func TestMixerInternalRoutesFailClosedWithoutSecret(t *testing.T) {
	env := newMixerTestEnv(t, func(c *config.Config) { c.MixerSharedSecret = "" })
	for _, rt := range mixerInternalRoutes {
		for _, auth := range []string{"", "Bearer ", "Bearer " + testMixerSecret} {
			rec := env.request(t, rt.method, rt.path, rt.body, map[string]string{"Authorization": auth})
			expectErrorCode(t, rec, http.StatusServiceUnavailable, "mixer_auth_not_configured")
			if rec.Header().Get("Cache-Control") != "no-store" {
				t.Fatalf("%s %s missing no-store", rt.method, rt.path)
			}
		}
	}
	if env.mgr.HealthyWorkerCount() != 0 {
		t.Fatal("no worker may register without a configured secret")
	}
}

func TestMixerInternalRoutesBearerAuth(t *testing.T) {
	env := newMixerTestEnv(t, nil)
	bad := []map[string]string{
		nil,
		{"Authorization": ""},
		{"Authorization": "Bearer"},
		{"Authorization": "Bearer "},
		{"Authorization": "Basic " + testMixerSecret},
		{"Authorization": testMixerSecret},
		{"Authorization": "Bearer " + testMixerSecret + "x"},
		{"Authorization": "Bearer " + testMixerSecret[:len(testMixerSecret)-1]},
		{"Authorization": "Bearer " + strings.ToUpper(testMixerSecret)},
	}
	for _, rt := range mixerInternalRoutes {
		for _, h := range bad {
			expectErrorCode(t, env.request(t, rt.method, rt.path, rt.body, h), http.StatusUnauthorized, "unauthorized")
		}
	}
	// Case-insensitive scheme is accepted.
	rec := env.request(t, http.MethodPost, "/api/v1/internal/mixer/heartbeat", map[string]any{"worker_id": "mixer-a"}, map[string]string{"Authorization": "bearer " + testMixerSecret})
	if rec.Code != http.StatusOK {
		t.Fatalf("lowercase bearer: %d %s", rec.Code, rec.Body.String())
	}

	disabled := newMixerTestEnv(t, func(c *config.Config) { c.MixerEnabled = false })
	for _, rt := range mixerInternalRoutes {
		expectErrorCode(t, disabled.mixerCall(t, rt.method, rt.path, rt.body), http.StatusServiceUnavailable, "mixer_disabled")
	}
}

func TestMixerHeartbeatValidation(t *testing.T) {
	env := newMixerTestEnv(t, nil)
	rooms := make([]string, audiomix.MaxActiveRoomsReported+1)
	for i := range rooms {
		rooms[i] = fmt.Sprintf("mumbo-r%d", i)
	}
	cases := []struct {
		body any
		code string
	}{
		{map[string]any{}, "invalid_request"},
		{map[string]any{"worker_id": "bad id"}, "invalid_request"},
		{map[string]any{"worker_id": strings.Repeat("w", 129)}, "invalid_request"},
		{map[string]any{"worker_id": "mixer-a", "capacity_rooms": -1}, "invalid_request"},
		{map[string]any{"worker_id": "mixer-a", "active_rooms": rooms}, "invalid_request"},
		{map[string]any{"worker_id": "mixer-a", "version": strings.Repeat("v", 65)}, "invalid_request"},
		{map[string]any{"worker_id": "mixer-a", "node_ids": []string{"eu-west"}}, "invalid_node"},
		{map[string]any{"worker_id": "mixer-a", "node_ids": []string{""}}, "invalid_node"},
		{map[string]any{"worker_id": "mixer-a", "address": "10.0.0.1"}, "invalid_request"},
	}
	for _, tc := range cases {
		expectErrorCode(t, env.mixerCall(t, http.MethodPost, "/api/v1/internal/mixer/heartbeat", tc.body), http.StatusBadRequest, tc.code)
	}
	resp := env.heartbeat(t, "mixer-a", "default", "default")
	if !resp.Accepted || resp.AssignedRooms == nil {
		t.Fatalf("heartbeat = %+v", resp)
	}
	if w, ok := env.mgr.HealthyWorker("mixer-a"); !ok || !slices.Equal(w.NodeIDs, []string{"default"}) || w.CapacityRooms != 64 || w.Version != "test" {
		t.Fatalf("worker = %+v ok=%v", w, ok)
	}
}

func (e *mixerTestEnv) assignments(t *testing.T, query string) mixerAssignmentsResponse {
	t.Helper()
	rec := e.mixerCall(t, http.MethodGet, "/api/v1/internal/mixer/assignments?"+query, nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("assignments %s: %d %s", query, rec.Code, rec.Body.String())
	}
	var resp mixerAssignmentsResponse
	decodeMixerJSON(t, rec, &resp)
	return resp
}

func TestMixerAssignmentsExcludeE2EEIdleAndMixer(t *testing.T) {
	env := newMixerTestEnv(t, nil)
	expectErrorCode(t, env.mixerCall(t, http.MethodGet, "/api/v1/internal/mixer/assignments?worker_id=mixer-a", nil), http.StatusConflict, "worker_not_registered")

	env.webhook("alice", env.plain.RoomName(), "participant_joined")
	env.webhook("carol", env.e2ee.RoomName(), "participant_joined")
	env.webhook(livekit.MixerIdentity, env.idle.RoomName(), "participant_joined")
	env.webhook(livekit.MixerIdentity, env.plain.RoomName(), "participant_joined")

	hb := env.heartbeat(t, "mixer-a")
	if !slices.Equal(hb.AssignedRooms, []string{env.plain.RoomName()}) {
		t.Fatalf("assigned_rooms = %v", hb.AssignedRooms)
	}

	// bob joins with an explicit direct preference recorded via the token endpoint.
	mintChannelToken(t, env, "/api/v1/channels/"+env.plain.ID+"/token", map[string]any{"identity": "bob", "preferred_audio_mix_mode": "direct"})
	env.webhook("bob", env.plain.RoomName(), "participant_joined")
	alice := bearer(env.joinToken(t, "alice", env.plain.RoomName()))
	if rec := env.request(t, http.MethodPut, env.prefsPath(env.plain), map[string]any{"speakers": map[string]any{"bob": map[string]any{"volume": 2.5, "split": true}}}, alice); rec.Code != http.StatusOK {
		t.Fatalf("PUT: %d %s", rec.Code, rec.Body.String())
	}

	resp := env.assignments(t, "worker_id=mixer-a&node_id=default")
	if resp.WorkerID != "mixer-a" || resp.Generation == 0 || len(resp.Assignments) != 1 {
		t.Fatalf("assignments = %+v", resp)
	}
	a := resp.Assignments[0]
	if a.ChannelID != env.plain.ID || a.RoomName != env.plain.RoomName() || a.NodeID != "default" || a.WSURL != "ws://localhost:7880" || a.PrioritySpeakers == nil {
		t.Fatalf("assignment = %+v", a)
	}
	if len(a.Listeners) != 2 || a.Listeners[0].Identity != "alice" || a.Listeners[1].Identity != "bob" {
		t.Fatalf("listeners = %+v", a.Listeners)
	}
	if a.Listeners[0].Mode != "mixed" || a.Listeners[0].Revision != env.mgr.Get(env.plain.RoomName(), "alice").Revision || a.Listeners[0].Revision <= a.Listeners[1].Revision || a.Listeners[0].Speakers["bob"] != (audiomix.SpeakerPreference{Volume: 2.5, Split: true}) {
		t.Fatalf("alice listener = %+v", a.Listeners[0])
	}
	if a.Listeners[1].Mode != "direct" || a.Listeners[1].Revision != 1 {
		t.Fatalf("bob listener = %+v", a.Listeners[1])
	}
	raw, _ := json.Marshal(resp)
	if strings.Contains(string(raw), env.e2ee.RoomName()) || strings.Contains(string(raw), env.idle.RoomName()) || strings.Contains(string(raw), `"identity":"mumbo-mixer"`) {
		t.Fatalf("assignments leaked excluded room or mixer: %s", raw)
	}

	expectErrorCode(t, env.mixerCall(t, http.MethodGet, "/api/v1/internal/mixer/assignments?worker_id=mixer-a&node_id=eu-west", nil), http.StatusBadRequest, "invalid_request")
	for _, q := range []string{"worker_id=", "worker_id=mixer-a&wait_ms=-1", "worker_id=mixer-a&wait_ms=25001", "worker_id=mixer-a&wait_ms=abc", "worker_id=mixer-a&since=-3"} {
		expectErrorCode(t, env.mixerCall(t, http.MethodGet, "/api/v1/internal/mixer/assignments?"+q, nil), http.StatusBadRequest, "invalid_request")
	}

	// Channel becomes E2EE => dropped from assignments immediately.
	enabled := true
	if _, err := env.store.Update(env.plain.ID, channel.UpdateRequest{E2EEEnabled: &enabled}); err != nil {
		t.Fatalf("update e2ee: %v", err)
	}
	if resp = env.assignments(t, "worker_id=mixer-a"); len(resp.Assignments) != 0 {
		t.Fatalf("E2EE channel must never be assigned: %+v", resp.Assignments)
	}

	// Heartbeat expiry => 409 worker_not_registered.
	env.clock.Advance(16 * time.Second)
	expectErrorCode(t, env.mixerCall(t, http.MethodGet, "/api/v1/internal/mixer/assignments?worker_id=mixer-a", nil), http.StatusConflict, "worker_not_registered")
}

func TestMixerAssignmentsLongPollWakeup(t *testing.T) {
	env := newMixerTestEnv(t, nil)
	env.webhook("alice", env.plain.RoomName(), "participant_joined")
	env.heartbeat(t, "mixer-a")
	gen := env.assignments(t, "worker_id=mixer-a").Generation

	// A stale since returns immediately.
	start := time.Now()
	if got := env.assignments(t, fmt.Sprintf("worker_id=mixer-a&wait_ms=20000&since=%d", gen-1)); got.Generation != gen {
		t.Fatalf("stale since generation = %d, want %d", got.Generation, gen)
	}
	if time.Since(start) > 5*time.Second {
		t.Fatal("stale since must not block")
	}

	// Without changes the poll times out and returns the same generation.
	if got := env.assignments(t, fmt.Sprintf("worker_id=mixer-a&wait_ms=50&since=%d", gen)); got.Generation != gen {
		t.Fatalf("timeout generation = %d, want %d", got.Generation, gen)
	}

	done := make(chan mixerAssignmentsResponse, 1)
	go func() {
		done <- env.assignments(t, fmt.Sprintf("worker_id=mixer-a&wait_ms=20000&since=%d", gen))
	}()
	time.Sleep(50 * time.Millisecond)
	alice := bearer(env.joinToken(t, "alice", env.plain.RoomName()))
	if rec := env.request(t, http.MethodPut, env.prefsPath(env.plain), map[string]any{"speakers": map[string]any{"bob": map[string]any{"muted": true}}}, alice); rec.Code != http.StatusOK {
		t.Fatalf("PUT: %d %s", rec.Code, rec.Body.String())
	}
	select {
	case got := <-done:
		if got.Generation <= gen || len(got.Assignments) != 1 || got.Assignments[0].Listeners[0].Revision == 0 {
			t.Fatalf("woken assignments = %+v", got)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("long-poll was not woken by preference change")
	}

	// DELETE also wakes the owning mixer.
	gen = env.mgr.Generation()
	go func() {
		done <- env.assignments(t, fmt.Sprintf("worker_id=mixer-a&wait_ms=20000&since=%d", gen))
	}()
	time.Sleep(50 * time.Millisecond)
	if rec := env.request(t, http.MethodDelete, env.prefsPath(env.plain), nil, alice); rec.Code != http.StatusOK {
		t.Fatalf("DELETE: %d", rec.Code)
	}
	select {
	case got := <-done:
		if got.Generation <= gen || got.Assignments[0].Listeners[0].Revision != env.mgr.Get(env.plain.RoomName(), "alice").Revision || len(got.Assignments[0].Listeners[0].Speakers) != 0 {
			t.Fatalf("woken after delete = %+v", got)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("long-poll was not woken by preference reset")
	}
}

func TestMixerRoomOwnershipIsExclusiveAcrossWorkers(t *testing.T) {
	env := newMixerTestEnv(t, nil)
	var rooms []string
	for i := 0; i < 24; i++ {
		ch, err := env.store.Create(channel.CreateRequest{Name: fmt.Sprintf("Room %02d", i)})
		if err != nil {
			t.Fatalf("create: %v", err)
		}
		env.webhook(fmt.Sprintf("user-%d", i), ch.RoomName(), "participant_joined")
		rooms = append(rooms, ch.RoomName())
	}
	env.heartbeat(t, "mixer-a")
	env.heartbeat(t, "mixer-b")
	env.heartbeat(t, "mixer-c")
	owned := map[string]string{}
	for _, w := range []string{"mixer-a", "mixer-b", "mixer-c"} {
		for _, a := range env.assignments(t, "worker_id="+w).Assignments {
			if prev, dup := owned[a.RoomName]; dup {
				t.Fatalf("room %s owned by both %s and %s", a.RoomName, prev, w)
			}
			owned[a.RoomName] = w
		}
	}
	for _, r := range rooms {
		if owned[r] == "" {
			t.Fatalf("room %s unowned", r)
		}
	}
	// Failover: when one worker expires, its rooms move to the survivors.
	env.clock.Advance(10 * time.Second)
	env.heartbeat(t, "mixer-a")
	env.heartbeat(t, "mixer-b")
	env.clock.Advance(6 * time.Second) // mixer-c now expired (16s), a/b healthy (6s)
	total := 0
	for _, w := range []string{"mixer-a", "mixer-b"} {
		total += len(env.assignments(t, "worker_id="+w).Assignments)
	}
	if total != len(rooms) {
		t.Fatalf("after failover survivors own %d rooms, want %d", total, len(rooms))
	}
}

func decodeJWTClaims(t *testing.T, token string) map[string]any {
	t.Helper()
	parts := strings.Split(token, ".")
	if len(parts) != 3 {
		t.Fatalf("not a JWT")
	}
	raw, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		t.Fatalf("decode payload: %v", err)
	}
	var claims map[string]any
	if err := json.Unmarshal(raw, &claims); err != nil {
		t.Fatalf("unmarshal claims: %v", err)
	}
	return claims
}

func TestMixerRoomTokenHiddenGrantAndGuards(t *testing.T) {
	env := newMixerTestEnv(t, nil)
	path := "/api/v1/internal/mixer/room-token"
	expectErrorCode(t, env.mixerCall(t, http.MethodPost, path, map[string]any{"worker_id": "mixer-a", "channel_id": env.plain.ID}), http.StatusConflict, "worker_not_registered")
	env.heartbeat(t, "mixer-a")

	rec := env.mixerCall(t, http.MethodPost, path, map[string]any{"worker_id": "mixer-a", "channel_id": env.plain.ID, "room_name": env.plain.RoomName()})
	if rec.Code != http.StatusOK {
		t.Fatalf("room-token: %d %s", rec.Code, rec.Body.String())
	}
	if rec.Header().Get("Cache-Control") != "no-store" {
		t.Fatal("room-token must be no-store")
	}
	var resp mixerRoomTokenResponse
	decodeMixerJSON(t, rec, &resp)
	if resp.Identity != "mumbo-mixer" || resp.RoomName != env.plain.RoomName() || resp.NodeID != "default" || resp.URL != "ws://localhost:7880" || resp.TokenTTLSeconds != 1800 || resp.Token == "" {
		t.Fatalf("room-token resp = %+v", resp)
	}
	if got := resp.ExpiresAt.Sub(resp.ServerTime); got != 30*time.Minute {
		t.Fatalf("token ttl = %v", got)
	}
	claims := decodeJWTClaims(t, resp.Token)
	video, _ := claims["video"].(map[string]any)
	if claims["sub"] != "mumbo-mixer" || video["room"] != env.plain.RoomName() || video["hidden"] != true ||
		video["canPublish"] != true || video["canSubscribe"] != true || video["canPublishData"] != false {
		t.Fatalf("claims = %+v", claims)
	}
	if srcs, _ := video["canPublishSources"].([]any); len(srcs) != 1 || srcs[0] != "microphone" {
		t.Fatalf("canPublishSources = %v", video["canPublishSources"])
	}
	// The mixer token never authenticates control-plane endpoints.
	expectErrorCode(t, env.request(t, http.MethodGet, "/api/v1/channels/"+env.plain.ID+"/read-cursor", nil, bearer(resp.Token)), http.StatusForbidden, "reserved_identity")
	expectErrorCode(t, env.request(t, http.MethodGet, "/api/v1/channels/"+env.plain.ID+"/read-cursors", nil, bearer(resp.Token)), http.StatusForbidden, "reserved_identity")

	expectErrorCode(t, env.mixerCall(t, http.MethodPost, path, map[string]any{"worker_id": "mixer-a", "channel_id": env.e2ee.ID}), http.StatusConflict, "e2ee_room_forbidden")
	expectErrorCode(t, env.mixerCall(t, http.MethodPost, path, map[string]any{"worker_id": "mixer-a", "channel_id": env.plain.ID, "room_name": env.plain.LiveRoomName()}), http.StatusBadRequest, "invalid_room")
	expectErrorCode(t, env.mixerCall(t, http.MethodPost, path, map[string]any{"worker_id": "mixer-a", "channel_id": env.plain.ID, "room_name": "mumbo-loopback-abc123"}), http.StatusBadRequest, "invalid_room")
	expectErrorCode(t, env.mixerCall(t, http.MethodPost, path, map[string]any{"worker_id": "mixer-a", "channel_id": env.plain.ID, "room_name": env.idle.RoomName()}), http.StatusBadRequest, "invalid_room")
	expectErrorCode(t, env.mixerCall(t, http.MethodPost, path, map[string]any{"worker_id": "mixer-a", "channel_id": "missing"}), http.StatusNotFound, "channel_not_found")
	expectErrorCode(t, env.mixerCall(t, http.MethodPost, path, map[string]any{"worker_id": "mixer-a"}), http.StatusBadRequest, "invalid_request")

	// A worker that does not serve the channel's ADR-0008 voice node is refused.
	if _, err := env.mgr.Heartbeat(audiomix.Worker{WorkerID: "mixer-eu", NodeIDs: []string{"eu-west"}}); err != nil {
		t.Fatalf("Heartbeat: %v", err)
	}
	expectErrorCode(t, env.mixerCall(t, http.MethodPost, path, map[string]any{"worker_id": "mixer-eu", "channel_id": env.plain.ID}), http.StatusConflict, "node_not_served")

	// Neither the shared secret nor the raw minted JWT appears in logs or event buffers.
	evRaw, _ := json.Marshal(env.events.List("", 0))
	for name, haystack := range map[string]string{"slog": env.logBuf.String(), "events": string(evRaw)} {
		for _, secret := range []string{testMixerSecret, resp.Token} {
			if strings.Contains(haystack, secret) {
				t.Fatalf("%s leaked secret material", name)
			}
		}
	}
	if !strings.Contains(string(evRaw), "mixer_room_token_issued") {
		t.Fatalf("expected non-sensitive mixer_room_token_issued event: %s", evRaw)
	}
}

func TestMixerAckMonotonicAndIdempotent(t *testing.T) {
	env := newMixerTestEnv(t, nil)
	path := "/api/v1/internal/mixer/ack"
	room := env.plain.RoomName()
	body := func(rev any) map[string]any {
		return map[string]any{"worker_id": "mixer-a", "room_name": room, "listener_identity": "alice", "applied_revision": rev}
	}
	expectErrorCode(t, env.mixerCall(t, http.MethodPost, path, body(0)), http.StatusConflict, "worker_not_registered")
	env.heartbeat(t, "mixer-a")
	expectErrorCode(t, env.mixerCall(t, http.MethodPost, path, body(1)), http.StatusBadRequest, "invalid_revision")
	for i := 0; i < 3; i++ {
		if _, err := env.mgr.Update(room, "alice", nil, map[string]audiomix.SpeakerPreference{"bob": {Volume: 1}}); err != nil {
			t.Fatalf("Update: %v", err)
		}
	}
	ack := func(rev any) mixerAckResponse {
		t.Helper()
		rec := env.mixerCall(t, http.MethodPost, path, body(rev))
		if rec.Code != http.StatusOK {
			t.Fatalf("ack %v: %d %s", rev, rec.Code, rec.Body.String())
		}
		var out mixerAckResponse
		decodeMixerJSON(t, rec, &out)
		return out
	}
	if got := ack(2); !got.Acknowledged || got.AppliedRevision != 2 || got.Revision != 3 {
		t.Fatalf("ack 2 = %+v", got)
	}
	if got := ack(2); got.AppliedRevision != 2 {
		t.Fatalf("idempotent ack = %+v", got)
	}
	if got := ack(1); got.AppliedRevision != 2 {
		t.Fatalf("stale ack must be ignored: %+v", got)
	}
	if got := ack(3); got.AppliedRevision != 3 {
		t.Fatalf("ack 3 = %+v", got)
	}
	expectErrorCode(t, env.mixerCall(t, http.MethodPost, path, body(4)), http.StatusBadRequest, "invalid_revision")
	for _, b := range []map[string]any{
		{"worker_id": "mixer-a", "room_name": room, "listener_identity": "alice"},
		{"worker_id": "mixer-a", "room_name": room, "listener_identity": "alice", "applied_revision": -1},
		{"worker_id": "mixer-a", "room_name": room, "listener_identity": "mumbo-mixer", "applied_revision": 0},
		{"worker_id": "mixer-a", "room_name": "mumbo-loopback-x", "listener_identity": "alice", "applied_revision": 0},
		{"worker_id": "mixer-a", "room_name": env.plain.LiveRoomName(), "listener_identity": "alice", "applied_revision": 0},
		{"worker_id": "mixer-a", "room_name": "", "listener_identity": "alice", "applied_revision": 0},
	} {
		expectErrorCode(t, env.mixerCall(t, http.MethodPost, path, b), http.StatusBadRequest, "invalid_request")
	}
}

func TestAdminConfigAndRedactionNeverExposeMixerSecret(t *testing.T) {
	env := newMixerTestEnv(t, nil)
	rec := env.request(t, http.MethodGet, "/api/v1/admin/config", nil, bearer(testMixerAdminBootstrp))
	if rec.Code != http.StatusOK {
		t.Fatalf("admin config: %d %s", rec.Code, rec.Body.String())
	}
	if strings.Contains(rec.Body.String(), testMixerSecret) || strings.Contains(rec.Body.String(), testMixerSecret[:12]) {
		t.Fatalf("admin config leaked mixer secret: %s", rec.Body.String())
	}
	var cfgResp adminConfigResponse
	decodeMixerJSON(t, rec, &cfgResp)
	if !cfgResp.MixerSharedSecret.Configured || !cfgResp.MixerSharedSecret.Redacted || cfgResp.MixerSharedSecret.Masked != "" {
		t.Fatalf("mixer_shared_secret = %+v", cfgResp.MixerSharedSecret)
	}
	if !cfgResp.MixerEnabled.Value || cfgResp.MixerHeartbeatTTLSeconds.Value != 15 || cfgResp.MixerTokenTTLSeconds.Value != 1800 {
		t.Fatalf("mixer config fields = %+v %+v %+v", cfgResp.MixerEnabled, cfgResp.MixerHeartbeatTTLSeconds, cfgResp.MixerTokenTTLSeconds)
	}

	for _, key := range []string{"mixer_shared_secret", "MUMBO_MIXER_SHARED_SECRET", "token", "Authorization"} {
		if !events.IsSensitiveKey(key) {
			t.Fatalf("IsSensitiveKey(%q) = false", key)
		}
	}
	redacted := events.RedactMap(map[string]any{"mixer_shared_secret": testMixerSecret, "token": "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJtdW1iby1taXhlciJ9.c2ln", "authorization": "Bearer " + testMixerSecret})
	raw, _ := json.Marshal(redacted)
	if strings.Contains(string(raw), testMixerSecret) || strings.Contains(string(raw), "eyJ") {
		t.Fatalf("redaction leaked: %s", raw)
	}
	if strings.Contains(env.logBuf.String(), testMixerSecret) {
		t.Fatal("slog leaked mixer secret")
	}
}

func TestMixerExcludedFromPresenceCapacityCountsAndSSE(t *testing.T) {
	env := newMixerTestEnv(t, func(c *config.Config) {
		c.StatusExposeCounts = true
		c.PublicStatsEnabled = true
	})
	_, _, sub := env.hub.subscribeWithReplay(0, 32, []string{PublicEventPresenceUpdated})
	defer sub.close()

	// Webhook path (signed LiveKit webhook) for the mixer is acknowledged but ignored.
	for _, ev := range []string{"participant_joined", "track_published"} {
		body := []byte(fmt.Sprintf(`{"event":%q,"room":{"name":%q},"participant":{"identity":"mumbo-mixer","name":"mumbo-mixer"},"track":{"type":"AUDIO","source":"MICROPHONE","name":"mumbo-mix:alice"}}`, ev, env.plain.RoomName()))
		if rec := postWebhook(t, env.h, body); rec.Code != http.StatusOK {
			t.Fatalf("webhook %s: %d %s", ev, rec.Code, rec.Body.String())
		}
	}
	env.webhook(" MUMBO-MIXER ", env.plain.RoomName(), "participant_joined")
	if env.tracker.RoomParticipantCount(env.plain.RoomName()) != 0 || env.tracker.HasParticipant(env.plain.RoomName(), livekit.MixerIdentity) {
		t.Fatal("mixer must not be tracked in presence")
	}
	select {
	case ev := <-sub.events:
		t.Fatalf("unexpected SSE event for mixer: %+v", ev)
	case <-time.After(50 * time.Millisecond):
	}

	// Periodic reconciliation never inserts the mixer.
	env.tracker.ReconcileRoom(env.plain.RoomName(), []livekit.ParticipantSnapshot{{Identity: livekit.MixerIdentity}, {Identity: "alice"}}, func(string) string { return env.plain.ID })
	rec := env.request(t, http.MethodGet, "/api/v1/presence", nil, nil)
	var pres presenceResponse
	decodeMixerJSON(t, rec, &pres)
	if len(pres.Participants) != 1 || pres.Participants[0].Identity != "alice" {
		t.Fatalf("presence = %+v", pres.Participants)
	}
	select {
	case ev := <-sub.events:
		if ev.Participants == nil {
			t.Fatalf("reconcile event without participants: %+v", ev)
		}
		for _, p := range *ev.Participants {
			if livekit.IsMixerIdentity(p.Identity) {
				t.Fatalf("SSE presence leaked mixer: %+v", ev)
			}
		}
	case <-time.After(2 * time.Second):
		t.Fatal("expected reconcile presence event for alice")
	}

	// Public status active_users excludes the mixer.
	rec = env.request(t, http.MethodGet, "/api/v1/status", nil, nil)
	var status publicStatusResponse
	decodeMixerJSON(t, rec, &status)
	if status.ActiveUsers == nil || *status.ActiveUsers != 1 {
		t.Fatalf("active_users = %v", status.ActiveUsers)
	}

	// max_users capacity ignores the mixer.
	capCh, err := env.store.Create(channel.CreateRequest{Name: "Tiny", MaxUsers: 1})
	if err != nil {
		t.Fatalf("create: %v", err)
	}
	env.tracker.ReconcileRoom(capCh.RoomName(), []livekit.ParticipantSnapshot{{Identity: livekit.MixerIdentity}}, func(string) string { return capCh.ID })
	mintChannelToken(t, env, "/api/v1/channels/"+capCh.ID+"/token", map[string]any{"identity": "dave"})
	env.webhook("dave", capCh.RoomName(), "participant_joined")
	expectErrorCode(t, env.request(t, http.MethodPost, "/api/v1/channels/"+capCh.ID+"/token", map[string]any{"identity": "erin"}, nil), http.StatusConflict, "channel_full")

	// The public move endpoint refuses to target the mixer.
	expectErrorCode(t, env.request(t, http.MethodPost, "/api/v1/channels/"+env.plain.ID+"/participants/mumbo-mixer/move", map[string]any{"target_channel_id": env.idle.ID}, bearer(env.joinToken(t, "alice", env.plain.RoomName()))), http.StatusForbidden, "reserved_identity")
}

func TestMixerAssignmentsCoexistenceZeroIdleAndLiveHotSwitch(t *testing.T) {
	env := newMixerTestEnv(t, nil)
	env.heartbeat(t, "mixer-a")

	// 1. Same-room coexistence: alice=mixed (with speakers["bob"].split=true) and bob=direct.
	mintChannelToken(t, env, "/api/v1/channels/"+env.plain.ID+"/token", map[string]any{"identity": "alice", "preferred_audio_mix_mode": "mixed"})
	mintChannelToken(t, env, "/api/v1/channels/"+env.plain.ID+"/token", map[string]any{"identity": "bob", "preferred_audio_mix_mode": "direct"})
	env.webhook("alice", env.plain.RoomName(), "participant_joined")
	env.webhook("bob", env.plain.RoomName(), "participant_joined")

	alice := bearer(env.joinToken(t, "alice", env.plain.RoomName()))
	putRec := env.request(t, http.MethodPut, env.prefsPath(env.plain), map[string]any{
		"speakers": map[string]any{"bob": map[string]any{"volume": 1.5, "split": true}},
	}, alice)
	if putRec.Code != http.StatusOK {
		t.Fatalf("alice split PUT: %d %s", putRec.Code, putRec.Body.String())
	}

	hb := env.heartbeat(t, "mixer-a")
	if !slices.Equal(hb.AssignedRooms, []string{env.plain.RoomName()}) {
		t.Fatalf("coexistence heartbeat assigned_rooms = %v, want [%s]", hb.AssignedRooms, env.plain.RoomName())
	}
	resp := env.assignments(t, "worker_id=mixer-a")
	if len(resp.Assignments) != 1 || resp.Assignments[0].RoomName != env.plain.RoomName() {
		t.Fatalf("coexistence assignments = %+v", resp.Assignments)
	}
	listeners := resp.Assignments[0].Listeners
	if len(listeners) != 2 || listeners[0].Identity != "alice" || listeners[1].Identity != "bob" {
		t.Fatalf("coexistence listeners = %+v", listeners)
	}
	if listeners[0].Mode != audiomix.ModeMixed || !listeners[0].Speakers["bob"].Split || listeners[0].Speakers["bob"].Volume != 1.5 {
		t.Fatalf("alice coexistence listener = %+v", listeners[0])
	}
	if listeners[1].Mode != audiomix.ModeDirect {
		t.Fatalf("bob coexistence listener = %+v", listeners[1])
	}

	// 2. Zero-idle-mixer drop: alice switches live to direct => 0 mixed listeners.
	putRec = env.request(t, http.MethodPut, env.prefsPath(env.plain), map[string]any{"mode": "direct"}, alice)
	if putRec.Code != http.StatusOK {
		t.Fatalf("alice direct PUT: %d %s", putRec.Code, putRec.Body.String())
	}
	var alicePrefs audioMixPreferencesResponse
	decodeMixerJSON(t, putRec, &alicePrefs)
	if alicePrefs.Mode != audiomix.ModeDirect || alicePrefs.Reason != audiomix.ReasonClientOverride || alicePrefs.SyncState != audiomix.SyncApplied || alicePrefs.AppliedRevision >= alicePrefs.Revision {
		t.Fatalf("alice live direct PUT = %+v", alicePrefs)
	}
	getRec := env.request(t, http.MethodGet, env.prefsPath(env.plain), nil, alice)
	if getRec.Code != http.StatusOK {
		t.Fatalf("alice GET: %d %s", getRec.Code, getRec.Body.String())
	}
	alicePrefs = audioMixPreferencesResponse{}
	decodeMixerJSON(t, getRec, &alicePrefs)
	if alicePrefs.SyncState != audiomix.SyncApplied {
		t.Fatalf("alice GET after all-direct drop = %+v", alicePrefs)
	}

	resp = env.assignments(t, "worker_id=mixer-a")
	if len(resp.Assignments) != 0 {
		t.Fatalf("all-direct room must be dropped from assignments: %+v", resp.Assignments)
	}
	hb = env.heartbeat(t, "mixer-a")
	if len(hb.AssignedRooms) != 0 {
		t.Fatalf("all-direct room must be dropped from heartbeat assigned_rooms: %v", hb.AssignedRooms)
	}

	// 3. Live wake & re-assign: alice switches back to mixed => long-poll wakes immediately.
	gen := resp.Generation
	done := make(chan mixerAssignmentsResponse, 1)
	go func() {
		done <- env.assignments(t, fmt.Sprintf("worker_id=mixer-a&wait_ms=20000&since=%d", gen))
	}()
	time.Sleep(50 * time.Millisecond)

	putRec = env.request(t, http.MethodPut, env.prefsPath(env.plain), map[string]any{"mode": "mixed"}, alice)
	if putRec.Code != http.StatusOK {
		t.Fatalf("alice mixed PUT: %d %s", putRec.Code, putRec.Body.String())
	}
	alicePrefs = audioMixPreferencesResponse{}
	decodeMixerJSON(t, putRec, &alicePrefs)
	if alicePrefs.Mode != audiomix.ModeMixed || alicePrefs.Reason != audiomix.ReasonDefault || alicePrefs.SyncState != audiomix.SyncPending {
		t.Fatalf("alice live mixed PUT = %+v", alicePrefs)
	}

	select {
	case woken := <-done:
		if woken.Generation <= gen || len(woken.Assignments) != 1 || woken.Assignments[0].RoomName != env.plain.RoomName() {
			t.Fatalf("woken assignments = %+v", woken)
		}
		got := woken.Assignments[0].Listeners
		if len(got) != 2 || got[0].Identity != "alice" || got[0].Mode != audiomix.ModeMixed || !got[0].Speakers["bob"].Split || got[1].Identity != "bob" || got[1].Mode != audiomix.ModeDirect {
			t.Fatalf("re-assigned listeners = %+v", got)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("long-poll was not woken when alice switched back to mixed")
	}

	hb = env.heartbeat(t, "mixer-a")
	if !slices.Equal(hb.AssignedRooms, []string{env.plain.RoomName()}) {
		t.Fatalf("re-assigned heartbeat assigned_rooms = %v, want [%s]", hb.AssignedRooms, env.plain.RoomName())
	}
}

func TestMixerAssignmentsZeroIdleWithoutPresence(t *testing.T) {
	cfg := config.Config{
		ListenAddr:        ":0",
		LiveKitURL:        "ws://localhost:7880",
		LiveKitAPIKey:     testAPIKey,
		LiveKitAPISecret:  testAPISecret,
		ServerName:        "Mumbo Mixer No Presence",
		ServerVersion:     "0.1.0",
		ProtocolVersion:   "1",
		TokenTTL:          time.Hour,
		ShutdownTimeout:   5 * time.Second,
		MixerEnabled:      true,
		MixerSharedSecret: testMixerSecret,
		MixerHeartbeatTTL: 15 * time.Second,
		MixerTokenTTL:     30 * time.Minute,
	}
	store := channel.NewStore()
	plain, err := store.Create(channel.CreateRequest{Name: "Plain Voice"})
	if err != nil {
		t.Fatalf("create plain: %v", err)
	}
	minter, err := livekit.NewMinter(testAPIKey, testAPISecret, time.Hour)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	mgr := audiomix.NewManager(audiomix.Options{HeartbeatTTL: cfg.EffectiveMixerHeartbeatTTL()})
	// Intentionally omit WithPresenceTracker so s.presence == nil.
	h := NewHandlerWithOptions(cfg, store, minter, minter, nil, WithAudioMixManager(mgr))
	env := &mixerTestEnv{h: h, cfg: cfg, store: store, mgr: mgr, minter: minter, plain: plain}

	// Only a direct listener has stored preferences => room must be skipped.
	if _, _, err := mgr.SetPreferredMode(plain.RoomName(), "bob", audiomix.ModeDirect); err != nil {
		t.Fatalf("SetPreferredMode bob: %v", err)
	}
	hb := env.heartbeat(t, "mixer-a")
	if len(hb.AssignedRooms) != 0 {
		t.Fatalf("no-presence all-direct heartbeat assigned_rooms = %v, want empty", hb.AssignedRooms)
	}
	if resp := env.assignments(t, "worker_id=mixer-a"); len(resp.Assignments) != 0 {
		t.Fatalf("no-presence all-direct assignments = %+v, want empty", resp.Assignments)
	}

	// Adding a mixed listener causes assignment with both listeners preserved.
	if _, err := mgr.Update(plain.RoomName(), "alice", nil, map[string]audiomix.SpeakerPreference{"bob": {Volume: 1.0, Split: true}}); err != nil {
		t.Fatalf("Update alice: %v", err)
	}
	hb = env.heartbeat(t, "mixer-a")
	if !slices.Equal(hb.AssignedRooms, []string{plain.RoomName()}) {
		t.Fatalf("no-presence coexistence heartbeat assigned_rooms = %v, want [%s]", hb.AssignedRooms, plain.RoomName())
	}
	resp := env.assignments(t, "worker_id=mixer-a")
	if len(resp.Assignments) != 1 || len(resp.Assignments[0].Listeners) != 2 ||
		resp.Assignments[0].Listeners[0].Identity != "alice" || resp.Assignments[0].Listeners[0].Mode != audiomix.ModeMixed ||
		resp.Assignments[0].Listeners[1].Identity != "bob" || resp.Assignments[0].Listeners[1].Mode != audiomix.ModeDirect {
		t.Fatalf("no-presence coexistence assignments = %+v", resp.Assignments)
	}

	// Switching alice to direct drops the room again on the s.presence == nil path.
	direct := audiomix.ModeDirect
	if _, err := mgr.Update(plain.RoomName(), "alice", &direct, nil); err != nil {
		t.Fatalf("Update alice direct: %v", err)
	}
	if resp := env.assignments(t, "worker_id=mixer-a"); len(resp.Assignments) != 0 {
		t.Fatalf("no-presence after all-direct drop assignments = %+v, want empty", resp.Assignments)
	}
	if hb := env.heartbeat(t, "mixer-a"); len(hb.AssignedRooms) != 0 {
		t.Fatalf("no-presence after all-direct drop heartbeat assigned_rooms = %v, want empty", hb.AssignedRooms)
	}
}

func TestHasMixedListener(t *testing.T) {
	if hasMixedListener(nil) || hasMixedListener([]mixerListenerAssignment{}) {
		t.Fatal("empty listeners must not have mixed listener")
	}
	if hasMixedListener([]mixerListenerAssignment{{Identity: "bob", Mode: audiomix.ModeDirect}}) {
		t.Fatal("all-direct listeners must return false")
	}
	if !hasMixedListener([]mixerListenerAssignment{{Identity: "bob", Mode: audiomix.ModeDirect}, {Identity: "alice", Mode: audiomix.ModeMixed}}) {
		t.Fatal("coexistence listeners must return true")
	}
}

func TestMixerManagerConcurrentHeartbeatsAndReads(t *testing.T) {
	env := newMixerTestEnv(t, nil)
	env.webhook("alice", env.plain.RoomName(), "participant_joined")
	var wg sync.WaitGroup
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			id := fmt.Sprintf("mixer-%d", i)
			for j := 0; j < 5; j++ {
				env.heartbeat(t, id)
				_ = env.assignments(t, "worker_id="+id)
				_ = env.serverInfo(t)
			}
		}(i)
	}
	wg.Wait()
	if env.mgr.HealthyWorkerCount() != 8 {
		t.Fatalf("healthy workers = %d", env.mgr.HealthyWorkerCount())
	}
}
