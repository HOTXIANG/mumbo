package api

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/livekit/protocol/auth"
	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	"github.com/mumbo-org/mumbo/server/internal/audit"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/nodes"
	"github.com/mumbo-org/mumbo/server/internal/presence"
)

type fakeNodeMedia struct {
	livekit.RoomManager
	mu             sync.Mutex
	ensuredRooms   []string
	deletedRooms   []string
	createdIngress []livekit.CreateIngressRequest
	deletedIngress []string
}

func (f *fakeNodeMedia) EnsureRoom(_ context.Context, roomName string, _ int) error {
	f.mu.Lock()
	f.ensuredRooms = append(f.ensuredRooms, roomName)
	f.mu.Unlock()
	return nil
}

func (f *fakeNodeMedia) DeleteRoom(_ context.Context, roomName string) error {
	f.mu.Lock()
	f.deletedRooms = append(f.deletedRooms, roomName)
	f.mu.Unlock()
	return nil
}

func (f *fakeNodeMedia) ListRooms(context.Context) ([]livekit.RoomSnapshot, error) {
	return []livekit.RoomSnapshot{{Name: "mumbo-root"}}, nil
}

func (f *fakeNodeMedia) CreateIngress(context.Context, livekit.CreateIngressRequest) (*livekit.IngressSnapshot, error) {
	return nil, livekit.ErrIngressNotFound
}

func (f *fakeNodeMedia) CreateIngressWithSecret(_ context.Context, req livekit.CreateIngressRequest) (*livekit.IngressCreationResult, error) {
	f.mu.Lock()
	f.createdIngress = append(f.createdIngress, req)
	f.mu.Unlock()
	return &livekit.IngressCreationResult{
		IngressSnapshot: livekit.IngressSnapshot{
			IngressID:           "IN_" + req.RoomName,
			Name:                req.Name,
			InputType:           req.InputType,
			URL:                 "https://internal-whip.local/w",
			RoomName:            req.RoomName,
			ParticipantIdentity: req.ParticipantIdentity,
			Enabled:             true,
			HasStreamKey:        true,
			Status:              "ENDPOINT_INACTIVE",
		},
		StreamKey: "sk-one-time-test",
	}, nil
}

func (f *fakeNodeMedia) ListIngress(context.Context, string) ([]livekit.IngressSnapshot, error) {
	return nil, nil
}

func (f *fakeNodeMedia) DeleteIngress(_ context.Context, ingressID string) (*livekit.IngressSnapshot, error) {
	f.mu.Lock()
	f.deletedIngress = append(f.deletedIngress, ingressID)
	f.mu.Unlock()
	return &livekit.IngressSnapshot{IngressID: ingressID}, nil
}

func signNodeWebhook(t *testing.T, apiKey, apiSecret string, body []byte) string {
	t.Helper()
	sum := sha256.Sum256(body)
	at := auth.NewAccessToken(apiKey, apiSecret).
		SetValidFor(time.Minute).
		SetSha256(base64.StdEncoding.EncodeToString(sum[:]))
	tok, err := at.ToJWT()
	if err != nil {
		t.Fatalf("sign webhook: %v", err)
	}
	return "Bearer " + tok
}

func doJSONReq(t *testing.T, h http.Handler, method, path, bearer string, body any) *httptest.ResponseRecorder {
	t.Helper()
	var reader io.Reader
	if body != nil {
		b, err := json.Marshal(body)
		if err != nil {
			t.Fatalf("marshal body: %v", err)
		}
		reader = bytes.NewReader(b)
	}
	req := httptest.NewRequest(method, path, reader)
	req.Header.Set("Content-Type", "application/json")
	if bearer != "" {
		req.Header.Set("Authorization", "Bearer "+bearer)
	}
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	return rec
}

func TestDistributedMediaNodesRoutingWebhooksAndGuards(t *testing.T) {
	const (
		adminToken    = "admin-bootstrap-token-769"
		defaultKey    = "key-default"
		defaultSecret = "secret-default-0123456789"
		nodeAKey      = "key-node-a"
		nodeASecret   = "secret-node-a-super-sensitive"
		nodeBKey      = "key-node-b"
		nodeBSecret   = "secret-node-b-super-sensitive"
	)

	fakes := map[string]*fakeNodeMedia{}
	var fakesMu sync.Mutex
	getFake := func(id string) *fakeNodeMedia {
		fakesMu.Lock()
		defer fakesMu.Unlock()
		f, ok := fakes[id]
		if !ok {
			f = &fakeNodeMedia{}
			fakes[id] = f
		}
		return f
	}

	reg, err := nodes.NewRegistry(nil, nodes.RegistryOptions{
		TokenTTL: time.Hour,
		ClientFactory: func(n nodes.MediaNode) (nodes.ClientBundle, error) {
			m, err := livekit.NewMinter(n.APIKey, n.APISecret, time.Hour)
			if err != nil {
				return nodes.ClientBundle{}, err
			}
			f := getFake(n.ID)
			return nodes.ClientBundle{
				Minter:           m,
				Verifier:         m,
				IdentityVerifier: m,
				PreviousVerifier: m,
				Rooms:            f,
				Ingress:          f,
				IngressCreator:   f,
			}, nil
		},
	})
	if err != nil {
		t.Fatalf("NewRegistry: %v", err)
	}
	if err := reg.EnsureDefaultNode(nodes.DefaultNodeConfig{
		WSURL:     "ws://default.local:7880",
		APIKey:    defaultKey,
		APISecret: defaultSecret,
	}); err != nil {
		t.Fatalf("EnsureDefaultNode: %v", err)
	}

	chStore := channel.NewStore()
	tracker := presence.NewTracker()
	eventLog := events.NewLog(256)
	auditStore := audit.NewMemoryStore()
	liveSessions := NewLiveSessionRegistry()
	defRT, _ := reg.DefaultNode()

	cfg := config.Config{
		ServerName:               "MumboTest",
		ServerVersion:            "test",
		ProtocolVersion:          "1",
		LiveKitURL:               "ws://default.local:7880",
		LiveKitAPIKey:            defaultKey,
		LiveKitAPISecret:         defaultSecret,
		TokenTTL:                 time.Hour,
		AdminEnabled:             true,
		AdminBootstrapToken:      adminToken,
		LiveMaxConcurrentStreams: 2,
		LiveWHIPIdleTTL:          5 * time.Minute,
	}
	adminSvc, err := adminauth.NewService(adminauth.Options{
		BootstrapToken: adminToken,
		CookiePath:     adminauth.SharedCookiePath,
	})
	if err != nil {
		t.Fatalf("adminauth.NewService: %v", err)
	}

	handler := NewHandlerWithOptions(cfg, chStore, defRT.Minter, defRT.Verifier, nil,
		WithAdminService(adminSvc),
		WithNodeRegistry(reg),
		WithPresenceTracker(tracker),
		WithEventLog(eventLog),
		WithAuditStore(auditStore),
		WithLiveSessionRegistry(liveSessions),
		WithRoomManager(defRT.Rooms),
		WithIngressManager(defRT.Ingress),
	)

	// 1. Unauthenticated /api/v1/admin/nodes rejected.
	if rec := doJSONReq(t, handler, http.MethodGet, "/api/v1/admin/nodes", "", nil); rec.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 on unauth list nodes, got %d", rec.Code)
	}

	// 2. Create Node A (voice+stream) and Node B (stream).
	recA := doJSONReq(t, handler, http.MethodPost, "/api/v1/admin/nodes", adminToken, map[string]any{
		"id":           "node-a",
		"name":         "Node A US West",
		"region":       "us-west",
		"ws_url":       "wss://node-a.example.com",
		"api_key":      nodeAKey,
		"api_secret":   nodeASecret,
		"capabilities": []string{"voice", "stream"},
	})
	if recA.Code != http.StatusCreated {
		t.Fatalf("create node-a failed: %d %s", recA.Code, recA.Body.String())
	}
	if strings.Contains(recA.Body.String(), nodeASecret) || strings.Contains(recA.Body.String(), nodeAKey) {
		t.Fatalf("create node-a response leaked secret/key: %s", recA.Body.String())
	}

	recB := doJSONReq(t, handler, http.MethodPost, "/api/v1/admin/nodes", adminToken, map[string]any{
		"id":              "node-b",
		"name":            "Node B EU Stream",
		"region":          "eu-central",
		"ws_url":          "wss://node-b.example.com",
		"public_whip_url": "https://whip-b.example.com/whip",
		"api_key":         nodeBKey,
		"api_secret":      nodeBSecret,
		"capabilities":    []string{"stream"},
	})
	if recB.Code != http.StatusCreated {
		t.Fatalf("create node-b failed: %d %s", recB.Code, recB.Body.String())
	}

	// Verify audit + event logs never leak api_secret or raw api_key.
	auditPage, err := auditStore.Query(context.Background(), audit.Query{Limit: 50})
	if err != nil {
		t.Fatalf("auditStore.Query: %v", err)
	}
	auditRaw, _ := json.Marshal(auditPage)
	eventsRaw, _ := json.Marshal(eventLog.List("", 50))
	for _, secret := range []string{nodeASecret, nodeAKey, nodeBSecret, nodeBKey} {
		if strings.Contains(string(auditRaw), secret) {
			t.Fatalf("audit log leaked %q: %s", secret, string(auditRaw))
		}
		if strings.Contains(string(eventsRaw), secret) {
			t.Fatalf("event log leaked %q: %s", secret, string(eventsRaw))
		}
	}

	// 3. Reject binding voice_node_id to stream-only node-b.
	recBadCh := doJSONReq(t, handler, http.MethodPost, "/api/v1/admin/channels", adminToken, map[string]any{
		"name":          "BadVoice",
		"voice_node_id": "node-b",
	})
	if recBadCh.Code != http.StatusBadRequest || !strings.Contains(recBadCh.Body.String(), "node_capability_mismatch") {
		t.Fatalf("expected 400 node_capability_mismatch, got %d %s", recBadCh.Code, recBadCh.Body.String())
	}

	// 4. Create unsplit sharded channel on Node A, and split channel (Voice -> Node A, Stream -> Node B).
	recChUnsplit := doJSONReq(t, handler, http.MethodPost, "/api/v1/admin/channels", adminToken, map[string]any{
		"name":               "ShardA",
		"voice_node_id":      "node-a",
		"allow_screen_share": true,
	})
	if recChUnsplit.Code != http.StatusCreated {
		t.Fatalf("create ShardA failed: %d %s", recChUnsplit.Code, recChUnsplit.Body.String())
	}
	var chUnsplit channel.Channel
	_ = json.Unmarshal(recChUnsplit.Body.Bytes(), &chUnsplit)

	recChSplit := doJSONReq(t, handler, http.MethodPost, "/api/v1/admin/channels", adminToken, map[string]any{
		"name":               "SplitAB",
		"voice_node_id":      "node-a",
		"stream_node_id":     "node-b",
		"allow_screen_share": true,
		"max_users":          1,
	})
	if recChSplit.Code != http.StatusCreated {
		t.Fatalf("create SplitAB failed: %d %s", recChSplit.Code, recChSplit.Body.String())
	}
	var chSplit channel.Channel
	_ = json.Unmarshal(recChSplit.Body.Bytes(), &chSplit)

	// 5. Voice token routing: ShardA -> Node A (unsplit), SplitAB -> Node A voice / Node B stream (split).
	tokUnsplitRec := doJSONReq(t, handler, http.MethodPost, "/api/v1/channels/"+chUnsplit.ID+"/token", "", map[string]any{
		"identity": "alice",
	})
	if tokUnsplitRec.Code != http.StatusOK {
		t.Fatalf("token ShardA failed: %d %s", tokUnsplitRec.Code, tokUnsplitRec.Body.String())
	}
	var tokUnsplit joinTokenResponse
	_ = json.Unmarshal(tokUnsplitRec.Body.Bytes(), &tokUnsplit)
	if tokUnsplit.URL != "wss://node-a.example.com" || tokUnsplit.VoiceNodeID != "node-a" || tokUnsplit.StreamNodeID != "node-a" || tokUnsplit.StreamSplit {
		t.Fatalf("unexpected unsplit token metadata: %+v", tokUnsplit)
	}

	// Unsplit live/token must fail with 409 stream_not_split.
	liveUnsplitRec := doJSONReq(t, handler, http.MethodPost, "/api/v1/channels/"+chUnsplit.ID+"/live/token", tokUnsplit.Token, map[string]any{
		"role": "viewer",
	})
	if liveUnsplitRec.Code != http.StatusConflict || !strings.Contains(liveUnsplitRec.Body.String(), "stream_not_split") {
		t.Fatalf("expected 409 stream_not_split, got %d %s", liveUnsplitRec.Code, liveUnsplitRec.Body.String())
	}

	// Split channel voice token.
	tokSplitRec := doJSONReq(t, handler, http.MethodPost, "/api/v1/channels/"+chSplit.ID+"/token", "", map[string]any{
		"identity": "bob",
	})
	if tokSplitRec.Code != http.StatusOK {
		t.Fatalf("token SplitAB failed: %d %s", tokSplitRec.Code, tokSplitRec.Body.String())
	}
	var tokSplit joinTokenResponse
	_ = json.Unmarshal(tokSplitRec.Body.Bytes(), &tokSplit)
	if tokSplit.URL != "wss://node-a.example.com" || tokSplit.VoiceNodeID != "node-a" || tokSplit.StreamNodeID != "node-b" || !tokSplit.StreamSplit || tokSplit.LiveRoomName != chSplit.LiveRoomName() {
		t.Fatalf("unexpected split token metadata: %+v", tokSplit)
	}

	// Split live viewer token signed by Node B for mumbo-live-<id>.
	liveViewerRec := doJSONReq(t, handler, http.MethodPost, "/api/v1/channels/"+chSplit.ID+"/live/token", tokSplit.Token, map[string]any{
		"role": "viewer",
	})
	if liveViewerRec.Code != http.StatusOK {
		t.Fatalf("live viewer token failed: %d %s", liveViewerRec.Code, liveViewerRec.Body.String())
	}
	var liveViewer createLiveTokenResponse
	_ = json.Unmarshal(liveViewerRec.Body.Bytes(), &liveViewer)
	if liveViewer.URL != "wss://node-b.example.com" || liveViewer.RoomName != chSplit.LiveRoomName() || liveViewer.StreamNodeID != "node-b" || liveViewer.Role != "viewer" {
		t.Fatalf("unexpected live viewer response: %+v", liveViewer)
	}
	nodeBRT, _ := reg.GetRuntime("node-b")
	if id, room, err := nodeBRT.IdentityVerifier.VerifyActiveJoinToken(liveViewer.Token); err != nil || id != "bob" || room != chSplit.LiveRoomName() {
		t.Fatalf("live viewer token failed verification on node-b: id=%q room=%q err=%v", id, room, err)
	}

	// Refresh token rejects token signed by Node B for Node A voice room.
	badRefreshRec := doJSONReq(t, handler, http.MethodPost, "/api/v1/channels/"+chSplit.ID+"/token/refresh", "", map[string]any{
		"identity":       "bob",
		"previous_token": liveViewer.Token,
	})
	if badRefreshRec.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 on cross-node previous_token, got %d %s", badRefreshRec.Code, badRefreshRec.Body.String())
	}

	// Split live broadcaster token (admin/default ACL allows screen_share).
	liveBroadRec := doJSONReq(t, handler, http.MethodPost, "/api/v1/channels/"+chSplit.ID+"/live/token", tokSplit.Token, map[string]any{
		"role": "broadcaster",
	})
	if liveBroadRec.Code != http.StatusOK {
		t.Fatalf("live broadcaster token failed: %d %s", liveBroadRec.Code, liveBroadRec.Body.String())
	}

	// 6. WHIP create routes to Node B and uses Node B's public_whip_url.
	whipRec := doJSONReq(t, handler, http.MethodPost, "/api/v1/channels/"+chSplit.ID+"/live/whip", tokSplit.Token, map[string]any{
		"title": "Demo Stream",
	})
	if whipRec.Code != http.StatusCreated {
		t.Fatalf("create WHIP failed: %d %s", whipRec.Code, whipRec.Body.String())
	}
	var whipResp createWHIPResponse
	_ = json.Unmarshal(whipRec.Body.Bytes(), &whipResp)
	if whipResp.WHIPURL != "https://whip-b.example.com/whip" || whipResp.RoomName != chSplit.LiveRoomName() || whipResp.StreamNodeID != "node-b" {
		t.Fatalf("unexpected WHIP response: %+v", whipResp)
	}

	// GET live lists split metadata & WHIP stream.
	getLiveRec := doJSONReq(t, handler, http.MethodGet, "/api/v1/channels/"+chSplit.ID+"/live", "", nil)
	if getLiveRec.Code != http.StatusOK {
		t.Fatalf("get live failed: %d %s", getLiveRec.Code, getLiveRec.Body.String())
	}
	var liveList channelLiveResponse
	_ = json.Unmarshal(getLiveRec.Body.Bytes(), &liveList)
	if !liveList.StreamSplit || liveList.StreamNodeID != "node-b" || liveList.VoiceNodeID != "node-a" || liveList.ActiveCount != 1 {
		t.Fatalf("unexpected channel live response: %+v", liveList)
	}

	// 7. Webhook iss-keyed verification & dual-room correlation without double-counting voice max_users.
	liveJoinBody := []byte(`{"event":"participant_joined","room":{"name":"` + chSplit.LiveRoomName() + `"},"participant":{"identity":"viewer-1","name":"Viewer One"}}`)
	hdrB := signNodeWebhook(t, nodeBKey, nodeBSecret, liveJoinBody)
	if rec := doJSONReq(t, handler, http.MethodPost, "/api/v1/webhooks/livekit", strings.TrimPrefix(hdrB, "Bearer "), json.RawMessage(liveJoinBody)); rec.Code != http.StatusOK {
		t.Fatalf("expected 200 for node-b webhook, got %d %s", rec.Code, rec.Body.String())
	}
	// Voice max_users=1 MUST NOT be blocked by viewer-1 in mumbo-live-<id>!
	if got := tracker.RoomParticipantCount(chSplit.RoomName()); got != 0 {
		t.Fatalf("expected 0 voice participants after live viewer join, got %d", got)
	}
	tokCarol := doJSONReq(t, handler, http.MethodPost, "/api/v1/channels/"+chSplit.ID+"/token", "", map[string]any{
		"identity": "carol",
	})
	if tokCarol.Code != http.StatusOK {
		t.Fatalf("expected carol to join voice channel (live viewer must not count toward max_users), got %d %s", tokCarol.Code, tokCarol.Body.String())
	}

	// Reject unknown iss webhook.
	hdrUnknown := signNodeWebhook(t, "ghost-key", nodeBSecret, liveJoinBody)
	if rec := doJSONReq(t, handler, http.MethodPost, "/api/v1/webhooks/livekit", strings.TrimPrefix(hdrUnknown, "Bearer "), json.RawMessage(liveJoinBody)); rec.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 for unknown iss webhook, got %d", rec.Code)
	}

	// WHIPReaper deletes expired session on owning node (node-b), not default node.
	expired := time.Now().UTC().Add(-time.Minute)
	sess, _ := liveSessions.get(whipResp.IngressID)
	sess.CreatedAt = expired.Add(-10 * time.Minute)
	sess.UpdatedAt = expired.Add(-10 * time.Minute)
	sess.IdleExpiresAt = &expired
	liveSessions.commitReservation(sess)

	reaper := NewWHIPReaper(WHIPReaperOptions{
		LiveSessions:   liveSessions,
		Presence:       tracker,
		Ingress:        defRT.Ingress,
		IngressForNode: reg.IngressForNode,
		Channels:       chStore,
		EventLog:       eventLog,
		IdleTTL:        time.Minute,
	})
	if reaped := reaper.Sweep(context.Background()); reaped != 1 {
		t.Fatalf("expected 1 reaped WHIP session, got %d", reaped)
	}
	fakeB := getFake("node-b")
	fakeDef := getFake(nodes.DefaultNodeID)
	if len(fakeB.deletedIngress) != 1 || fakeB.deletedIngress[0] != whipResp.IngressID {
		t.Fatalf("expected DeleteIngress on node-b, got node-b=%v default=%v", fakeB.deletedIngress, fakeDef.deletedIngress)
	}

	// 8. Delete guards: default node protected, in-use rejected, reassign_to works.
	if rec := doJSONReq(t, handler, http.MethodDelete, "/api/v1/admin/nodes/default", adminToken, nil); rec.Code != http.StatusBadRequest || !strings.Contains(rec.Body.String(), "default_node_protected") {
		t.Fatalf("expected 400 default_node_protected, got %d %s", rec.Code, rec.Body.String())
	}
	if rec := doJSONReq(t, handler, http.MethodDelete, "/api/v1/admin/nodes/node-b", adminToken, nil); rec.Code != http.StatusConflict || !strings.Contains(rec.Body.String(), "node_in_use") {
		t.Fatalf("expected 409 node_in_use, got %d %s", rec.Code, rec.Body.String())
	}
	if rec := doJSONReq(t, handler, http.MethodDelete, "/api/v1/admin/nodes/node-b?reassign_to=default", adminToken, nil); rec.Code != http.StatusOK {
		t.Fatalf("expected 200 on delete node-b with reassign_to=default, got %d %s", rec.Code, rec.Body.String())
	}
	reloadedSplit, _ := chStore.Get(chSplit.ID)
	if reloadedSplit.StreamNodeID != "default" {
		t.Fatalf("expected SplitAB.StreamNodeID reassigned to default, got %q", reloadedSplit.StreamNodeID)
	}

	// Delete node-a with force=true clears bindings back to default.
	if rec := doJSONReq(t, handler, http.MethodDelete, "/api/v1/admin/nodes/node-a?force=true", adminToken, nil); rec.Code != http.StatusOK {
		t.Fatalf("expected 200 on force delete node-a, got %d %s", rec.Code, rec.Body.String())
	}
	reloadedUnsplit, _ := chStore.Get(chUnsplit.ID)
	if reloadedUnsplit.VoiceNodeID != "" {
		t.Fatalf("expected ShardA.VoiceNodeID cleared by force delete, got %q", reloadedUnsplit.VoiceNodeID)
	}
}
