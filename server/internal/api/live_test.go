package api

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/acl"
	"github.com/mumbo-org/mumbo/server/internal/audit"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/policy"
)

type fakeSecretIngressManager struct {
	mu           sync.Mutex
	seq          int
	streamKey    string
	internalURL  string
	createCalls  int
	lastCreate   livekit.CreateIngressRequest
	deleteCalls  int
	deletedIDs   []string
	createErr    error
	deleteErr    error
	byID         map[string]livekit.IngressSnapshot
	allowSecrets bool
}

func newFakeSecretIngressManager() *fakeSecretIngressManager {
	return &fakeSecretIngressManager{
		streamKey:    "sk-whip-super-secret-one-time-9876",
		internalURL:  "http://internal-ingress.svc:8080/w",
		byID:         make(map[string]livekit.IngressSnapshot),
		allowSecrets: true,
	}
}

func (f *fakeSecretIngressManager) CreateIngress(_ context.Context, req livekit.CreateIngressRequest) (*livekit.IngressSnapshot, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.createCalls++
	f.lastCreate = req
	if f.createErr != nil {
		return nil, f.createErr
	}
	f.seq++
	id := fmt.Sprintf("IN_whip_%d", f.seq)
	snap := livekit.IngressSnapshot{
		IngressID:           id,
		Name:                req.Name,
		InputType:           "WHIP_INPUT",
		URL:                 f.internalURL,
		RoomName:            req.RoomName,
		ParticipantIdentity: req.ParticipantIdentity,
		ParticipantName:     req.ParticipantName,
		Enabled:             true,
		HasStreamKey:        f.streamKey != "",
		Status:              "ENDPOINT_INACTIVE",
	}
	f.byID[id] = snap
	return &snap, nil
}

func (f *fakeSecretIngressManager) CreateIngressWithSecret(ctx context.Context, req livekit.CreateIngressRequest) (*livekit.IngressCreationResult, error) {
	snap, err := f.CreateIngress(ctx, req)
	if err != nil {
		return nil, err
	}
	return &livekit.IngressCreationResult{
		IngressSnapshot: *snap,
		StreamKey:       f.streamKey,
	}, nil
}

func (f *fakeSecretIngressManager) ListIngress(_ context.Context, roomName string) ([]livekit.IngressSnapshot, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	out := make([]livekit.IngressSnapshot, 0, len(f.byID))
	for _, snap := range f.byID {
		if roomName == "" || snap.RoomName == roomName {
			out = append(out, snap)
		}
	}
	return out, nil
}

func (f *fakeSecretIngressManager) DeleteIngress(_ context.Context, ingressID string) (*livekit.IngressSnapshot, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.deleteCalls++
	f.deletedIDs = append(f.deletedIDs, ingressID)
	if f.deleteErr != nil {
		return nil, f.deleteErr
	}
	snap, ok := f.byID[ingressID]
	if !ok {
		return nil, livekit.ErrIngressNotFound
	}
	delete(f.byID, ingressID)
	return &snap, nil
}

type fakeRedactedOnlyIngress struct {
	fakeIngressManager
}

type liveTestEnv struct {
	handler     http.Handler
	store       *channel.Store
	aclStore    acl.Store
	policyStore policy.Store
	minter      *livekit.Minter
	ingress     *fakeSecretIngressManager
	eventLog    *events.Log
	auditStore  audit.Store
	logBuf      *bytes.Buffer
	plainCh     channel.Channel
	otherCh     channel.Channel
	e2eeCh      channel.Channel
	lockedCh    channel.Channel
}

func newLiveTestEnv(t *testing.T, publicWHIPURL string, maxStreams int, idleTTL time.Duration) *liveTestEnv {
	t.Helper()
	store := channel.NewStore()
	plainCh, err := store.Create(channel.CreateRequest{Name: "Stage", AllowScreenShare: true})
	if err != nil {
		t.Fatalf("create plain channel: %v", err)
	}
	otherCh, err := store.Create(channel.CreateRequest{Name: "Lounge", AllowScreenShare: true})
	if err != nil {
		t.Fatalf("create other channel: %v", err)
	}
	e2eeCh, err := store.Create(channel.CreateRequest{Name: "Vault", AllowScreenShare: true, E2EEEnabled: true})
	if err != nil {
		t.Fatalf("create e2ee channel: %v", err)
	}
	lockedCh, err := store.Create(channel.CreateRequest{Name: "VIP", AllowScreenShare: true, Password: "correct-horse-battery"})
	if err != nil {
		t.Fatalf("create locked channel: %v", err)
	}
	minter, err := livekit.NewMinter("devkey", "secret-for-live-tests-12345678", time.Hour)
	if err != nil {
		t.Fatalf("new minter: %v", err)
	}
	ingress := newFakeSecretIngressManager()
	eventLog := events.NewLog(64)
	auditStore := audit.NewMemoryStore()
	aclStore := acl.NewMemoryStore()
	policyStore := policy.NewMemoryStore()
	var logBuf bytes.Buffer
	logger := slog.New(slog.NewTextHandler(&logBuf, nil))

	cfg := config.Config{
		LiveKitURL:               "ws://127.0.0.1:7880",
		AdminEnabled:             true,
		AdminBootstrapToken:      "test-admin-token-live",
		IngressPublicWHIPURL:     publicWHIPURL,
		LiveMaxConcurrentStreams: maxStreams,
		LiveWHIPIdleTTL:          idleTTL,
	}
	handler := NewHandlerWithOptions(
		cfg,
		store,
		minter,
		minter,
		logger,
		WithIngressManager(ingress),
		WithACLStore(aclStore),
		WithPolicyStore(policyStore),
		WithEventLog(eventLog),
		WithAuditStore(auditStore),
	)
	return &liveTestEnv{
		handler:     handler,
		store:       store,
		aclStore:    aclStore,
		policyStore: policyStore,
		minter:      minter,
		ingress:     ingress,
		eventLog:    eventLog,
		auditStore:  auditStore,
		logBuf:      &logBuf,
		plainCh:     plainCh,
		otherCh:     otherCh,
		e2eeCh:      e2eeCh,
		lockedCh:    lockedCh,
	}
}

func (e *liveTestEnv) mintToken(t *testing.T, identity, roomName string) string {
	t.Helper()
	res, err := e.minter.MintJoinToken(livekit.TokenRequest{
		Identity: identity,
		RoomName: roomName,
	})
	if err != nil {
		t.Fatalf("mint token for %s/%s: %v", identity, roomName, err)
	}
	return res.Token
}

func TestChannelWHIPLifecycleAndRedaction(t *testing.T) {
	const publicWHIP = "https://live.example.com/whip"
	env := newLiveTestEnv(t, publicWHIP, 2, 30*time.Minute)

	aliceTok := env.mintToken(t, "alice", env.plainCh.RoomName())
	bobTok := env.mintToken(t, "bob", env.plainCh.RoomName())
	modTok := env.mintToken(t, "usr_mod", env.plainCh.RoomName())
	otherRoomTok := env.mintToken(t, "alice", env.otherCh.RoomName())

	// Grant mod write_acl on plainCh.
	if _, err := env.aclStore.Put(context.Background(), acl.PutInput{
		ChannelID:        env.plainCh.ID,
		InheritParentACL: true,
		Rules: []acl.Rule{
			{TargetType: acl.TargetIdentity, Target: "usr_mod", Allow: []acl.Permission{acl.PermWriteACL}},
		},
	}); err != nil {
		t.Fatalf("put acl: %v", err)
	}

	// GET /live on empty channel returns non-nil empty array + no-store.
	getReq := httptest.NewRequest(http.MethodGet, "/api/v1/channels/"+env.plainCh.ID+"/live", nil)
	getRec := httptest.NewRecorder()
	env.handler.ServeHTTP(getRec, getReq)
	if getRec.Code != http.StatusOK {
		t.Fatalf("GET /live empty: got %d (%s)", getRec.Code, getRec.Body.String())
	}
	if getRec.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("expected Cache-Control: no-store on GET /live, got %q", getRec.Header().Get("Cache-Control"))
	}
	var emptyLive channelLiveResponse
	if err := json.Unmarshal(getRec.Body.Bytes(), &emptyLive); err != nil {
		t.Fatalf("decode GET /live: %v", err)
	}
	if !emptyLive.WHIPAvailable || emptyLive.MaxConcurrentStreams != 2 || emptyLive.ActiveCount != 0 || emptyLive.Streams == nil {
		t.Fatalf("unexpected empty live response: %+v", emptyLive)
	}

	// POST /live/whip with bypass preset (default) returns 201 + no-store + public WHIP URL + one-time stream_key.
	req := httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+env.plainCh.ID+"/live/whip", strings.NewReader(`{"title":"Friday Stream"}`))
	req.Header.Set("Authorization", "Bearer "+aliceTok)
	rec := httptest.NewRecorder()
	env.handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusCreated {
		t.Fatalf("POST /live/whip: got %d (%s)", rec.Code, rec.Body.String())
	}
	if rec.Header().Get("Cache-Control") != "no-store" || rec.Header().Get("X-Content-Type-Options") != "nosniff" {
		t.Fatalf("missing security headers on 201 WHIP create: %+v", rec.Header())
	}
	var created1 createWHIPResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &created1); err != nil {
		t.Fatalf("decode 201 WHIP response: %v", err)
	}
	if created1.StreamKey != env.ingress.streamKey || !created1.HasStreamKey {
		t.Fatalf("expected one-time stream_key in 201 response, got %+v", created1)
	}
	if created1.WHIPURL != publicWHIP || strings.Contains(rec.Body.String(), env.ingress.internalURL) {
		t.Fatalf("expected public WHIP URL override without leaking internal URL, got %q", created1.WHIPURL)
	}
	if created1.Preset != livekit.WHIPPresetBypass || created1.EnableTranscoding || created1.IdleExpiresAt == nil {
		t.Fatalf("unexpected preset/transcode/ttl fields: %+v", created1)
	}
	if env.ingress.lastCreate.Video != nil || env.ingress.lastCreate.EnableTranscoding == nil || *env.ingress.lastCreate.EnableTranscoding {
		t.Fatalf("expected bypass create request with Video=nil and enable_transcoding=false, got %+v", env.ingress.lastCreate)
	}

	// Second stream with 1080p60 preset succeeds and hits the limit of 2.
	req2 := httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+env.plainCh.ID+"/live/whip", strings.NewReader(`{"title":"Second Cam","preset":"1080p60"}`))
	req2.Header.Set("Authorization", "Bearer "+bobTok)
	rec2 := httptest.NewRecorder()
	env.handler.ServeHTTP(rec2, req2)
	if rec2.Code != http.StatusCreated {
		t.Fatalf("POST /live/whip #2: got %d (%s)", rec2.Code, rec2.Body.String())
	}
	var created2 createWHIPResponse
	_ = json.Unmarshal(rec2.Body.Bytes(), &created2)
	if created2.Preset != livekit.WHIPPreset1080p60 || !created2.EnableTranscoding {
		t.Fatalf("expected 1080p60 with transcoding enabled, got %+v", created2)
	}
	if env.ingress.lastCreate.Video == nil || env.ingress.lastCreate.Video.GetOptions().GetFrameRate() != 60 {
		t.Fatalf("expected 1080p60 video options passed to ingress, got %+v", env.ingress.lastCreate.Video)
	}

	// Third stream rejected with 409 live_stream_limit_reached.
	req3 := httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+env.plainCh.ID+"/live/whip", strings.NewReader(`{"preset":"720p30"}`))
	req3.Header.Set("Authorization", "Bearer "+aliceTok)
	rec3 := httptest.NewRecorder()
	env.handler.ServeHTTP(rec3, req3)
	if rec3.Code != http.StatusConflict || !strings.Contains(rec3.Body.String(), "live_stream_limit_reached") {
		t.Fatalf("expected 409 live_stream_limit_reached, got %d (%s)", rec3.Code, rec3.Body.String())
	}

	// GET /live returns both streams strictly redacted (no stream_key or whip_url).
	getReq = httptest.NewRequest(http.MethodGet, "/api/v1/channels/"+env.plainCh.ID+"/live", nil)
	getRec = httptest.NewRecorder()
	env.handler.ServeHTTP(getRec, getReq)
	if getRec.Code != http.StatusOK {
		t.Fatalf("GET /live populated: got %d (%s)", getRec.Code, getRec.Body.String())
	}
	liveBody := getRec.Body.String()
	for _, forbidden := range []string{env.ingress.streamKey, `"stream_key"`, `"whip_url"`, publicWHIP, env.ingress.internalURL} {
		if strings.Contains(liveBody, forbidden) {
			t.Fatalf("GET /live leaked %q: %s", forbidden, liveBody)
		}
	}
	var populated channelLiveResponse
	if err := json.Unmarshal(getRec.Body.Bytes(), &populated); err != nil {
		t.Fatalf("decode populated GET /live: %v", err)
	}
	if populated.ActiveCount != 2 || len(populated.Streams) != 2 {
		t.Fatalf("expected 2 active streams, got %+v", populated)
	}

	// DELETE cross-channel isolation returns 404 ingress_not_found.
	crossDel := httptest.NewRequest(http.MethodDelete, "/api/v1/channels/"+env.otherCh.ID+"/live/whip/"+created1.IngressID, nil)
	crossDel.Header.Set("Authorization", "Bearer "+otherRoomTok)
	crossRec := httptest.NewRecorder()
	env.handler.ServeHTTP(crossRec, crossDel)
	if crossRec.Code != http.StatusNotFound || !strings.Contains(crossRec.Body.String(), "ingress_not_found") {
		t.Fatalf("expected 404 ingress_not_found on cross-channel DELETE, got %d (%s)", crossRec.Code, crossRec.Body.String())
	}

	// DELETE by non-owner (bob deleting alice's stream) returns 403 forbidden.
	nonOwnerDel := httptest.NewRequest(http.MethodDelete, "/api/v1/channels/"+env.plainCh.ID+"/live/whip/"+created1.IngressID, nil)
	nonOwnerDel.Header.Set("Authorization", "Bearer "+bobTok)
	nonOwnerRec := httptest.NewRecorder()
	env.handler.ServeHTTP(nonOwnerRec, nonOwnerDel)
	if nonOwnerRec.Code != http.StatusForbidden {
		t.Fatalf("expected 403 for non-owner DELETE, got %d (%s)", nonOwnerRec.Code, nonOwnerRec.Body.String())
	}

	// DELETE by moderator holding write_acl succeeds.
	modDel := httptest.NewRequest(http.MethodDelete, "/api/v1/channels/"+env.plainCh.ID+"/live/whip/"+created1.IngressID, nil)
	modDel.Header.Set("Authorization", "Bearer "+modTok)
	modRec := httptest.NewRecorder()
	env.handler.ServeHTTP(modRec, modDel)
	if modRec.Code != http.StatusOK || !strings.Contains(modRec.Body.String(), `"deleted":true`) {
		t.Fatalf("expected 200 on mod DELETE, got %d (%s)", modRec.Code, modRec.Body.String())
	}

	// DELETE by admin principal succeeds even without join JWT.
	adminDel := httptest.NewRequest(http.MethodDelete, "/api/v1/channels/"+env.plainCh.ID+"/live/whip/"+created2.IngressID, nil)
	adminDel.Header.Set("Authorization", "Bearer test-admin-token-live")
	adminRec := httptest.NewRecorder()
	env.handler.ServeHTTP(adminRec, adminDel)
	if adminRec.Code != http.StatusOK {
		t.Fatalf("expected 200 on admin DELETE, got %d (%s)", adminRec.Code, adminRec.Body.String())
	}

	// Verify zero stream_key or whip_url leaked in eventLog, auditStore, or slog output.
	evBytes, _ := json.Marshal(env.eventLog.List("", 100))
	page, _ := env.auditStore.Query(context.Background(), audit.Query{Limit: 100})
	auditBytes, _ := json.Marshal(page.Entries)
	for name, haystack := range map[string]string{
		"eventLog":   string(evBytes),
		"auditStore": string(auditBytes),
		"slog":       env.logBuf.String(),
	} {
		for _, secret := range []string{env.ingress.streamKey, publicWHIP, env.ingress.internalURL} {
			if strings.Contains(haystack, secret) {
				t.Fatalf("%s leaked %q: %s", name, secret, haystack)
			}
		}
	}

	// Verify admin config exposes non-secret WHIP fields.
	cfgReq := httptest.NewRequest(http.MethodGet, "/api/v1/admin/config", nil)
	cfgReq.Header.Set("Authorization", "Bearer test-admin-token-live")
	cfgRec := httptest.NewRecorder()
	env.handler.ServeHTTP(cfgRec, cfgReq)
	if cfgRec.Code != http.StatusOK {
		t.Fatalf("GET /admin/config: got %d (%s)", cfgRec.Code, cfgRec.Body.String())
	}
	var cfgResp adminConfigResponse
	if err := json.Unmarshal(cfgRec.Body.Bytes(), &cfgResp); err != nil {
		t.Fatalf("decode /admin/config: %v", err)
	}
	if cfgResp.IngressPublicWHIPURL.Value != publicWHIP || cfgResp.LiveMaxConcurrentStreams.Value != 2 || cfgResp.LiveWHIPIdleTTLSeconds.Value != 1800 {
		t.Fatalf("unexpected WHIP fields in /admin/config: url=%+v max=%+v ttl=%+v", cfgResp.IngressPublicWHIPURL, cfgResp.LiveMaxConcurrentStreams, cfgResp.LiveWHIPIdleTTLSeconds)
	}
}

func TestChannelWHIPGuardsAndErrors(t *testing.T) {
	env := newLiveTestEnv(t, "", 2, 0)
	alicePlainTok := env.mintToken(t, "alice", env.plainCh.RoomName())
	aliceE2EETok := env.mintToken(t, "alice", env.e2eeCh.RoomName())
	aliceLockedTok := env.mintToken(t, "alice", env.lockedCh.RoomName())

	// 401 unauthenticated.
	rec := httptest.NewRecorder()
	env.handler.ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+env.plainCh.ID+"/live/whip", strings.NewReader(`{}`)))
	if rec.Code != http.StatusUnauthorized || rec.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("expected 401 + no-store, got %d (%s)", rec.Code, rec.Body.String())
	}

	// 404 channel_not_found.
	req := httptest.NewRequest(http.MethodPost, "/api/v1/channels/missing-id/live/whip", strings.NewReader(`{}`))
	req.Header.Set("Authorization", "Bearer "+alicePlainTok)
	rec = httptest.NewRecorder()
	env.handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusNotFound || !strings.Contains(rec.Body.String(), "channel_not_found") {
		t.Fatalf("expected 404 channel_not_found, got %d (%s)", rec.Code, rec.Body.String())
	}

	// 403 room mismatch.
	req = httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+env.otherCh.ID+"/live/whip", strings.NewReader(`{}`))
	req.Header.Set("Authorization", "Bearer "+alicePlainTok)
	rec = httptest.NewRecorder()
	env.handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusForbidden || !strings.Contains(rec.Body.String(), "forbidden") {
		t.Fatalf("expected 403 room mismatch, got %d (%s)", rec.Code, rec.Body.String())
	}

	// 409 e2ee_ingress_forbidden + GET /live reports whip_available=false.
	req = httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+env.e2eeCh.ID+"/live/whip", strings.NewReader(`{}`))
	req.Header.Set("Authorization", "Bearer "+aliceE2EETok)
	rec = httptest.NewRecorder()
	env.handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusConflict || !strings.Contains(rec.Body.String(), "e2ee_ingress_forbidden") {
		t.Fatalf("expected 409 e2ee_ingress_forbidden, got %d (%s)", rec.Code, rec.Body.String())
	}
	if env.ingress.createCalls != 0 {
		t.Fatalf("expected ingress NOT to be called on E2EE channel")
	}
	rec = httptest.NewRecorder()
	env.handler.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/api/v1/channels/"+env.e2eeCh.ID+"/live", nil))
	var e2eeLive channelLiveResponse
	_ = json.Unmarshal(rec.Body.Bytes(), &e2eeLive)
	if !e2eeLive.E2EEEnabled || e2eeLive.WHIPAvailable {
		t.Fatalf("expected e2ee_enabled=true and whip_available=false, got %+v", e2eeLive)
	}

	// 400 invalid_live_preset.
	req = httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+env.plainCh.ID+"/live/whip", strings.NewReader(`{"preset":"4k"}`))
	req.Header.Set("Authorization", "Bearer "+alicePlainTok)
	rec = httptest.NewRecorder()
	env.handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusBadRequest || !strings.Contains(rec.Body.String(), "invalid_live_preset") {
		t.Fatalf("expected 400 invalid_live_preset, got %d (%s)", rec.Code, rec.Body.String())
	}

	// 400 unknown field + title > 128 runes.
	req = httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+env.plainCh.ID+"/live/whip", strings.NewReader(`{"unknown":true}`))
	req.Header.Set("Authorization", "Bearer "+alicePlainTok)
	rec = httptest.NewRecorder()
	env.handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusBadRequest || !strings.Contains(rec.Body.String(), "invalid_request") {
		t.Fatalf("expected 400 invalid_request for unknown field, got %d (%s)", rec.Code, rec.Body.String())
	}
	longTitle := strings.Repeat("x", 129)
	req = httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+env.plainCh.ID+"/live/whip", strings.NewReader(`{"title":"`+longTitle+`"}`))
	req.Header.Set("Authorization", "Bearer "+alicePlainTok)
	rec = httptest.NewRecorder()
	env.handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusBadRequest || !strings.Contains(rec.Body.String(), "invalid_request") {
		t.Fatalf("expected 400 invalid_request for long title, got %d (%s)", rec.Code, rec.Body.String())
	}

	// Password-protected channel: 403 channel_password_required & invalid_channel_password, then 201 with correct password.
	req = httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+env.lockedCh.ID+"/live/whip", strings.NewReader(`{}`))
	req.Header.Set("Authorization", "Bearer "+aliceLockedTok)
	rec = httptest.NewRecorder()
	env.handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusForbidden || !strings.Contains(rec.Body.String(), "channel_password_required") {
		t.Fatalf("expected 403 channel_password_required, got %d (%s)", rec.Code, rec.Body.String())
	}
	req = httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+env.lockedCh.ID+"/live/whip", strings.NewReader(`{"password":"wrong"}`))
	req.Header.Set("Authorization", "Bearer "+aliceLockedTok)
	rec = httptest.NewRecorder()
	env.handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusForbidden || !strings.Contains(rec.Body.String(), "invalid_channel_password") {
		t.Fatalf("expected 403 invalid_channel_password, got %d (%s)", rec.Code, rec.Body.String())
	}
	req = httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+env.lockedCh.ID+"/live/whip", strings.NewReader(`{"password":"correct-horse-battery","preset":"720p30"}`))
	req.Header.Set("Authorization", "Bearer "+aliceLockedTok)
	rec = httptest.NewRecorder()
	env.handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusCreated {
		t.Fatalf("expected 201 with valid password, got %d (%s)", rec.Code, rec.Body.String())
	}
	var lockedResp createWHIPResponse
	_ = json.Unmarshal(rec.Body.Bytes(), &lockedResp)
	if lockedResp.WHIPURL != env.ingress.internalURL {
		t.Fatalf("expected fallback IngressInfo.Url when public URL unset, got %q", lockedResp.WHIPURL)
	}
	if lockedResp.IdleExpiresAt != nil {
		t.Fatalf("expected nil idle_expires_at when LiveWHIPIdleTTL=0, got %v", lockedResp.IdleExpiresAt)
	}

	// ACL denial: deny screen_share on plainCh -> 403 screen_share_forbidden.
	if _, err := env.aclStore.Put(context.Background(), acl.PutInput{
		ChannelID:        env.plainCh.ID,
		InheritParentACL: true,
		Rules: []acl.Rule{
			{TargetType: acl.TargetIdentity, Target: "alice", Deny: []acl.Permission{acl.PermScreenShare}},
		},
	}); err != nil {
		t.Fatalf("put acl deny: %v", err)
	}
	req = httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+env.plainCh.ID+"/live/whip", strings.NewReader(`{}`))
	req.Header.Set("Authorization", "Bearer "+alicePlainTok)
	rec = httptest.NewRecorder()
	env.handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusForbidden || !strings.Contains(rec.Body.String(), "screen_share_forbidden") {
		t.Fatalf("expected 403 screen_share_forbidden, got %d (%s)", rec.Code, rec.Body.String())
	}

	// Access policy ban -> 403 banned.
	if _, err := env.policyStore.CreateBan(context.Background(), policy.CreateBanInput{Identity: "alice", Reason: "banned"}); err != nil {
		t.Fatalf("create ban: %v", err)
	}
	req = httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+env.plainCh.ID+"/live/whip", strings.NewReader(`{}`))
	req.Header.Set("Authorization", "Bearer "+alicePlainTok)
	rec = httptest.NewRecorder()
	env.handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusForbidden || !strings.Contains(rec.Body.String(), "banned") {
		t.Fatalf("expected 403 banned, got %d (%s)", rec.Code, rec.Body.String())
	}

	// 503 ingress_unavailable when manager lacks IngressSecretCreator.
	noSecretHandler := NewHandlerWithOptions(
		config.Config{LiveKitURL: "ws://127.0.0.1:7880", LiveMaxConcurrentStreams: 2},
		env.store,
		env.minter,
		env.minter,
		nil,
		WithIngressManager(&fakeRedactedOnlyIngress{}),
	)
	req = httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+env.plainCh.ID+"/live/whip", strings.NewReader(`{}`))
	req.Header.Set("Authorization", "Bearer "+alicePlainTok)
	rec = httptest.NewRecorder()
	noSecretHandler.ServeHTTP(rec, req)
	if rec.Code != http.StatusServiceUnavailable || !strings.Contains(rec.Body.String(), "ingress_unavailable") {
		t.Fatalf("expected 503 ingress_unavailable for non-secret creator, got %d (%s)", rec.Code, rec.Body.String())
	}
}
