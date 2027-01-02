package api

import (
	"bytes"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/audiomix"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/presence"
)

const (
	testMixerSecret        = "mixer-shared-secret-for-offline-tests-0123456789"
	testMixerAdminBootstrp = "mixer-admin-bootstrap-token-value"
)

type mixerClock struct {
	mu sync.Mutex
	t  time.Time
}

func (c *mixerClock) Now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.t
}

func (c *mixerClock) Advance(d time.Duration) {
	c.mu.Lock()
	c.t = c.t.Add(d)
	c.mu.Unlock()
}

type mixerTestEnv struct {
	h       http.Handler
	cfg     config.Config
	store   *channel.Store
	tracker *presence.Tracker
	mgr     *audiomix.Manager
	minter  *livekit.Minter
	clock   *mixerClock
	events  *events.Log
	hub     *PublicEventHub
	logBuf  *lockedBuffer
	plain   channel.Channel
	e2ee    channel.Channel
	idle    channel.Channel
}

func newMixerTestEnv(t *testing.T, mutate func(*config.Config)) *mixerTestEnv {
	t.Helper()
	return newMixerTestEnvWithManager(t, mutate, audiomix.Options{})
}

func newMixerTestEnvWithManager(t *testing.T, mutate func(*config.Config), mgrOpts audiomix.Options) *mixerTestEnv {
	t.Helper()
	cfg := config.Config{
		ListenAddr:          ":0",
		LiveKitURL:          "ws://localhost:7880",
		LiveKitAPIKey:       testAPIKey,
		LiveKitAPISecret:    testAPISecret,
		ServerName:          "Mumbo Mixer Test",
		ServerVersion:       "0.1.0",
		ProtocolVersion:     "1",
		TokenTTL:            time.Hour,
		ShutdownTimeout:     5 * time.Second,
		AdminEnabled:        true,
		AdminBootstrapToken: testMixerAdminBootstrp,
		MixerEnabled:        true,
		MixerSharedSecret:   testMixerSecret,
		MixerHeartbeatTTL:   15 * time.Second,
		MixerTokenTTL:       30 * time.Minute,
	}
	if mutate != nil {
		mutate(&cfg)
	}
	store := channel.NewStore()
	plain, err := store.Create(channel.CreateRequest{Name: "Plain Voice"})
	if err != nil {
		t.Fatalf("create plain: %v", err)
	}
	e2ee, err := store.Create(channel.CreateRequest{Name: "Secret Voice", E2EEEnabled: true, E2EEMode: channel.E2EEModeSFrameSharedKey})
	if err != nil {
		t.Fatalf("create e2ee: %v", err)
	}
	idle, err := store.Create(channel.CreateRequest{Name: "Idle Voice"})
	if err != nil {
		t.Fatalf("create idle: %v", err)
	}
	minter, err := livekit.NewMinter(testAPIKey, testAPISecret, time.Hour)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	clock := &mixerClock{t: time.Date(2027, 1, 1, 12, 0, 0, 0, time.UTC)}
	mgrOpts.HeartbeatTTL = cfg.EffectiveMixerHeartbeatTTL()
	mgrOpts.Now = clock.Now
	mgr := audiomix.NewManager(mgrOpts)
	tracker := presence.NewTracker()
	evLog := events.NewLog(512)
	hub := NewPublicEventHub(128)
	logBuf := &lockedBuffer{}
	logger := slog.New(slog.NewJSONHandler(logBuf, &slog.HandlerOptions{Level: slog.LevelDebug}))
	h := NewHandlerWithOptions(cfg, store, minter, minter, logger,
		WithPresenceTracker(tracker),
		WithAudioMixManager(mgr),
		WithEventLog(evLog),
		WithPublicEventHub(hub),
	)
	return &mixerTestEnv{
		h: h, cfg: cfg, store: store, tracker: tracker, mgr: mgr, minter: minter, clock: clock,
		events: evLog, hub: hub, logBuf: logBuf, plain: plain, e2ee: e2ee, idle: idle,
	}
}

func (e *mixerTestEnv) request(t *testing.T, method, path string, body any, headers map[string]string) *httptest.ResponseRecorder {
	t.Helper()
	var reader *bytes.Reader
	switch b := body.(type) {
	case nil:
		reader = bytes.NewReader(nil)
	case string:
		reader = bytes.NewReader([]byte(b))
	default:
		raw, err := json.Marshal(b)
		if err != nil {
			t.Fatalf("marshal: %v", err)
		}
		reader = bytes.NewReader(raw)
	}
	req := httptest.NewRequest(method, path, reader)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	rec := httptest.NewRecorder()
	e.h.ServeHTTP(rec, req)
	return rec
}

func (e *mixerTestEnv) mixerCall(t *testing.T, method, path string, body any) *httptest.ResponseRecorder {
	t.Helper()
	return e.request(t, method, path, body, map[string]string{"Authorization": "Bearer " + testMixerSecret})
}

func (e *mixerTestEnv) heartbeat(t *testing.T, workerID string, nodeIDs ...string) mixerHeartbeatResponse {
	t.Helper()
	body := map[string]any{"worker_id": workerID, "version": "test", "capacity_rooms": 64}
	if len(nodeIDs) > 0 {
		body["node_ids"] = nodeIDs
	}
	rec := e.mixerCall(t, http.MethodPost, "/api/v1/internal/mixer/heartbeat", body)
	if rec.Code != http.StatusOK {
		t.Fatalf("heartbeat %s: %d %s", workerID, rec.Code, rec.Body.String())
	}
	var resp mixerHeartbeatResponse
	decodeMixerJSON(t, rec, &resp)
	return resp
}

func (e *mixerTestEnv) joinToken(t *testing.T, identity, room string) string {
	t.Helper()
	res, err := e.minter.MintJoinToken(livekit.TokenRequest{Identity: identity, RoomName: room})
	if err != nil {
		t.Fatalf("mint: %v", err)
	}
	return res.Token
}

func (e *mixerTestEnv) webhook(identity, room, event string) {
	e.tracker.HandleWebhookEvent(presence.WebhookEvent{
		Event:       event,
		Room:        presence.WebhookRoom{Name: room},
		Participant: presence.WebhookParticipant{Identity: identity, Name: identity},
	}, func(roomName string) string {
		if ch, ok := e.store.GetByRoomName(roomName); ok {
			return ch.ID
		}
		return ""
	})
}

func (e *mixerTestEnv) prefsPath(ch channel.Channel) string {
	return "/api/v1/channels/" + ch.ID + "/audio-mix/preferences"
}

func bearer(token string) map[string]string {
	return map[string]string{"Authorization": "Bearer " + token}
}

func decodeMixerJSON(t *testing.T, rec *httptest.ResponseRecorder, dst any) {
	t.Helper()
	if err := json.Unmarshal(rec.Body.Bytes(), dst); err != nil {
		t.Fatalf("decode %q: %v", rec.Body.String(), err)
	}
}

func expectErrorCode(t *testing.T, rec *httptest.ResponseRecorder, status int, code string) {
	t.Helper()
	if rec.Code != status {
		t.Fatalf("status = %d, want %d (%s)", rec.Code, status, rec.Body.String())
	}
	var env errorEnvelope
	decodeMixerJSON(t, rec, &env)
	if env.Error.Code != code {
		t.Fatalf("error.code = %q, want %q (%s)", env.Error.Code, code, rec.Body.String())
	}
}

// craftJoinJWT signs an HS256 LiveKit-shaped join JWT with arbitrary exp (for expiry tests).
func craftJoinJWT(t *testing.T, identity, room string, exp time.Time) string {
	t.Helper()
	enc := base64.RawURLEncoding
	header := enc.EncodeToString([]byte(`{"alg":"HS256","typ":"JWT"}`))
	payload, err := json.Marshal(map[string]any{
		"iss":   testAPIKey,
		"sub":   identity,
		"exp":   exp.Unix(),
		"nbf":   exp.Add(-2 * time.Hour).Unix(),
		"video": map[string]any{"room": room, "roomJoin": true},
	})
	if err != nil {
		t.Fatalf("marshal claims: %v", err)
	}
	body := header + "." + enc.EncodeToString(payload)
	mac := hmac.New(sha256.New, []byte(testAPISecret))
	_, _ = mac.Write([]byte(body))
	return body + "." + enc.EncodeToString(mac.Sum(nil))
}

func (e *mixerTestEnv) serverInfo(t *testing.T) serverInfoResponse {
	t.Helper()
	rec := e.request(t, http.MethodGet, "/api/v1/server", nil, nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("server info: %d %s", rec.Code, rec.Body.String())
	}
	var info serverInfoResponse
	decodeMixerJSON(t, rec, &info)
	if info.Capabilities == nil {
		t.Fatalf("server info missing capabilities: %s", rec.Body.String())
	}
	return info
}

func TestServerInfoAudioMixCapabilitiesTrackHeartbeatTTL(t *testing.T) {
	env := newMixerTestEnv(t, nil)
	info := env.serverInfo(t)
	if info.Capabilities.ServerAudioMix || info.Capabilities.DefaultDownlinkAudioMode != "direct" {
		t.Fatalf("no heartbeat: got %+v", info.Capabilities)
	}

	resp := env.heartbeat(t, "mixer-a")
	if !resp.Accepted || resp.HeartbeatTTLSeconds != 15 {
		t.Fatalf("heartbeat resp = %+v", resp)
	}
	info = env.serverInfo(t)
	if !info.Capabilities.ServerAudioMix || info.Capabilities.DefaultDownlinkAudioMode != "mixed" {
		t.Fatalf("healthy heartbeat: got %+v", info.Capabilities)
	}

	env.clock.Advance(15 * time.Second)
	if info = env.serverInfo(t); !info.Capabilities.ServerAudioMix {
		t.Fatalf("heartbeat at exactly TTL must still be healthy: %+v", info.Capabilities)
	}
	env.clock.Advance(time.Second)
	info = env.serverInfo(t)
	if info.Capabilities.ServerAudioMix || info.Capabilities.DefaultDownlinkAudioMode != "direct" {
		t.Fatalf("expired heartbeat must fall back to direct: %+v", info.Capabilities)
	}
}

func TestServerInfoAudioMixDisabledOrUnconfigured(t *testing.T) {
	for name, mutate := range map[string]func(*config.Config){
		"disabled":      func(c *config.Config) { c.MixerEnabled = false },
		"secret_unset":  func(c *config.Config) { c.MixerSharedSecret = "" },
		"secret_spaces": func(c *config.Config) { c.MixerSharedSecret = "   " },
	} {
		t.Run(name, func(t *testing.T) {
			env := newMixerTestEnv(t, mutate)
			// Inject a worker directly so only the config gates availability.
			if _, err := env.mgr.Heartbeat(audiomix.Worker{WorkerID: "mixer-a", NodeIDs: []string{"default"}}); err != nil {
				t.Fatalf("Heartbeat: %v", err)
			}
			info := env.serverInfo(t)
			if info.Capabilities.ServerAudioMix || info.Capabilities.DefaultDownlinkAudioMode != "direct" {
				t.Fatalf("%s: capabilities = %+v", name, info.Capabilities)
			}
			rec := env.request(t, http.MethodPost, "/api/v1/channels/"+env.plain.ID+"/token", map[string]any{"identity": "alice"}, nil)
			if rec.Code != http.StatusOK {
				t.Fatalf("token: %d %s", rec.Code, rec.Body.String())
			}
			var tok joinTokenResponse
			decodeMixerJSON(t, rec, &tok)
			if tok.AudioMix == nil || tok.AudioMix.Mode != "direct" || tok.AudioMix.Reason != "mixer_unavailable" {
				t.Fatalf("%s: audio_mix = %+v", name, tok.AudioMix)
			}
		})
	}
}

func mintChannelToken(t *testing.T, env *mixerTestEnv, path string, body map[string]any) joinTokenResponse {
	t.Helper()
	rec := env.request(t, http.MethodPost, path, body, nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("POST %s: %d %s", path, rec.Code, rec.Body.String())
	}
	var tok joinTokenResponse
	decodeMixerJSON(t, rec, &tok)
	if tok.AudioMix == nil {
		t.Fatalf("missing audio_mix: %s", rec.Body.String())
	}
	return tok
}

func TestTokenAudioMixPrecedenceAndValidation(t *testing.T) {
	env := newMixerTestEnv(t, nil)
	plainTok := "/api/v1/channels/" + env.plain.ID + "/token"
	plainRefresh := plainTok + "/refresh"
	e2eeTok := "/api/v1/channels/" + env.e2ee.ID + "/token"

	// No healthy mixer: direct / mixer_unavailable with full descriptor.
	tok := mintChannelToken(t, env, plainTok, map[string]any{"identity": "alice"})
	want := audioMixDescriptor{Mode: "direct", Reason: "mixer_unavailable", MixerIdentity: "mumbo-mixer", MixTrackName: "mumbo-mix:alice", SampleRateHz: 48000, Channels: 2}
	if *tok.AudioMix != want {
		t.Fatalf("audio_mix = %+v, want %+v", *tok.AudioMix, want)
	}

	env.heartbeat(t, "mixer-a")
	if tok = mintChannelToken(t, env, plainTok, map[string]any{"identity": "alice"}); tok.AudioMix.Mode != "mixed" || tok.AudioMix.Reason != "default" {
		t.Fatalf("default: %+v", tok.AudioMix)
	}
	if tok = mintChannelToken(t, env, plainTok, map[string]any{"identity": "alice", "preferred_audio_mix_mode": "mixed"}); tok.AudioMix.Mode != "mixed" || tok.AudioMix.Reason != "default" {
		t.Fatalf("explicit mixed: %+v", tok.AudioMix)
	}
	if tok = mintChannelToken(t, env, plainTok, map[string]any{"identity": "bob", "preferred_audio_mix_mode": "direct"}); tok.AudioMix.Mode != "direct" || tok.AudioMix.Reason != "client_override" {
		t.Fatalf("client override: %+v", tok.AudioMix)
	}
	if tok = mintChannelToken(t, env, plainRefresh, map[string]any{"identity": "bob", "preferred_audio_mix_mode": "direct"}); tok.AudioMix.Mode != "direct" || tok.AudioMix.Reason != "client_override" || tok.AudioMix.MixTrackName != "mumbo-mix:bob" {
		t.Fatalf("refresh client override: %+v", tok.AudioMix)
	}
	// The explicit direct preference is recorded for the mixer.
	if p := env.mgr.Get(env.plain.RoomName(), "bob"); p.Mode != "direct" || p.Revision != 1 {
		t.Fatalf("recorded preference = %+v", p)
	}

	// E2EE always fails closed to direct, even when mixed is requested.
	for _, path := range []string{e2eeTok, e2eeTok + "/refresh"} {
		if tok = mintChannelToken(t, env, path, map[string]any{"identity": "carol", "preferred_audio_mix_mode": "mixed"}); tok.AudioMix.Mode != "direct" || tok.AudioMix.Reason != "e2ee" {
			t.Fatalf("%s e2ee: %+v", path, tok.AudioMix)
		}
	}

	// Invalid mode => 400; reserved identity => 403 on both endpoints.
	for _, path := range []string{plainTok, plainRefresh} {
		expectErrorCode(t, env.request(t, http.MethodPost, path, map[string]any{"identity": "alice", "preferred_audio_mix_mode": "stereo"}, nil), http.StatusBadRequest, "invalid_audio_mix_mode")
		for _, id := range []string{"mumbo-mixer", " Mumbo-Mixer ", "MUMBO-MIXER"} {
			expectErrorCode(t, env.request(t, http.MethodPost, path, map[string]any{"identity": id}, nil), http.StatusForbidden, "reserved_identity")
		}
	}

	// TTL expiry falls back to mixer_unavailable.
	env.clock.Advance(16 * time.Second)
	if tok = mintChannelToken(t, env, plainTok, map[string]any{"identity": "alice"}); tok.AudioMix.Mode != "direct" || tok.AudioMix.Reason != "mixer_unavailable" {
		t.Fatalf("expired: %+v", tok.AudioMix)
	}
}

func TestAudioMixPreferencesAuthOwnership(t *testing.T) {
	env := newMixerTestEnv(t, nil)
	env.heartbeat(t, "mixer-a")
	path := env.prefsPath(env.plain)
	alice := env.joinToken(t, "alice", env.plain.RoomName())

	for _, method := range []string{http.MethodGet, http.MethodPut, http.MethodDelete} {
		var body any
		if method == http.MethodPut {
			body = map[string]any{}
		}
		expectErrorCode(t, env.request(t, method, path, body, nil), http.StatusUnauthorized, "unauthorized")
		expectErrorCode(t, env.request(t, method, path, body, bearer("not-a-jwt")), http.StatusUnauthorized, "unauthorized")
		expired := craftJoinJWT(t, "alice", env.plain.RoomName(), time.Now().Add(-time.Hour))
		expectErrorCode(t, env.request(t, method, path, body, bearer(expired)), http.StatusUnauthorized, "unauthorized")
		other := env.joinToken(t, "alice", env.idle.RoomName())
		expectErrorCode(t, env.request(t, method, path, body, bearer(other)), http.StatusForbidden, "forbidden")
		expectErrorCode(t, env.request(t, method, path+"?identity=bob", body, bearer(alice)), http.StatusForbidden, "identity_mismatch")
		expectErrorCode(t, env.request(t, method, path, body, map[string]string{"Authorization": "Bearer " + alice, "X-Mumbo-Identity": "bob"}), http.StatusForbidden, "identity_mismatch")
		mixerTok := env.joinToken(t, "mumbo-mixer", env.plain.RoomName())
		expectErrorCode(t, env.request(t, method, path, body, bearer(mixerTok)), http.StatusForbidden, "reserved_identity")
	}
	expectErrorCode(t, env.request(t, http.MethodPut, path, map[string]any{"identity": "bob"}, bearer(alice)), http.StatusForbidden, "identity_mismatch")
	expectErrorCode(t, env.request(t, http.MethodGet, "/api/v1/channels/missing/audio-mix/preferences", nil, bearer(alice)), http.StatusNotFound, "channel_not_found")

	// Matching identity claims are accepted; callers only ever see their own state.
	rec := env.request(t, http.MethodGet, path+"?identity=alice", nil, bearer(alice))
	if rec.Code != http.StatusOK {
		t.Fatalf("GET own: %d %s", rec.Code, rec.Body.String())
	}
	var got audioMixPreferencesResponse
	decodeMixerJSON(t, rec, &got)
	if got.ListenerIdentity != "alice" || got.Mode != "mixed" || got.Reason != "default" || got.SyncState != "applied" ||
		got.Revision != 0 || got.MixTrackName != "mumbo-mix:alice" || got.SampleRateHz != 48000 || got.Channels != 2 ||
		got.MixerIdentity != "mumbo-mixer" || got.Speakers == nil || got.UpdatedAt != nil || got.RoomName != env.plain.RoomName() {
		t.Fatalf("GET defaults = %+v", got)
	}
	if rec.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("missing no-store")
	}
}

func TestAudioMixPreferencesValidation(t *testing.T) {
	env := newMixerTestEnv(t, nil)
	env.heartbeat(t, "mixer-a")
	path := env.prefsPath(env.plain)
	alice := bearer(env.joinToken(t, "alice", env.plain.RoomName()))

	tooMany := map[string]any{}
	for i := 0; i <= audiomix.MaxSpeakers; i++ {
		tooMany[fmt.Sprintf("speaker-%03d", i)] = map[string]any{"volume": 1.0}
	}
	cases := []struct {
		name string
		body any
		code string
	}{
		{"volume_high", map[string]any{"speakers": map[string]any{"bob": map[string]any{"volume": 3.01}}}, "invalid_audio_mix_preference"},
		{"volume_negative", map[string]any{"speakers": map[string]any{"bob": map[string]any{"volume": -0.1}}}, "invalid_audio_mix_preference"},
		{"too_many", map[string]any{"speakers": tooMany}, "invalid_audio_mix_preference"},
		{"empty_key", map[string]any{"speakers": map[string]any{"": map[string]any{"volume": 1}}}, "invalid_audio_mix_preference"},
		{"padded_key", map[string]any{"speakers": map[string]any{" bob": map[string]any{"volume": 1}}}, "invalid_audio_mix_preference"},
		{"long_key", map[string]any{"speakers": map[string]any{strings.Repeat("b", 129): map[string]any{"volume": 1}}}, "invalid_audio_mix_preference"},
		{"control_key", map[string]any{"speakers": map[string]any{"bo\u0007b": map[string]any{"volume": 1}}}, "invalid_audio_mix_preference"},
		{"mixer_key", map[string]any{"speakers": map[string]any{"mumbo-mixer": map[string]any{"volume": 1}}}, "invalid_audio_mix_preference"},
		{"bad_mode", map[string]any{"mode": "stereo"}, "invalid_audio_mix_mode"},
		{"empty_mode", map[string]any{"mode": ""}, "invalid_audio_mix_mode"},
		{"unknown_field", `{"volume":1}`, "invalid_request"},
		{"nan_literal", `{"speakers":{"bob":{"volume":NaN}}}`, "invalid_request"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			expectErrorCode(t, env.request(t, http.MethodPut, path, tc.body, alice), http.StatusBadRequest, tc.code)
		})
	}
	// Boundaries are inclusive and 128 speakers are allowed.
	exact := map[string]any{}
	for i := 0; i < audiomix.MaxSpeakers; i++ {
		exact[fmt.Sprintf("speaker-%03d", i)] = map[string]any{"volume": 3.0}
	}
	exact["speaker-000"] = map[string]any{"volume": 0.0}
	rec := env.request(t, http.MethodPut, path, map[string]any{"speakers": exact}, alice)
	if rec.Code != http.StatusOK {
		t.Fatalf("boundary PUT: %d %s", rec.Code, rec.Body.String())
	}
	if p := env.mgr.Get(env.plain.RoomName(), "alice"); p.Revision != 1 || len(p.Speakers) != audiomix.MaxSpeakers {
		t.Fatalf("rejected requests must not bump revision: rev=%d speakers=%d", p.Revision, len(p.Speakers))
	}
	rec = env.request(t, http.MethodPut, path, map[string]any{"speakers": map[string]any{strings.Repeat("x", 128): map[string]any{}}}, alice)
	if rec.Code != http.StatusOK {
		t.Fatalf("128-byte key PUT: %d %s", rec.Code, rec.Body.String())
	}
	if p := env.mgr.Get(env.plain.RoomName(), "alice"); p.Revision != 2 || len(p.Speakers) != 1 {
		t.Fatalf("speakers map must be replaced: rev=%d speakers=%d", p.Revision, len(p.Speakers))
	}
}

func TestAudioMixPreferencesRevisionSyncAndDelete(t *testing.T) {
	env := newMixerTestEnv(t, nil)
	env.heartbeat(t, "mixer-a")
	path := env.prefsPath(env.plain)
	alice := bearer(env.joinToken(t, "alice", env.plain.RoomName()))

	put := func(body any) audioMixPreferencesResponse {
		t.Helper()
		rec := env.request(t, http.MethodPut, path, body, alice)
		if rec.Code != http.StatusOK {
			t.Fatalf("PUT: %d %s", rec.Code, rec.Body.String())
		}
		var out audioMixPreferencesResponse
		decodeMixerJSON(t, rec, &out)
		return out
	}

	got := put(map[string]any{"speakers": map[string]any{"bob": map[string]any{"volume": 0.5, "muted": true}, "carol": map[string]any{"split": true}}})
	if got.Revision != 1 || got.AppliedRevision != 0 || got.SyncState != "pending" || got.UpdatedAt == nil {
		t.Fatalf("first PUT = %+v", got)
	}
	if got.Speakers["bob"] != (audiomix.SpeakerPreference{Volume: 0.5, Muted: true}) || got.Speakers["carol"] != (audiomix.SpeakerPreference{Volume: 1.0, Split: true}) {
		t.Fatalf("speakers = %+v", got.Speakers)
	}
	// Omitted speakers leave the map unchanged; mode is stored as preferred_mode.
	// Live PUT { mode: "direct" } (client_override) converges immediately to
	// sync_state: "applied" even before any mixer /ack.
	got = put(map[string]any{"mode": "direct"})
	if got.Revision != 2 || got.AppliedRevision != 0 || got.Mode != "direct" || got.Reason != "client_override" || got.PreferredMode != "direct" || got.SyncState != "applied" || len(got.Speakers) != 2 {
		t.Fatalf("mode PUT = %+v", got)
	}
	rec := env.request(t, http.MethodGet, path, nil, alice)
	if rec.Code != http.StatusOK {
		t.Fatalf("GET after direct PUT: %d %s", rec.Code, rec.Body.String())
	}
	got = audioMixPreferencesResponse{}
	decodeMixerJSON(t, rec, &got)
	if got.Mode != "direct" || got.Reason != "client_override" || got.AppliedRevision != 0 || got.SyncState != "applied" {
		t.Fatalf("GET after direct PUT = %+v", got)
	}

	// Switching back live to mixed restores revision/ack tracking (pending until acked).
	got = put(map[string]any{"mode": "mixed"})
	if got.Revision != 3 || got.AppliedRevision != 0 || got.Mode != "mixed" || got.Reason != "default" || got.PreferredMode != "mixed" || got.SyncState != "pending" || len(got.Speakers) != 2 {
		t.Fatalf("mode PUT mixed = %+v", got)
	}

	ack := env.mixerCall(t, http.MethodPost, "/api/v1/internal/mixer/ack", map[string]any{"worker_id": "mixer-a", "room_name": env.plain.RoomName(), "listener_identity": "alice", "applied_revision": 3})
	if ack.Code != http.StatusOK {
		t.Fatalf("ack: %d %s", ack.Code, ack.Body.String())
	}
	rec = env.request(t, http.MethodGet, path, nil, alice)
	got = audioMixPreferencesResponse{}
	decodeMixerJSON(t, rec, &got)
	if got.AppliedRevision != 3 || got.SyncState != "applied" {
		t.Fatalf("after ack = %+v", got)
	}

	// DELETE resets to defaults but keeps the revision monotonic.
	rec = env.request(t, http.MethodDelete, path, nil, alice)
	if rec.Code != http.StatusOK {
		t.Fatalf("DELETE: %d %s", rec.Code, rec.Body.String())
	}
	got = audioMixPreferencesResponse{}
	decodeMixerJSON(t, rec, &got)
	if got.Revision != 4 || got.AppliedRevision != 3 || got.SyncState != "pending" || len(got.Speakers) != 0 || got.PreferredMode != "" || got.Mode != "mixed" {
		t.Fatalf("after DELETE = %+v", got)
	}

	// Heartbeat expiry => unavailable.
	env.clock.Advance(20 * time.Second)
	rec = env.request(t, http.MethodGet, path, nil, alice)
	got = audioMixPreferencesResponse{}
	decodeMixerJSON(t, rec, &got)
	if got.Mode != "direct" || got.Reason != "mixer_unavailable" || got.SyncState != "unavailable" {
		t.Fatalf("expired = %+v", got)
	}
}

func TestAudioMixPreferencesE2EEFailClosed(t *testing.T) {
	env := newMixerTestEnv(t, nil)
	env.heartbeat(t, "mixer-a")
	path := env.prefsPath(env.e2ee)
	tok := bearer(env.joinToken(t, "alice", env.e2ee.RoomName()))

	expectErrorCode(t, env.request(t, http.MethodPut, path, map[string]any{"mode": "mixed"}, tok), http.StatusConflict, "e2ee_mix_forbidden")
	rec := env.request(t, http.MethodPut, path, map[string]any{"mode": "direct", "speakers": map[string]any{"bob": map[string]any{"volume": 2}}}, tok)
	if rec.Code != http.StatusOK {
		t.Fatalf("e2ee direct PUT: %d %s", rec.Code, rec.Body.String())
	}
	var got audioMixPreferencesResponse
	decodeMixerJSON(t, rec, &got)
	if got.Mode != "direct" || got.Reason != "e2ee" || got.SyncState != "unavailable" || got.Revision != 1 {
		t.Fatalf("e2ee PUT = %+v", got)
	}
	rec = env.request(t, http.MethodGet, path, nil, tok)
	got = audioMixPreferencesResponse{}
	decodeMixerJSON(t, rec, &got)
	if got.Mode != "direct" || got.Reason != "e2ee" {
		t.Fatalf("e2ee GET = %+v", got)
	}
}

func TestAudioMixPreferencesConcurrentRevisionAndAck(t *testing.T) {
	env := newMixerTestEnv(t, nil)
	env.heartbeat(t, "mixer-a")
	path := env.prefsPath(env.plain)
	alice := bearer(env.joinToken(t, "alice", env.plain.RoomName()))
	const writers = 16
	const perWriter = 10

	var wg sync.WaitGroup
	for i := 0; i < writers; i++ {
		wg.Add(2)
		go func(i int) {
			defer wg.Done()
			for j := 0; j < perWriter; j++ {
				rec := env.request(t, http.MethodPut, path, map[string]any{"speakers": map[string]any{"bob": map[string]any{"volume": float64(i%3) + 0.5}}}, alice)
				if rec.Code != http.StatusOK {
					t.Errorf("PUT: %d %s", rec.Code, rec.Body.String())
				}
			}
		}(i)
		go func() {
			defer wg.Done()
			for j := 0; j < perWriter; j++ {
				cur := env.mgr.Get(env.plain.RoomName(), "alice").Revision
				rec := env.mixerCall(t, http.MethodPost, "/api/v1/internal/mixer/ack", map[string]any{"worker_id": "mixer-a", "room_name": env.plain.RoomName(), "listener_identity": "alice", "applied_revision": cur})
				if rec.Code != http.StatusOK {
					t.Errorf("ack: %d %s", rec.Code, rec.Body.String())
				}
			}
		}()
	}
	wg.Wait()
	p := env.mgr.Get(env.plain.RoomName(), "alice")
	if p.Revision != writers*perWriter {
		t.Fatalf("revision = %d, want %d", p.Revision, writers*perWriter)
	}
	if p.AppliedRevision > p.Revision {
		t.Fatalf("applied %d > revision %d", p.AppliedRevision, p.Revision)
	}
}
