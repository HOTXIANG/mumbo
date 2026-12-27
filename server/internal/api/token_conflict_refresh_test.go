package api

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/livekit/protocol/auth"
	lkproto "github.com/livekit/protocol/livekit"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/policy"
	"github.com/mumbo-org/mumbo/server/internal/presence"
)

type conflictTestRoomManager struct {
	mu               sync.Mutex
	active           map[string]map[string]bool
	getErr           error
	getBlock         chan struct{}
	removeErr        error
	removedCalls     []string
	revokedCalls     []livekit.TokenRevocationRequest
	getParticipantCt int
}

func newConflictTestRoomManager() *conflictTestRoomManager {
	return &conflictTestRoomManager{
		active: make(map[string]map[string]bool),
	}
}

func (m *conflictTestRoomManager) setActive(roomName, identity string, active bool) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.active[roomName] == nil {
		m.active[roomName] = make(map[string]bool)
	}
	if active {
		m.active[roomName][identity] = true
	} else {
		delete(m.active[roomName], identity)
	}
}

func (m *conflictTestRoomManager) EnsureRoom(context.Context, string, int) error { return nil }
func (m *conflictTestRoomManager) DeleteRoom(context.Context, string) error      { return nil }
func (m *conflictTestRoomManager) ListRooms(context.Context) ([]livekit.RoomSnapshot, error) {
	return nil, nil
}
func (m *conflictTestRoomManager) ListParticipants(context.Context, string) ([]livekit.ParticipantSnapshot, error) {
	return nil, nil
}
func (m *conflictTestRoomManager) RemoveParticipant(_ context.Context, roomName, identity string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.removeErr != nil {
		return m.removeErr
	}
	m.removedCalls = append(m.removedCalls, roomName+":"+identity)
	if m.active[roomName] != nil {
		delete(m.active[roomName], identity)
	}
	return nil
}
func (m *conflictTestRoomManager) RevokeParticipantTokens(_ context.Context, req livekit.TokenRevocationRequest) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.removeErr != nil {
		return m.removeErr
	}
	m.revokedCalls = append(m.revokedCalls, req)
	if m.active[req.RoomName] != nil {
		delete(m.active[req.RoomName], req.Identity)
	}
	return nil
}
func (m *conflictTestRoomManager) GetParticipant(ctx context.Context, roomName, identity string) (*livekit.ParticipantStatsSnapshot, error) {
	m.mu.Lock()
	m.getParticipantCt++
	blockCh := m.getBlock
	m.mu.Unlock()

	if blockCh != nil {
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-blockCh:
		}
	}

	m.mu.Lock()
	defer m.mu.Unlock()
	if m.getErr != nil {
		return nil, m.getErr
	}
	if m.active[roomName] != nil && m.active[roomName][identity] {
		return &livekit.ParticipantStatsSnapshot{
			Identity: identity,
			RoomName: roomName,
			State:    "active",
		}, nil
	}
	return nil, livekit.ErrParticipantNotFound
}

var serverTimingPattern = regexp.MustCompile(`^acl;dur=(\d+\.\d), conflict;dur=(\d+\.\d), mint;dur=(\d+\.\d)$`)

func assertTokenServerTimingHeader(t *testing.T, raw string, wantZeroConflict bool, forbidden ...string) (aclMS, conflictMS, mintMS float64) {
	t.Helper()
	if strings.TrimSpace(raw) == "" {
		t.Fatal("expected non-empty Server-Timing header")
	}
	matches := serverTimingPattern.FindStringSubmatch(raw)
	if len(matches) != 4 {
		t.Fatalf("unexpected Server-Timing format: %q", raw)
	}
	var err error
	aclMS, err = strconv.ParseFloat(matches[1], 64)
	if err != nil || aclMS < 0 {
		t.Fatalf("invalid acl duration in Server-Timing %q", raw)
	}
	conflictMS, err = strconv.ParseFloat(matches[2], 64)
	if err != nil || conflictMS < 0 {
		t.Fatalf("invalid conflict duration in Server-Timing %q", raw)
	}
	mintMS, err = strconv.ParseFloat(matches[3], 64)
	if err != nil || mintMS < 0 {
		t.Fatalf("invalid mint duration in Server-Timing %q", raw)
	}
	if wantZeroConflict && matches[2] != "0.0" {
		t.Fatalf("expected conflict;dur=0.0, got %q", raw)
	}
	for _, secret := range forbidden {
		if secret != "" && strings.Contains(raw, secret) {
			t.Fatalf("Server-Timing header leaked sensitive substring %q: %q", secret, raw)
		}
	}
	return aclMS, conflictMS, mintMS
}
func (m *conflictTestRoomManager) MutePublishedTrack(context.Context, string, string, string, bool) error {
	return nil
}
func (m *conflictTestRoomManager) UpdateParticipant(context.Context, livekit.UpdateParticipantRequest) (*livekit.ParticipantSnapshot, error) {
	return nil, nil
}
func (m *conflictTestRoomManager) MoveParticipant(context.Context, string, string, string) error {
	return nil
}
func (m *conflictTestRoomManager) PerformRpc(context.Context, string, string, string, string, uint32) (string, error) {
	return "", nil
}
func (m *conflictTestRoomManager) UpdateRoomMetadata(context.Context, string, string) (*livekit.RoomSnapshot, error) {
	return nil, nil
}
func (m *conflictTestRoomManager) UpdateSubscriptions(context.Context, string, string, []string, bool) error {
	return nil
}
func (m *conflictTestRoomManager) SendData(context.Context, string, []byte, lkproto.DataPacket_Kind, string, []string) error {
	return nil
}

func newTestTokenServer(
	t *testing.T,
	conflictPolicy string,
	revocationEnabled bool,
	opts ...Option,
) (http.Handler, *channel.Store, *presence.Tracker, *events.Log, policy.Store, *bytes.Buffer, *livekit.Minter) {
	t.Helper()
	store := channel.NewStore()
	minter, err := livekit.NewMinter("devkey", "super-secret-dev-key-at-least-32-bytes", 10*time.Minute)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	tracker := presence.NewTracker()
	evLog := events.NewLog(64)
	polStore := policy.NewMemoryStore()
	var logBuf bytes.Buffer
	logger := slog.New(slog.NewTextHandler(&logBuf, nil))

	cfg := config.Config{
		ListenAddr:                    ":8080",
		LiveKitURL:                    "ws://localhost:7880",
		LiveKitAPIKey:                 "devkey",
		LiveKitAPISecret:              "super-secret-dev-key-at-least-32-bytes",
		ServerName:                    "Mumbo",
		ServerVersion:                 "0.1.0",
		ProtocolVersion:               "1",
		TokenTTL:                      10 * time.Minute,
		ShutdownTimeout:               5 * time.Second,
		IdentityConflictPolicy:        conflictPolicy,
		LiveKitTokenRevocationEnabled: revocationEnabled,
	}

	allOpts := append([]Option{
		WithPresenceTracker(tracker),
		WithEventLog(evLog),
		WithPolicyStore(polStore),
	}, opts...)
	h := NewHandlerWithOptions(cfg, store, minter, minter, logger, allOpts...)
	return h, store, tracker, evLog, polStore, &logBuf, minter
}

func TestIdentityConflictPolicyRejectAndCrossChannelSwitch(t *testing.T) {
	rm := newConflictTestRoomManager()
	h, store, tracker, evLog, _, logBuf, _ := newTestTokenServer(
		t,
		config.IdentityConflictPolicyReject,
		false,
		WithRoomManager(rm),
	)

	// Create a second channel to verify cross-channel switching is never blocked.
	chB, err := store.Create(channel.CreateRequest{Name: "Gaming", ParentID: channel.RootChannelID})
	if err != nil {
		t.Fatalf("create channel B: %v", err)
	}

	// Mark alice active in root both in tracker and LiveKit.
	tracker.HandleWebhookEvent(presence.WebhookEvent{
		Event:       "participant_joined",
		Room:        presence.WebhookRoom{Name: "mumbo-root"},
		Participant: presence.WebhookParticipant{Identity: "alice", Name: "Alice"},
	}, func(roomName string) string { return channel.RootChannelID })
	rm.setActive("mumbo-root", "alice", true)

	// 1. Same identity in same room -> 409 identity_in_use with room_name and hint.
	rec := doJSON(t, h, http.MethodPost, "/api/v1/channels/root/token", map[string]any{
		"identity":     "alice",
		"display_name": "Alice",
	})
	if rec.Code != http.StatusConflict {
		t.Fatalf("expected 409 Conflict, got %d: %s", rec.Code, rec.Body.String())
	}
	var errResp errorEnvelope
	if err := json.Unmarshal(rec.Body.Bytes(), &errResp); err != nil {
		t.Fatalf("decode error response: %v", err)
	}
	if errResp.Error.Code != "identity_in_use" {
		t.Fatalf("expected error.code=identity_in_use, got %q", errResp.Error.Code)
	}
	if errResp.Error.RoomName != "mumbo-root" {
		t.Fatalf("expected error.room_name=mumbo-root, got %q", errResp.Error.RoomName)
	}
	if strings.TrimSpace(errResp.Error.Hint) == "" {
		t.Fatal("expected non-empty error.hint for identity_in_use")
	}
	assertTokenServerTimingHeader(t, rec.Header().Get("Server-Timing"), false, "alice", "Alice", "mumbo-root", "root")

	// 2. Same identity switching to a different channel (chB) -> 200 OK.
	recSwitch := doJSON(t, h, http.MethodPost, "/api/v1/channels/"+chB.ID+"/token", map[string]any{
		"identity":     "alice",
		"display_name": "Alice",
	})
	if recSwitch.Code != http.StatusOK {
		t.Fatalf("expected cross-channel switch to succeed (200), got %d: %s", recSwitch.Code, recSwitch.Body.String())
	}
	assertTokenServerTimingHeader(t, recSwitch.Header().Get("Server-Timing"), false, "alice", "Alice", chB.ID, chB.RoomName())

	// 3. Ghost entry in tracker (LiveKit GetParticipant returns ErrParticipantNotFound) -> evicted and allowed.
	rm.setActive("mumbo-root", "alice", false)
	recGhost := doJSON(t, h, http.MethodPost, "/api/v1/channels/root/token", map[string]any{
		"identity":     "alice",
		"display_name": "Alice",
	})
	if recGhost.Code != http.StatusOK {
		t.Fatalf("expected ghost entry to be evicted and mint 200, got %d: %s", recGhost.Code, recGhost.Body.String())
	}
	if tracker.HasParticipant("mumbo-root", "alice") {
		t.Fatal("expected ghost participant to be removed from presence tracker")
	}

	// Verify event log and logs never leak JWTs.
	var gotResp joinTokenResponse
	_ = json.Unmarshal(recGhost.Body.Bytes(), &gotResp)
	assertTokenServerTimingHeader(t, recGhost.Header().Get("Server-Timing"), false, gotResp.Token, "alice", "Alice", "mumbo-root", "root")
	if strings.Contains(logBuf.String(), gotResp.Token) {
		t.Fatal("server logs leaked raw JWT")
	}
	for _, ev := range evLog.List("", 0) {
		raw, _ := json.Marshal(ev)
		if strings.Contains(string(raw), gotResp.Token) || strings.Contains(string(raw), "eyJ") {
			t.Fatalf("event log leaked raw JWT: %s", string(raw))
		}
	}
}

func TestIdentityConflictPolicyTakeover(t *testing.T) {
	rm := newConflictTestRoomManager()
	h, store, tracker, evLog, _, logBuf, _ := newTestTokenServer(
		t,
		config.IdentityConflictPolicyTakeover,
		true,
		WithRoomManager(rm),
	)

	// Create a channel with max_users=1 to verify takeover does not trip channel_full.
	ch, err := store.Create(channel.CreateRequest{
		Name:     "Solo",
		ParentID: channel.RootChannelID,
		MaxUsers: 1,
	})
	if err != nil {
		t.Fatalf("create channel: %v", err)
	}

	tracker.HandleWebhookEvent(presence.WebhookEvent{
		Event:       "participant_joined",
		Room:        presence.WebhookRoom{Name: ch.RoomName()},
		Participant: presence.WebhookParticipant{Identity: "alice", Name: "Alice"},
	}, func(string) string { return ch.ID })
	rm.setActive(ch.RoomName(), "alice", true)

	rec := doJSON(t, h, http.MethodPost, "/api/v1/channels/"+ch.ID+"/token", map[string]any{
		"identity":     "alice",
		"display_name": "Alice New",
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 OK on takeover, got %d: %s", rec.Code, rec.Body.String())
	}

	var resp joinTokenResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &resp); err != nil {
		t.Fatalf("decode token response: %v", err)
	}
	if resp.Token == "" || resp.TokenTTLSeconds != 600 || resp.ServerTime.IsZero() {
		t.Fatalf("unexpected token response metadata: %+v", resp)
	}

	rm.mu.Lock()
	revokedCount := len(rm.revokedCalls)
	rm.mu.Unlock()
	if revokedCount != 1 {
		t.Fatalf("expected 1 RevokeParticipantTokens call during takeover, got %d", revokedCount)
	}
	if tracker.HasParticipant(ch.RoomName(), "alice") {
		t.Fatal("expected old presence entry to be removed during takeover")
	}

	// Verify takeover reason is logged and recorded in event log with zero JWT leakage.
	if !strings.Contains(logBuf.String(), "identity_takeover") {
		t.Fatalf("expected identity_takeover reason in logs, got %s", logBuf.String())
	}
	if strings.Contains(logBuf.String(), resp.Token) || strings.Contains(logBuf.String(), "eyJ") {
		t.Fatal("takeover logs leaked raw JWT")
	}
	foundEvent := false
	for _, ev := range evLog.List("", 0) {
		if ev.Type == "identity_conflict_takeover" {
			foundEvent = true
		}
		raw, _ := json.Marshal(ev)
		if strings.Contains(string(raw), resp.Token) || strings.Contains(string(raw), "eyJ") {
			t.Fatalf("event log leaked raw JWT: %s", string(raw))
		}
	}
	if !foundEvent {
		t.Fatal("expected identity_conflict_takeover event in event log")
	}

	// If LiveKit RemoveParticipant fails, takeover must return 502 takeover_failed.
	tracker.HandleWebhookEvent(presence.WebhookEvent{
		Event:       "participant_joined",
		Room:        presence.WebhookRoom{Name: ch.RoomName()},
		Participant: presence.WebhookParticipant{Identity: "alice", Name: "Alice"},
	}, func(string) string { return ch.ID })
	rm.setActive(ch.RoomName(), "alice", true)
	rm.removeErr = errors.New("sfu unreachable")

	recFail := doJSON(t, h, http.MethodPost, "/api/v1/channels/"+ch.ID+"/token", map[string]any{
		"identity": "alice",
	})
	if recFail.Code != http.StatusBadGateway {
		t.Fatalf("expected 502 Bad Gateway when takeover kick fails, got %d: %s", recFail.Code, recFail.Body.String())
	}
	var failEnv errorEnvelope
	_ = json.Unmarshal(recFail.Body.Bytes(), &failEnv)
	if failEnv.Error.Code != "takeover_failed" {
		t.Fatalf("expected error.code=takeover_failed, got %q", failEnv.Error.Code)
	}
}

func TestIdentityConflictPolicyAllowSFUDefault(t *testing.T) {
	rm := newConflictTestRoomManager()
	h, _, tracker, _, _, _, _ := newTestTokenServer(
		t,
		config.IdentityConflictPolicyAllowSFUDefault,
		false,
		WithRoomManager(rm),
	)
	tracker.HandleWebhookEvent(presence.WebhookEvent{
		Event:       "participant_joined",
		Room:        presence.WebhookRoom{Name: "mumbo-root"},
		Participant: presence.WebhookParticipant{Identity: "alice", Name: "Alice"},
	}, func(string) string { return channel.RootChannelID })
	rm.setActive("mumbo-root", "alice", true)

	rec := doJSON(t, h, http.MethodPost, "/api/v1/channels/root/token", map[string]any{
		"identity": "alice",
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 OK for allow_sfu_default, got %d: %s", rec.Code, rec.Body.String())
	}
	rm.mu.Lock()
	kicks := len(rm.removedCalls) + len(rm.revokedCalls)
	rm.mu.Unlock()
	if kicks != 0 {
		t.Fatalf("expected 0 kick calls under allow_sfu_default, got %d", kicks)
	}
}

func TestRefreshChannelTokenValidationPolicyCapacityACLAndRedaction(t *testing.T) {
	now := time.Now().UTC()
	h, store, tracker, evLog, polStore, logBuf, _ := newTestTokenServer(
		t,
		config.IdentityConflictPolicyReject,
		false,
		WithTokenRateLimiter(20, func() time.Time { return now }),
	)

	ch, err := store.Create(channel.CreateRequest{
		Name:             "Lounge",
		ParentID:         channel.RootChannelID,
		MaxUsers:         1,
		Password:         "top-secret-pass",
		AllowScreenShare: true,
		AllowVideo:       true,
	})
	if err != nil {
		t.Fatalf("create channel: %v", err)
	}

	// 1. Mint initial token for alice.
	initRec := doJSON(t, h, http.MethodPost, "/api/v1/channels/"+ch.ID+"/token", map[string]any{
		"identity":     "alice",
		"display_name": "Alice",
		"password":     "top-secret-pass",
	})
	if initRec.Code != http.StatusOK {
		t.Fatalf("initial token: expected 200, got %d: %s", initRec.Code, initRec.Body.String())
	}
	var initResp joinTokenResponse
	if err := json.Unmarshal(initRec.Body.Bytes(), &initResp); err != nil {
		t.Fatalf("decode initial token: %v", err)
	}
	if initResp.TokenTTLSeconds != 600 || initResp.ServerTime.IsZero() {
		t.Fatalf("expected token_ttl_seconds=600 and non-zero server_time, got %+v", initResp)
	}
	assertTokenServerTimingHeader(t, initRec.Header().Get("Server-Timing"), false, initResp.Token, "alice", "top-secret-pass", ch.ID, ch.RoomName())

	// Mark alice present in the max_users=1 room.
	tracker.HandleWebhookEvent(presence.WebhookEvent{
		Event:       "participant_joined",
		Room:        presence.WebhookRoom{Name: ch.RoomName()},
		Participant: presence.WebhookParticipant{Identity: "alice", Name: "Alice"},
	}, func(string) string { return ch.ID })

	// 2. Refresh for alice while room is full (max_users=1) must succeed (no double-counting),
	// even though MUMBO_IDENTITY_CONFLICT_POLICY=reject!
	refRec := doJSON(t, h, http.MethodPost, "/api/v1/channels/"+ch.ID+"/token/refresh", map[string]any{
		"identity":       "alice",
		"display_name":   "Alice",
		"password":       "top-secret-pass",
		"previous_token": initResp.Token,
	})
	if refRec.Code != http.StatusOK {
		t.Fatalf("refresh token: expected 200, got %d: %s", refRec.Code, refRec.Body.String())
	}
	var refResp joinTokenResponse
	if err := json.Unmarshal(refRec.Body.Bytes(), &refResp); err != nil {
		t.Fatalf("decode refresh response: %v", err)
	}
	if refResp.Token == "" || refResp.TokenTTLSeconds != 600 || refResp.ServerTime.IsZero() {
		t.Fatalf("unexpected refresh response metadata: %+v", refResp)
	}
	assertTokenServerTimingHeader(t, refRec.Header().Get("Server-Timing"), true, initResp.Token, refResp.Token, "alice", "top-secret-pass", ch.ID, ch.RoomName())

	// Verify channel media ACL is reflected in refreshed JWT claims.
	verifier, err := auth.ParseAPIToken(refResp.Token)
	if err != nil {
		t.Fatalf("ParseAPIToken: %v", err)
	}
	_, claims, err := verifier.Verify("super-secret-dev-key-at-least-32-bytes")
	if err != nil {
		t.Fatalf("Verify refreshed token: %v", err)
	}
	if claims.Video == nil || len(claims.Video.CanPublishSources) != 4 {
		t.Fatalf("expected 4 publish sources (mic, screen_share, screen_share_audio, camera), got %+v", claims.Video)
	}

	// 3. Another user (bob) trying to refresh into the full room gets 409 channel_full.
	bobRec := doJSON(t, h, http.MethodPost, "/api/v1/channels/"+ch.ID+"/token/refresh", map[string]any{
		"identity": "bob",
		"password": "top-secret-pass",
	})
	if bobRec.Code != http.StatusConflict {
		t.Fatalf("expected 409 channel_full for bob, got %d: %s", bobRec.Code, bobRec.Body.String())
	}

	// 4. Wrong or missing password -> 403.
	noPassRec := doJSON(t, h, http.MethodPost, "/api/v1/channels/"+ch.ID+"/token/refresh", map[string]any{
		"identity": "alice",
	})
	if noPassRec.Code != http.StatusForbidden {
		t.Fatalf("expected 403 for missing password, got %d", noPassRec.Code)
	}
	assertTokenServerTimingHeader(t, noPassRec.Header().Get("Server-Timing"), true, "alice", "top-secret-pass", ch.ID, ch.RoomName())
	badPassRec := doJSON(t, h, http.MethodPost, "/api/v1/channels/"+ch.ID+"/token/refresh", map[string]any{
		"identity": "alice",
		"password": "wrong",
	})
	if badPassRec.Code != http.StatusForbidden {
		t.Fatalf("expected 403 for wrong password, got %d", badPassRec.Code)
	}

	// 5. Invalid previous_token -> 401 invalid_previous_token, without leaking token.
	forged := "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhbGljZSJ9.forgedsignaturevalue"
	badPrevRec := doJSON(t, h, http.MethodPost, "/api/v1/channels/"+ch.ID+"/token/refresh", map[string]any{
		"identity":       "alice",
		"password":       "top-secret-pass",
		"previous_token": forged,
	})
	if badPrevRec.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 for forged previous_token, got %d: %s", badPrevRec.Code, badPrevRec.Body.String())
	}
	if strings.Contains(badPrevRec.Body.String(), forged) {
		t.Fatal("401 response leaked raw previous_token")
	}

	// 6. Server-muted participant keeps canPublish=false on refresh.
	tracker.SetModerationState(ch.RoomName(), "alice", presence.ModerationState{Muted: true})
	mutedRec := doJSON(t, h, http.MethodPost, "/api/v1/channels/"+ch.ID+"/token/refresh", map[string]any{
		"identity": "alice",
		"password": "top-secret-pass",
	})
	if mutedRec.Code != http.StatusOK {
		t.Fatalf("muted refresh: expected 200, got %d", mutedRec.Code)
	}
	var mutedResp joinTokenResponse
	_ = json.Unmarshal(mutedRec.Body.Bytes(), &mutedResp)
	mv, _ := auth.ParseAPIToken(mutedResp.Token)
	_, mClaims, _ := mv.Verify("super-secret-dev-key-at-least-32-bytes")
	if mClaims.Video == nil || mClaims.Video.CanPublish == nil || *mClaims.Video.CanPublish {
		t.Fatalf("expected CanPublish=false for server-muted participant on refresh, got %+v", mClaims.Video)
	}

	// 7. Enforced allowlist blocks non-allowlisted user on refresh.
	state, err := polStore.GetAllowlist(context.Background())
	if err != nil {
		t.Fatalf("GetAllowlist: %v", err)
	}
	if _, err := polStore.SetAllowlistMode(context.Background(), policy.SetAllowlistModeInput{
		Mode:            policy.AllowlistModeEnforce,
		ExpectedVersion: state.Version,
	}); err != nil {
		t.Fatalf("SetAllowlistMode: %v", err)
	}
	notAllowedRec := doJSON(t, h, http.MethodPost, "/api/v1/channels/"+ch.ID+"/token/refresh", map[string]any{
		"identity": "alice",
		"password": "top-secret-pass",
	})
	if notAllowedRec.Code != http.StatusForbidden {
		t.Fatalf("expected 403 not_allowlisted, got %d: %s", notAllowedRec.Code, notAllowedRec.Body.String())
	}

	// Allowlist alice, then ban alice -> 403 banned.
	if _, _, _, err := polStore.UpsertAllowlistEntry(context.Background(), policy.UpsertAllowlistInput{Identity: "alice"}); err != nil {
		t.Fatalf("UpsertAllowlistEntry: %v", err)
	}
	if _, err := polStore.CreateBan(context.Background(), policy.CreateBanInput{Identity: "alice", Reason: "abuse"}); err != nil {
		t.Fatalf("CreateBan: %v", err)
	}
	bannedRec := doJSON(t, h, http.MethodPost, "/api/v1/channels/"+ch.ID+"/token/refresh", map[string]any{
		"identity": "alice",
		"password": "top-secret-pass",
	})
	if bannedRec.Code != http.StatusForbidden {
		t.Fatalf("expected 403 banned, got %d: %s", bannedRec.Code, bannedRec.Body.String())
	}

	// 8. Verify no raw JWT, previous_token, or password leaked into logs or events.
	for _, secret := range []string{initResp.Token, refResp.Token, mutedResp.Token, forged, "top-secret-pass"} {
		if strings.Contains(logBuf.String(), secret) {
			t.Fatalf("logs leaked sensitive value")
		}
		for _, ev := range evLog.List("", 0) {
			raw, _ := json.Marshal(ev)
			if strings.Contains(string(raw), secret) {
				t.Fatalf("event buffer leaked sensitive value: %s", string(raw))
			}
		}
	}
}

func TestRefreshChannelTokenSharesTokenRateLimiter(t *testing.T) {
	now := time.Now().UTC()
	h, _, _, _, _, _, _ := newTestTokenServer(
		t,
		config.IdentityConflictPolicyAllowSFUDefault,
		false,
		WithTokenRateLimiter(2, func() time.Time { return now }),
	)

	// 1st call: /token
	if rec := doJSON(t, h, http.MethodPost, "/api/v1/channels/root/token", map[string]any{"identity": "alice"}); rec.Code != http.StatusOK {
		t.Fatalf("1st token call: expected 200, got %d", rec.Code)
	}
	// 2nd call: /token/refresh (shares the same tokenLimiter quota of 2/min)
	if rec := doJSON(t, h, http.MethodPost, "/api/v1/channels/root/token/refresh", map[string]any{"identity": "alice"}); rec.Code != http.StatusOK {
		t.Fatalf("2nd refresh call: expected 200, got %d", rec.Code)
	}
	// 3rd call: /token/refresh -> 429 with Retry-After
	rec := doJSON(t, h, http.MethodPost, "/api/v1/channels/root/token/refresh", map[string]any{"identity": "alice"})
	if rec.Code != http.StatusTooManyRequests {
		t.Fatalf("3rd call: expected 429 Too Many Requests, got %d", rec.Code)
	}
	if rec.Header().Get("Retry-After") == "" {
		t.Fatal("expected Retry-After header on 429 response")
	}
}

func TestConflictProbeFastPathAndTimeout(t *testing.T) {
	t.Run("non_positive_timeout_falls_back_to_default", func(t *testing.T) {
		var s Server
		WithConflictProbeTimeout(0)(&s)
		if got := s.effectiveConflictProbeTimeout(); got != defaultConflictProbeTimeout {
			t.Fatalf("WithConflictProbeTimeout(0): want %v, got %v", defaultConflictProbeTimeout, got)
		}
		WithConflictProbeTimeout(-500 * time.Millisecond)(&s)
		if got := s.effectiveConflictProbeTimeout(); got != defaultConflictProbeTimeout {
			t.Fatalf("WithConflictProbeTimeout(-500ms): want %v, got %v", defaultConflictProbeTimeout, got)
		}
		WithConflictProbeTimeout(50 * time.Millisecond)(&s)
		if got := s.effectiveConflictProbeTimeout(); got != 50*time.Millisecond {
			t.Fatalf("WithConflictProbeTimeout(50ms): want 50ms, got %v", got)
		}
	})

	t.Run("fast_path_skips_get_participant_when_absent_from_presence", func(t *testing.T) {
		rm := newConflictTestRoomManager()
		h, _, _, _, _, _, _ := newTestTokenServer(
			t,
			config.IdentityConflictPolicyReject,
			false,
			WithRoomManager(rm),
			WithConflictProbeTimeout(50*time.Millisecond),
		)

		rec := doJSON(t, h, http.MethodPost, "/api/v1/channels/root/token", map[string]any{
			"identity": "alice",
		})
		if rec.Code != http.StatusOK {
			t.Fatalf("expected 200 OK, got %d: %s", rec.Code, rec.Body.String())
		}
		rm.mu.Lock()
		calls := rm.getParticipantCt
		rm.mu.Unlock()
		if calls != 0 {
			t.Fatalf("expected GetParticipant to be skipped (0 calls), got %d", calls)
		}
		var resp joinTokenResponse
		_ = json.Unmarshal(rec.Body.Bytes(), &resp)
		assertTokenServerTimingHeader(t, rec.Header().Get("Server-Timing"), false, resp.Token, "alice", "mumbo-root", "root")
	})

	t.Run("presence_present_probe_timeout_falls_back_to_presence", func(t *testing.T) {
		rm := newConflictTestRoomManager()
		rm.getBlock = make(chan struct{})
		defer close(rm.getBlock)

		h, _, tracker, _, _, _, _ := newTestTokenServer(
			t,
			config.IdentityConflictPolicyReject,
			false,
			WithRoomManager(rm),
			WithConflictProbeTimeout(50*time.Millisecond),
		)
		tracker.HandleWebhookEvent(presence.WebhookEvent{
			Event:       "participant_joined",
			Room:        presence.WebhookRoom{Name: "mumbo-root"},
			Participant: presence.WebhookParticipant{Identity: "alice", Name: "Alice"},
		}, func(string) string { return channel.RootChannelID })

		start := time.Now()
		rec := doJSON(t, h, http.MethodPost, "/api/v1/channels/root/token", map[string]any{
			"identity": "alice",
		})
		elapsed := time.Since(start)
		if rec.Code != http.StatusConflict {
			t.Fatalf("expected 409 Conflict fallback to presence tracker, got %d: %s", rec.Code, rec.Body.String())
		}
		if elapsed >= 500*time.Millisecond {
			t.Fatalf("expected conflict probe timeout well below roomCallTimeout, took %v", elapsed)
		}
		rm.mu.Lock()
		calls := rm.getParticipantCt
		rm.mu.Unlock()
		if calls != 1 {
			t.Fatalf("expected 1 GetParticipant call, got %d", calls)
		}
		_, conflictMS, _ := assertTokenServerTimingHeader(t, rec.Header().Get("Server-Timing"), false, "alice", "mumbo-root", "root")
		if conflictMS < 40.0 {
			t.Fatalf("expected conflict duration to reflect ~50ms timeout, got %.1fms", conflictMS)
		}
	})

	t.Run("nil_presence_probe_timeout_capped", func(t *testing.T) {
		rm := newConflictTestRoomManager()
		rm.getBlock = make(chan struct{})
		defer close(rm.getBlock)

		store := channel.NewStore()
		minter, err := livekit.NewMinter("devkey", "super-secret-dev-key-at-least-32-bytes", 10*time.Minute)
		if err != nil {
			t.Fatalf("NewMinter: %v", err)
		}
		cfg := config.Config{
			ListenAddr:             ":8080",
			LiveKitURL:             "ws://localhost:7880",
			LiveKitAPIKey:          "devkey",
			LiveKitAPISecret:       "super-secret-dev-key-at-least-32-bytes",
			ServerName:             "Mumbo",
			ServerVersion:          "0.1.0",
			ProtocolVersion:        "1",
			TokenTTL:               10 * time.Minute,
			ShutdownTimeout:        5 * time.Second,
			IdentityConflictPolicy: config.IdentityConflictPolicyReject,
		}
		// Explicitly omit WithPresenceTracker so s.presence == nil.
		h := NewHandlerWithOptions(
			cfg, store, minter, minter, nil,
			WithRoomManager(rm),
			WithConflictProbeTimeout(50*time.Millisecond),
		)

		start := time.Now()
		rec := doJSON(t, h, http.MethodPost, "/api/v1/channels/root/token", map[string]any{
			"identity": "alice",
		})
		elapsed := time.Since(start)
		if rec.Code != http.StatusOK {
			t.Fatalf("expected 200 OK when nil-presence probe times out, got %d: %s", rec.Code, rec.Body.String())
		}
		if elapsed >= 500*time.Millisecond {
			t.Fatalf("expected nil-presence probe timeout well below roomCallTimeout, took %v", elapsed)
		}
		rm.mu.Lock()
		calls := rm.getParticipantCt
		rm.mu.Unlock()
		if calls != 1 {
			t.Fatalf("expected 1 GetParticipant call, got %d", calls)
		}
		var resp joinTokenResponse
		_ = json.Unmarshal(rec.Body.Bytes(), &resp)
		_, conflictMS, _ := assertTokenServerTimingHeader(t, rec.Header().Get("Server-Timing"), false, resp.Token, "alice", "mumbo-root", "root")
		if conflictMS < 40.0 {
			t.Fatalf("expected conflict duration to reflect ~50ms timeout, got %.1fms", conflictMS)
		}
	})
}
