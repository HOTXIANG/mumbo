package api

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	"github.com/mumbo-org/mumbo/server/internal/attachments"
	"github.com/mumbo-org/mumbo/server/internal/audit"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/message"
	"github.com/mumbo-org/mumbo/server/internal/retention"
)

func newRetentionTestSetup(t *testing.T, maxTTL time.Duration) (http.Handler, http.Handler, *attachments.LocalDiskStore, *message.MemoryStore, *retention.MemoryStore, *retention.Coordinator, *audit.MemoryStore, *time.Time, *bytes.Buffer) {
	t.Helper()
	now := time.Date(2026, 12, 26, 12, 0, 0, 0, time.UTC)
	dir := t.TempDir()
	retPath := filepath.Join(dir, "retention.json")
	attDir := filepath.Join(dir, "attachments")
	msgPath := filepath.Join(dir, "messages.json")

	var logBuf bytes.Buffer
	logger := slog.New(slog.NewTextHandler(&logBuf, &slog.HandlerOptions{Level: slog.LevelInfo}))

	attStore, err := attachments.NewLocalDiskStore(attDir, attachments.StoreOptions{
		OrphanTTL:    time.Hour,
		RetentionTTL: 30 * 24 * time.Hour,
		Now:          func() time.Time { return now },
	})
	if err != nil {
		t.Fatalf("NewLocalDiskStore: %v", err)
	}
	msgStore, err := message.NewJSONFileStore(msgPath)
	if err != nil {
		t.Fatalf("NewJSONFileStore: %v", err)
	}
	retStore, err := retention.NewJSONFileStore(retPath, retention.StoreOptions{
		MaxTTL: maxTTL,
		Now:    func() time.Time { return now },
		Logger: logger,
	})
	if err != nil {
		t.Fatalf("NewJSONFileStore(retention): %v", err)
	}
	coord := retention.NewCoordinator(retention.CoordinatorOptions{
		Messages:               msgStore,
		Attachments:            attStore,
		MessageRetentionTTL:    30 * 24 * time.Hour,
		AttachmentRetentionTTL: 30 * 24 * time.Hour,
		MaxTTL:                 maxTTL,
		Now:                    func() time.Time { return now },
		Logger:                 logger,
	})
	auditStore := audit.NewMemoryStore()
	chStore := channel.NewStore()
	minter, err := livekit.NewMinter("api-key-test", "api-secret-test-0123456789abcdef", time.Hour)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}

	cfg := config.Config{
		ServerName:                "MumboTest",
		ServerVersion:             "0.1.0",
		ProtocolVersion:           "1",
		LiveKitURL:                "ws://127.0.0.1:7880",
		AdminEnabled:              true,
		AdminBootstrapToken:       testAttAdminToken,
		MessageRetentionTTL:       30 * 24 * time.Hour,
		AttachmentRetentionTTL:    30 * 24 * time.Hour,
		RetentionMaxTTL:           maxTTL,
		MessageCleanupInterval:    15 * time.Minute,
		AttachmentCleanupInterval: 5 * time.Minute,
		AttachmentOrphanTTL:       time.Hour,
	}

	sessStore := &roleSessionStore{sessions: make(map[string]adminauth.Session)}
	adminSvc, err := adminauth.NewService(adminauth.Options{
		BootstrapToken: testAttAdminToken,
		Store:          sessStore,
		CookiePath:     adminauth.SharedCookiePath,
	})
	if err != nil {
		t.Fatalf("adminauth.NewService: %v", err)
	}
	sessNow := time.Now().UTC()
	for _, role := range []adminauth.Role{adminauth.RoleViewer, adminauth.RoleModerator, adminauth.RoleAdmin} {
		_ = sessStore.Create(t.Context(), adminauth.Session{
			ID:         "ret-sess-" + string(role),
			Subject:    string(role) + "-ops",
			Role:       role,
			AuthMethod: adminauth.AuthMethodSession,
			CSRFToken:  "ret-csrf-" + string(role),
			ExpiresAt:  sessNow.Add(time.Hour),
		})
	}

	opts := []Option{
		WithAdminService(adminSvc),
		WithChannelStore(chStore),
		WithMessageStore(msgStore),
		WithAttachmentStore(attStore),
		WithRetentionStore(retStore),
		WithRetentionCoordinator(coord),
		WithAuditStore(auditStore),
	}
	shared := NewHandlerWithOptions(cfg, chStore, minter, minter, logger, opts...)
	dedicated := NewAdminHandlerWithOptions(cfg, adminSvc, logger, opts...)
	return shared, dedicated, attStore, msgStore, retStore, coord, auditStore, &now, &logBuf
}

func addRetRoleCookie(req *http.Request, role adminauth.Role, withCSRF bool) {
	req.AddCookie(&http.Cookie{Name: adminauth.SessionCookieName, Value: "ret-sess-" + string(role)})
	if withCSRF {
		req.Header.Set(adminauth.CSRFHeaderName, "ret-csrf-"+string(role))
	}
}

func TestAdminRetentionEndpointsAuthCSRFAndValidation(t *testing.T) {
	shared, dedicated, attStore, msgStore, _, _, auditStore, nowPtr, logBuf := newRetentionTestSetup(t, 90*24*time.Hour)

	// Unauthenticated -> 401 on both shared and dedicated listeners.
	for name, h := range map[string]http.Handler{"shared": shared, "dedicated": dedicated} {
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/api/v1/admin/retention", nil))
		if rec.Code != http.StatusUnauthorized {
			t.Fatalf("%s unauth GET retention = %d, want 401", name, rec.Code)
		}
	}

	// GET /api/v1/server exposes read-only retention_policy.
	srvRec := httptest.NewRecorder()
	shared.ServeHTTP(srvRec, httptest.NewRequest(http.MethodGet, "/api/v1/server", nil))
	if srvRec.Code != http.StatusOK {
		t.Fatalf("GET /api/v1/server = %d (%s)", srvRec.Code, srvRec.Body.String())
	}
	var srvInfo serverInfoResponse
	if err := json.Unmarshal(srvRec.Body.Bytes(), &srvInfo); err != nil {
		t.Fatalf("decode server info: %v", err)
	}
	if srvInfo.RetentionPolicy == nil ||
		srvInfo.RetentionPolicy.MessageRetentionSeconds != 30*86400 ||
		srvInfo.RetentionPolicy.AttachmentRetentionSeconds != 30*86400 ||
		srvInfo.RetentionPolicy.MaxRetentionSeconds != 90*86400 {
		t.Fatalf("unexpected retention_policy in server info: %+v", srvInfo.RetentionPolicy)
	}

	// Viewer can GET retention (with null last_sweep initially).
	req := httptest.NewRequest(http.MethodGet, "/api/v1/admin/retention", nil)
	addRetRoleCookie(req, adminauth.RoleViewer, false)
	rec := httptest.NewRecorder()
	shared.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("viewer GET retention = %d (%s)", rec.Code, rec.Body.String())
	}
	if !strings.Contains(rec.Body.String(), `"last_sweep":null`) {
		t.Fatalf("expected last_sweep:null before first sweep, got %s", rec.Body.String())
	}

	// Viewer cannot PATCH or POST sweep -> 403.
	req = httptest.NewRequest(http.MethodPatch, "/api/v1/admin/retention", strings.NewReader(`{"message_retention_seconds":7200}`))
	addRetRoleCookie(req, adminauth.RoleViewer, true)
	rec = httptest.NewRecorder()
	shared.ServeHTTP(rec, req)
	if rec.Code != http.StatusForbidden {
		t.Fatalf("viewer PATCH retention = %d, want 403", rec.Code)
	}

	// Admin cookie PATCH without CSRF -> 403.
	req = httptest.NewRequest(http.MethodPatch, "/api/v1/admin/retention", strings.NewReader(`{"message_retention_seconds":7200}`))
	addRetRoleCookie(req, adminauth.RoleAdmin, false)
	rec = httptest.NewRecorder()
	shared.ServeHTTP(rec, req)
	if rec.Code != http.StatusForbidden {
		t.Fatalf("admin PATCH without CSRF = %d, want 403", rec.Code)
	}

	// Invalid TTLs (0, < 3600, > max, empty) -> 400 invalid_retention_ttl.
	for _, body := range []string{
		`{}`,
		`{"message_retention_seconds":0}`,
		`{"attachment_retention_seconds":0}`,
		`{"message_retention_seconds":3599}`,
		`{"attachment_retention_seconds":7776001}`,
	} {
		req = httptest.NewRequest(http.MethodPatch, "/api/v1/admin/retention", strings.NewReader(body))
		addRetRoleCookie(req, adminauth.RoleAdmin, true)
		rec = httptest.NewRecorder()
		shared.ServeHTTP(rec, req)
		if rec.Code != http.StatusBadRequest || !strings.Contains(rec.Body.String(), "invalid_retention_ttl") {
			t.Fatalf("PATCH %s = %d (%s), want 400 invalid_retention_ttl", body, rec.Code, rec.Body.String())
		}
	}

	// Unknown field rejected -> 400.
	req = httptest.NewRequest(http.MethodPatch, "/api/v1/admin/retention", strings.NewReader(`{"unknown_field":123}`))
	addRetRoleCookie(req, adminauth.RoleAdmin, true)
	rec = httptest.NewRecorder()
	shared.ServeHTTP(rec, req)
	if rec.Code != http.StatusBadRequest {
		t.Fatalf("unknown field PATCH = %d, want 400", rec.Code)
	}

	// Valid PATCH updates persisted store, live attachment TTL, and admin/config.
	req = httptest.NewRequest(http.MethodPatch, "/api/v1/admin/retention", strings.NewReader(`{"message_retention_seconds":86400,"attachment_retention_seconds":43200}`))
	addRetRoleCookie(req, adminauth.RoleAdmin, true)
	rec = httptest.NewRecorder()
	shared.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("valid PATCH = %d (%s)", rec.Code, rec.Body.String())
	}
	if attStore.RetentionTTL() != 12*time.Hour {
		t.Fatalf("live attachment TTL = %v, want 12h", attStore.RetentionTTL())
	}

	// GET /api/v1/admin/config reflects live retention fields.
	cfgReq := httptest.NewRequest(http.MethodGet, "/api/v1/admin/config", nil)
	addRetRoleCookie(cfgReq, adminauth.RoleViewer, false)
	cfgRec := httptest.NewRecorder()
	shared.ServeHTTP(cfgRec, cfgReq)
	if cfgRec.Code != http.StatusOK {
		t.Fatalf("GET /api/v1/admin/config = %d (%s)", cfgRec.Code, cfgRec.Body.String())
	}
	var cfgResp adminConfigResponse
	if err := json.Unmarshal(cfgRec.Body.Bytes(), &cfgResp); err != nil {
		t.Fatalf("decode admin config: %v", err)
	}
	if cfgResp.MessageRetentionTTLSeconds.Value != 86400 ||
		cfgResp.AttachmentRetentionTTLSeconds.Value != 43200 ||
		cfgResp.RetentionMaxTTLSeconds.Value != 90*86400 ||
		cfgResp.MessageCleanupIntervalSeconds.Value != 900 ||
		cfgResp.AttachmentCleanupIntervalSeconds.Value != 300 {
		t.Fatalf("unexpected retention fields in admin config: msg=%+v att=%+v max=%+v msgInt=%+v attInt=%+v",
			cfgResp.MessageRetentionTTLSeconds, cfgResp.AttachmentRetentionTTLSeconds, cfgResp.RetentionMaxTTLSeconds,
			cfgResp.MessageCleanupIntervalSeconds, cfgResp.AttachmentCleanupIntervalSeconds)
	}

	// Seed a secret DM message and bound attachment, advance clock past 24h, and trigger manual sweep.
	secretBody := "SUPER_SECRET_DM_BODY_XYZ"
	_, _, err := msgStore.Create(message.CreateInput{
		ClientMsgID:       "00000000-0000-4000-8000-000000000501",
		Scope:             message.ScopeDirect,
		SenderIdentity:    "alice-secret-id",
		RecipientIdentity: "bob-secret-id",
		Body:              secretBody,
	})
	if err != nil {
		t.Fatalf("seed DM: %v", err)
	}
	attID := attachments.NewID()
	if _, err := attStore.Put(context.Background(), attachments.Metadata{
		ID:               attID,
		MIMEType:         "image/png",
		ThumbMIMEType:    "image/jpeg",
		SizeBytes:        100,
		ThumbSizeBytes:   50,
		UploaderIdentity: "alice-secret-id",
		CreatedAt:        (*nowPtr).Add(-48 * time.Hour),
	}, bytes.Repeat([]byte("a"), 100), bytes.Repeat([]byte("b"), 50)); err != nil {
		t.Fatalf("seed attachment: %v", err)
	}
	if err := attStore.BindMessage(context.Background(), attachments.BindRequest{
		AttachmentIDs:     []string{attID},
		UploaderIdentity:  "alice-secret-id",
		Scope:             attachments.ScopeDirect,
		RecipientIdentity: "bob-secret-id",
		MessageID:         "msg-old",
	}); err == nil {
		// Expected ErrExpired since created 48h ago and retention TTL is 12h!
		t.Fatal("expected BindMessage on expired attachment to fail")
	}

	// Re-seed a fresh attachment, bind it, then advance clock past retention TTL so it becomes expired.
	freshID := attachments.NewID()
	if _, err := attStore.Put(context.Background(), attachments.Metadata{
		ID:               freshID,
		MIMEType:         "image/png",
		ThumbMIMEType:    "image/jpeg",
		SizeBytes:        120,
		ThumbSizeBytes:   40,
		UploaderIdentity: "alice-secret-id",
		CreatedAt:        *nowPtr,
	}, bytes.Repeat([]byte("x"), 120), bytes.Repeat([]byte("y"), 40)); err != nil {
		t.Fatalf("seed fresh attachment: %v", err)
	}
	if err := attStore.BindMessage(context.Background(), attachments.BindRequest{
		AttachmentIDs:     []string{freshID},
		UploaderIdentity:  "alice-secret-id",
		Scope:             attachments.ScopeDirect,
		RecipientIdentity: "bob-secret-id",
		MessageID:         "msg-fresh",
	}); err != nil {
		t.Fatalf("bind fresh attachment: %v", err)
	}
	boundMeta, err := attStore.GetMetadata(context.Background(), freshID)
	if err != nil {
		t.Fatalf("GetMetadata bound: %v", err)
	}
	if !boundMeta.ExpiresAt.Equal((*nowPtr).Add(12 * time.Hour)) {
		t.Fatalf("bound ExpiresAt = %v, want %v", boundMeta.ExpiresAt, (*nowPtr).Add(12*time.Hour))
	}

	// Advance clock past 12h -> admin sweep removes both expired attachments.
	*nowPtr = (*nowPtr).Add(13 * time.Hour)
	req = httptest.NewRequest(http.MethodPost, "/api/v1/admin/retention/sweep", nil)
	addRetRoleCookie(req, adminauth.RoleAdmin, true)
	rec = httptest.NewRecorder()
	dedicated.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("POST sweep = %d (%s)", rec.Code, rec.Body.String())
	}
	var sweepResp adminRetentionSweepResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &sweepResp); err != nil {
		t.Fatalf("decode sweep response: %v", err)
	}
	if sweepResp.PurgedAttachments != 2 || sweepResp.FreedBytes != 310 {
		t.Fatalf("unexpected sweep result: %+v", sweepResp)
	}

	// GET retention now reports last_sweep.
	req = httptest.NewRequest(http.MethodGet, "/api/v1/admin/retention", nil)
	addRetRoleCookie(req, adminauth.RoleViewer, false)
	rec = httptest.NewRecorder()
	shared.ServeHTTP(rec, req)
	var retResp adminRetentionResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &retResp); err != nil {
		t.Fatalf("decode retention response: %v", err)
	}
	if retResp.LastSweep == nil || retResp.LastSweep.PurgedAttachments != 2 || retResp.LastSweep.FreedBytes != 310 {
		t.Fatalf("unexpected last_sweep: %+v", retResp.LastSweep)
	}

	// Audit entries and logs must NOT leak DM contents or participant identities.
	page, err := auditStore.Query(context.Background(), audit.Query{Limit: 20})
	if err != nil {
		t.Fatalf("audit query: %v", err)
	}
	if len(page.Entries) < 2 {
		t.Fatalf("expected >= 2 audit entries, got %d", len(page.Entries))
	}
	auditJSON, _ := json.Marshal(page.Entries)
	for _, sensitive := range []string{secretBody, "alice-secret-id", "bob-secret-id"} {
		if strings.Contains(string(auditJSON), sensitive) {
			t.Fatalf("audit leaked sensitive data %q", sensitive)
		}
		if strings.Contains(logBuf.String(), sensitive) {
			t.Fatalf("logs leaked sensitive data %q", sensitive)
		}
	}
}

func TestAttachmentDownloadReturns410GoneWhenExpiredThen404WhenPurged(t *testing.T) {
	now := time.Date(2026, 12, 26, 12, 0, 0, 0, time.UTC)
	attStore := attachments.NewMemoryStore(attachments.StoreOptions{
		OrphanTTL:    time.Hour,
		RetentionTTL: 2 * time.Hour,
		Now:          func() time.Time { return now },
	})
	chStore := channel.NewStore()
	minter, err := livekit.NewMinter("api-key-test", "api-secret-test-0123456789abcdef", time.Hour)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	cfg := config.Config{
		ServerName:             "MumboTest",
		LiveKitURL:             "ws://127.0.0.1:7880",
		AdminEnabled:           true,
		AdminBootstrapToken:    testAttAdminToken,
		MessageRetentionTTL:    30 * 24 * time.Hour,
		AttachmentRetentionTTL: 2 * time.Hour,
		RetentionMaxTTL:        365 * 24 * time.Hour,
	}
	h := NewHandlerWithOptions(cfg, chStore, minter, minter, nil, WithAttachmentStore(attStore))
	tokRes, err := minter.MintJoinToken(livekit.TokenRequest{
		RoomName:    "mumbo-root",
		Identity:    "alice",
		DisplayName: "Alice",
	})
	if err != nil {
		t.Fatalf("MintJoinToken: %v", err)
	}
	token := tokRes.Token

	attID := attachments.NewID()
	if _, err := attStore.Put(context.Background(), attachments.Metadata{
		ID:               attID,
		MIMEType:         "image/png",
		ThumbMIMEType:    "image/jpeg",
		SizeBytes:        4,
		ThumbSizeBytes:   4,
		UploaderIdentity: "alice",
		Scope:            attachments.ScopeChannel,
		ChannelID:        channel.RootChannelID,
		CreatedAt:        now,
		Referenced:       true,
	}, []byte("ORIG"), []byte("THMB")); err != nil {
		t.Fatalf("Put: %v", err)
	}

	// Active -> 200.
	req := httptest.NewRequest(http.MethodGet, "/api/v1/attachments/"+attID, nil)
	req.Header.Set("Authorization", "Bearer "+token)
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("active download = %d (%s), want 200", rec.Code, rec.Body.String())
	}
	_, _ = io.ReadAll(rec.Body)

	// Expired (not yet swept) -> 410 Gone (attachment_expired).
	now = now.Add(3 * time.Hour)
	req = httptest.NewRequest(http.MethodGet, "/api/v1/attachments/"+attID, nil)
	req.Header.Set("Authorization", "Bearer "+token)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusGone || !strings.Contains(rec.Body.String(), "attachment_expired") {
		t.Fatalf("expired download = %d (%s), want 410 attachment_expired", rec.Code, rec.Body.String())
	}

	// Admin delete on expired (not yet swept) -> 410 Gone.
	admReq := httptest.NewRequest(http.MethodDelete, "/api/v1/admin/attachments/"+attID, nil)
	admReq.Header.Set("Authorization", "Bearer "+testAttAdminToken)
	admRec := httptest.NewRecorder()
	h.ServeHTTP(admRec, admReq)
	if admRec.Code != http.StatusGone || !strings.Contains(admRec.Body.String(), "attachment_expired") {
		t.Fatalf("admin DELETE expired = %d (%s), want 410 attachment_expired", admRec.Code, admRec.Body.String())
	}

	// Swept / purged -> 404 Not Found (attachment_not_found).
	if _, err := attStore.CleanupOrphans(context.Background(), now); err != nil {
		t.Fatalf("CleanupOrphans: %v", err)
	}
	req = httptest.NewRequest(http.MethodGet, "/api/v1/attachments/"+attID, nil)
	req.Header.Set("Authorization", "Bearer "+token)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusNotFound || !strings.Contains(rec.Body.String(), "attachment_not_found") {
		t.Fatalf("purged download = %d (%s), want 404 attachment_not_found", rec.Code, rec.Body.String())
	}
}
