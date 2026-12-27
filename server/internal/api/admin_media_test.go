package api

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/mumbo-org/mumbo/server/internal/audit"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
)

type fakeEgressManager struct {
	startCalls int
	lastStart  livekit.StartRoomCompositeEgressRequest
	items      []livekit.EgressSnapshot
	startErr   error
	stopErr    error
}

func (f *fakeEgressManager) StartRoomCompositeEgress(_ context.Context, req livekit.StartRoomCompositeEgressRequest) (*livekit.EgressSnapshot, error) {
	f.startCalls++
	f.lastStart = req
	if f.startErr != nil {
		return nil, f.startErr
	}
	snap := livekit.EgressSnapshot{
		EgressID: "EG_test_1",
		RoomName: req.RoomName,
		Status:   "EGRESS_STARTING",
	}
	f.items = []livekit.EgressSnapshot{snap}
	return &snap, nil
}

func (f *fakeEgressManager) StopEgress(_ context.Context, egressID string) (*livekit.EgressSnapshot, error) {
	if f.stopErr != nil {
		return nil, f.stopErr
	}
	return &livekit.EgressSnapshot{
		EgressID: egressID,
		RoomName: "mumbo-plain",
		Status:   "EGRESS_ENDING",
	}, nil
}

func (f *fakeEgressManager) ListEgress(_ context.Context, _ string, _ bool) ([]livekit.EgressSnapshot, error) {
	return f.items, nil
}

type fakeIngressManager struct {
	createCalls int
	items       []livekit.IngressSnapshot
}

func (f *fakeIngressManager) CreateIngress(_ context.Context, req livekit.CreateIngressRequest) (*livekit.IngressSnapshot, error) {
	f.createCalls++
	snap := livekit.IngressSnapshot{
		IngressID:           "IN_test_1",
		Name:                req.Name,
		InputType:           "RTMP_INPUT",
		URL:                 "rtmp://localhost:1935/live",
		RoomName:            req.RoomName,
		ParticipantIdentity: req.ParticipantIdentity,
		Enabled:             true,
		HasStreamKey:        true,
		Status:              "ENDPOINT_INACTIVE",
	}
	f.items = []livekit.IngressSnapshot{snap}
	return &snap, nil
}

func (f *fakeIngressManager) ListIngress(_ context.Context, _ string) ([]livekit.IngressSnapshot, error) {
	return f.items, nil
}

func (f *fakeIngressManager) DeleteIngress(_ context.Context, ingressID string) (*livekit.IngressSnapshot, error) {
	return &livekit.IngressSnapshot{
		IngressID: ingressID,
		RoomName:  "mumbo-plain",
	}, nil
}

type recordingRoomManager struct {
	fakeRoomManager
	lastMetadata string
}

func (r *recordingRoomManager) UpdateRoomMetadata(_ context.Context, roomName, metadata string) (*livekit.RoomSnapshot, error) {
	r.lastMetadata = metadata
	return &livekit.RoomSnapshot{Name: roomName, Metadata: metadata}, nil
}

func newAdminMediaTestServer(t *testing.T, em livekit.EgressManager, im livekit.IngressManager) (http.Handler, channel.Channel, channel.Channel, *events.Log, audit.Store, *recordingRoomManager) {
	t.Helper()
	store := channel.NewStore()
	plainCh, err := store.Create(channel.CreateRequest{Name: "Plain"})
	if err != nil {
		t.Fatalf("create plain channel: %v", err)
	}
	secretCh, err := store.Create(channel.CreateRequest{Name: "Secret", E2EEEnabled: true})
	if err != nil {
		t.Fatalf("create e2ee channel: %v", err)
	}
	minter, err := livekit.NewMinter("devkey", "secret-for-admin-media-tests-1234", 0)
	if err != nil {
		t.Fatalf("minter: %v", err)
	}
	eventLog := events.NewLog(64)
	auditStore := audit.NewMemoryStore()
	rooms := &recordingRoomManager{}
	cfg := config.Config{
		LiveKitURL:          "ws://127.0.0.1:7880",
		AdminEnabled:        true,
		AdminBootstrapToken: "test-admin-token-value",
	}
	handler := NewHandlerWithOptions(
		cfg,
		store,
		minter,
		minter,
		nil,
		WithRoomManager(rooms),
		WithEgressManager(em),
		WithIngressManager(im),
		WithEventLog(eventLog),
		WithAuditStore(auditStore),
	)
	return handler, plainCh, secretCh, eventLog, auditStore, rooms
}

func TestAdminEgressE2EEFailClosedAndConsentMetadata(t *testing.T) {
	em := &fakeEgressManager{}
	im := &fakeIngressManager{}
	handler, plainCh, secretCh, eventLog, auditStore, rooms := newAdminMediaTestServer(t, em, im)

	// Unauthenticated request is rejected.
	unauthReq := httptest.NewRequest(http.MethodGet, "/api/v1/admin/egress", nil)
	unauthRec := httptest.NewRecorder()
	handler.ServeHTTP(unauthRec, unauthReq)
	if unauthRec.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 without auth, got %d", unauthRec.Code)
	}

	// E2EE channel MUST fail-closed with 409 Conflict without calling Egress RPC.
	e2eeBody := []byte(`{"audio_only":true,"s3":{"bucket":"b","access_key":"AKIA_SECRET","secret":"S3_SECRET_VALUE"}}`)
	e2eeReq := httptest.NewRequest(http.MethodPost, "/api/v1/admin/rooms/"+secretCh.RoomName()+"/egress/start", bytes.NewReader(e2eeBody))
	e2eeReq.Header.Set("Authorization", "Bearer test-admin-token-value")
	e2eeRec := httptest.NewRecorder()
	handler.ServeHTTP(e2eeRec, e2eeReq)
	if e2eeRec.Code != http.StatusConflict {
		t.Fatalf("expected 409 for E2EE room egress, got %d: %s", e2eeRec.Code, e2eeRec.Body.String())
	}
	if em.startCalls != 0 {
		t.Fatalf("expected egress start NOT to be called on E2EE room, got %d", em.startCalls)
	}
	if strings.Contains(e2eeRec.Body.String(), "S3_SECRET_VALUE") || strings.Contains(e2eeRec.Body.String(), "AKIA_SECRET") {
		t.Fatalf("response leaked S3 credentials: %s", e2eeRec.Body.String())
	}

	// Plain channel starts egress, sets mumbo.recording=true metadata, and never leaks S3 secrets.
	plainReq := httptest.NewRequest(http.MethodPost, "/api/v1/admin/rooms/"+plainCh.RoomName()+"/egress/start", bytes.NewReader(e2eeBody))
	plainReq.Header.Set("Authorization", "Bearer test-admin-token-value")
	plainRec := httptest.NewRecorder()
	handler.ServeHTTP(plainRec, plainReq)
	if plainRec.Code != http.StatusCreated {
		t.Fatalf("expected 201 for plain room egress, got %d: %s", plainRec.Code, plainRec.Body.String())
	}
	if em.startCalls != 1 {
		t.Fatalf("expected 1 egress start call, got %d", em.startCalls)
	}
	if strings.Contains(plainRec.Body.String(), "S3_SECRET_VALUE") || strings.Contains(plainRec.Body.String(), "AKIA_SECRET") {
		t.Fatalf("start response leaked S3 credentials: %s", plainRec.Body.String())
	}
	var actionResp adminEgressActionResponse
	if err := json.Unmarshal(plainRec.Body.Bytes(), &actionResp); err != nil {
		t.Fatalf("decode start response: %v", err)
	}
	if !actionResp.RecordingNotice || actionResp.Egress.EgressID != "EG_test_1" {
		t.Fatalf("unexpected start response: %+v", actionResp)
	}
	if !strings.Contains(rooms.lastMetadata, `"mumbo.recording":true`) {
		t.Fatalf("expected mumbo.recording=true metadata, got %q", rooms.lastMetadata)
	}

	// Stop egress clears recording metadata.
	stopReq := httptest.NewRequest(http.MethodPost, "/api/v1/admin/egress/EG_test_1/stop", nil)
	stopReq.Header.Set("Authorization", "Bearer test-admin-token-value")
	stopRec := httptest.NewRecorder()
	handler.ServeHTTP(stopRec, stopReq)
	if stopRec.Code != http.StatusOK {
		t.Fatalf("expected 200 on stop egress, got %d: %s", stopRec.Code, stopRec.Body.String())
	}
	if !strings.Contains(rooms.lastMetadata, `"mumbo.recording":false`) {
		t.Fatalf("expected mumbo.recording=false metadata after stop, got %q", rooms.lastMetadata)
	}

	// Audit and event logs must never contain S3 secrets.
	evBytes, _ := json.Marshal(eventLog.List("", 50))
	if strings.Contains(string(evBytes), "S3_SECRET_VALUE") || strings.Contains(string(evBytes), "AKIA_SECRET") {
		t.Fatalf("event log leaked S3 credentials: %s", evBytes)
	}
	page, err := auditStore.Query(context.Background(), audit.Query{Limit: 50})
	if err != nil {
		t.Fatalf("audit query: %v", err)
	}
	auditBytes, _ := json.Marshal(page.Entries)
	if strings.Contains(string(auditBytes), "S3_SECRET_VALUE") || strings.Contains(string(auditBytes), "AKIA_SECRET") {
		t.Fatalf("audit log leaked S3 credentials: %s", auditBytes)
	}
}

func TestAdminIngressCRUD(t *testing.T) {
	em := &fakeEgressManager{}
	im := &fakeIngressManager{}
	handler, plainCh, _, _, _, _ := newAdminMediaTestServer(t, em, im)

	createBody := []byte(`{"input_type":"RTMP_INPUT","name":"DJ","room_name":"` + plainCh.RoomName() + `","participant_identity":"dj-bot"}`)
	createReq := httptest.NewRequest(http.MethodPost, "/api/v1/admin/ingress", bytes.NewReader(createBody))
	createReq.Header.Set("Authorization", "Bearer test-admin-token-value")
	createRec := httptest.NewRecorder()
	handler.ServeHTTP(createRec, createReq)
	if createRec.Code != http.StatusCreated {
		t.Fatalf("expected 201 on create ingress, got %d: %s", createRec.Code, createRec.Body.String())
	}
	if strings.Contains(createRec.Body.String(), "stream_key") && !strings.Contains(createRec.Body.String(), "has_stream_key") {
		t.Fatalf("unexpected stream_key field in response: %s", createRec.Body.String())
	}

	listReq := httptest.NewRequest(http.MethodGet, "/api/v1/admin/ingress?room_name=mumbo-plain", nil)
	listReq.Header.Set("Authorization", "Bearer test-admin-token-value")
	listRec := httptest.NewRecorder()
	handler.ServeHTTP(listRec, listReq)
	if listRec.Code != http.StatusOK {
		t.Fatalf("expected 200 on list ingress, got %d", listRec.Code)
	}

	delReq := httptest.NewRequest(http.MethodDelete, "/api/v1/admin/ingress/IN_test_1", nil)
	delReq.Header.Set("Authorization", "Bearer test-admin-token-value")
	delRec := httptest.NewRecorder()
	handler.ServeHTTP(delRec, delReq)
	if delRec.Code != http.StatusOK {
		t.Fatalf("expected 200 on delete ingress, got %d: %s", delRec.Code, delRec.Body.String())
	}
}

func TestAdminIngressE2EEFailClosed(t *testing.T) {
	em := &fakeEgressManager{}
	im := &fakeIngressManager{}
	handler, _, secretCh, _, auditStore, _ := newAdminMediaTestServer(t, em, im)

	e2eeBody := []byte(`{"input_type":"WHIP_INPUT","name":"Stage","room_name":"` + secretCh.RoomName() + `","participant_identity":"whip-bot"}`)
	req := httptest.NewRequest(http.MethodPost, "/api/v1/admin/ingress", bytes.NewReader(e2eeBody))
	req.Header.Set("Authorization", "Bearer test-admin-token-value")
	rec := httptest.NewRecorder()
	handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusConflict {
		t.Fatalf("expected 409 for E2EE ingress create, got %d: %s", rec.Code, rec.Body.String())
	}
	if !strings.Contains(rec.Body.String(), "e2ee_ingress_forbidden") {
		t.Fatalf("expected e2ee_ingress_forbidden error code, got: %s", rec.Body.String())
	}
	if im.createCalls != 0 {
		t.Fatalf("expected ingress CreateIngress NOT to be called on E2EE room, got %d", im.createCalls)
	}

	page, err := auditStore.Query(context.Background(), audit.Query{Action: "admin.ingress.create", Limit: 10})
	if err != nil {
		t.Fatalf("audit query: %v", err)
	}
	if len(page.Entries) != 1 || page.Entries[0].Outcome != "denied" || page.Entries[0].Reason != "e2ee_enabled" {
		t.Fatalf("expected denied audit entry for e2ee_enabled, got %+v", page.Entries)
	}
}
