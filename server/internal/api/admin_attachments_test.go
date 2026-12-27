package api

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	"github.com/mumbo-org/mumbo/server/internal/attachments"
	"github.com/mumbo-org/mumbo/server/internal/audit"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
)

const testAttAdminToken = "admin-att-token-0123456789abcdef0123456789abcdef"

func newTestAdminAttachmentsSetup(t *testing.T) (http.Handler, http.Handler, *attachments.LocalDiskStore, *audit.MemoryStore, *events.Log, string) {
	t.Helper()
	now := time.Date(2026, 12, 25, 0, 0, 0, 0, time.UTC)
	rootDir := t.TempDir()
	attStore, err := attachments.NewLocalDiskStore(rootDir, attachments.StoreOptions{
		OrphanTTL:        time.Hour,
		MaxTotalBytes:    1_000_000,
		MaxUploaderBytes: 250_000,
		Now:              func() time.Time { return now },
	})
	if err != nil {
		t.Fatalf("NewLocalDiskStore: %v", err)
	}
	auditStore := audit.NewMemoryStore()
	eventLog := events.NewLog(64)
	chStore := channel.NewStore()
	minter, err := livekit.NewMinter("api-key-test", "api-secret-test-0123456789abcdef", time.Hour)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}

	cfg := config.Config{
		ServerName:                   "MumboTest",
		LiveKitURL:                   "ws://127.0.0.1:7880",
		AdminEnabled:                 true,
		AdminBootstrapToken:          testAttAdminToken,
		AttachmentMaxTotalBytes:      1_000_000,
		AttachmentMaxUploaderBytes:   250_000,
		AttachmentOrphanTTL:          time.Hour,
		AdminMutationRateLimitPerMin: 120,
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
			ID:         "att-sess-" + string(role),
			Subject:    string(role) + "-ops",
			Role:       role,
			AuthMethod: adminauth.AuthMethodSession,
			CSRFToken:  "att-csrf-" + string(role),
			ExpiresAt:  sessNow.Add(time.Hour),
		})
	}

	sharedHandler := NewHandlerWithOptions(
		cfg, chStore, minter, minter, nil,
		WithAdminService(adminSvc),
		WithAttachmentStore(attStore),
		WithAuditStore(auditStore),
		WithEventLog(eventLog),
	)
	dedicatedHandler := NewAdminHandlerWithOptions(
		cfg, adminSvc, nil,
		WithAttachmentStore(attStore),
		WithAuditStore(auditStore),
		WithEventLog(eventLog),
	)
	return sharedHandler, dedicatedHandler, attStore, auditStore, eventLog, rootDir
}

func addAdminRoleCookie(req *http.Request, role adminauth.Role, withCSRF bool) {
	req.AddCookie(&http.Cookie{Name: adminauth.SessionCookieName, Value: "att-sess-" + string(role)})
	if withCSRF {
		req.Header.Set(adminauth.CSRFHeaderName, "att-csrf-"+string(role))
	}
}

func TestAdminAttachmentsFailClosedWhenAdminDisabled(t *testing.T) {
	chStore := channel.NewStore()
	minter, _ := livekit.NewMinter("api-key-test", "api-secret-test-0123456789abcdef", time.Hour)
	cfg := config.Config{
		ServerName:   "MumboTest",
		LiveKitURL:   "ws://127.0.0.1:7880",
		AdminEnabled: false,
	}
	h := NewHandlerWithOptions(cfg, chStore, minter, minter, nil)

	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/api/v1/admin/attachments/stats", nil))
	if rec.Code != http.StatusNotFound {
		t.Fatalf("GET stats when admin disabled = %d, want 404", rec.Code)
	}

	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodDelete, "/api/v1/admin/attachments/"+attachments.NewID(), nil))
	if rec.Code != http.StatusNotFound {
		t.Fatalf("DELETE attachment when admin disabled = %d, want 404", rec.Code)
	}
}

func TestAdminAttachmentsAuthRBACStatsAndTakedown(t *testing.T) {
	shared, dedicated, attStore, auditStore, eventLog, rootDir := newTestAdminAttachmentsSetup(t)
	ctx := context.Background()

	// Seed a channel attachment and a direct-message E2EE attachment.
	chanAttID := attachments.NewID()
	if _, err := attStore.Put(ctx, attachments.Metadata{
		ID:               chanAttID,
		MIMEType:         "image/png",
		ThumbMIMEType:    "image/png",
		SizeBytes:        1200,
		ThumbSizeBytes:   300,
		ETag:             "etag-ch-1",
		ThumbETag:        "etag-ch-1-t",
		UploaderIdentity: "alice",
		Scope:            attachments.ScopeChannel,
		ChannelID:        "root",
		Referenced:       true,
	}, make([]byte, 1200), make([]byte, 300)); err != nil {
		t.Fatalf("seed channel attachment: %v", err)
	}

	dmAttID := attachments.NewID()
	if _, err := attStore.Put(ctx, attachments.Metadata{
		ID:                dmAttID,
		MIMEType:          attachments.EncryptedMIMEType,
		SizeBytes:         800,
		ThumbSizeBytes:    0,
		ETag:              "etag-dm-1",
		UploaderIdentity:  "alice-dm-secret",
		RecipientIdentity: "bob-dm-secret",
		Scope:             attachments.ScopeDirect,
		MessageID:         "msg-secret-dm-1",
		Referenced:        true,
		Encrypted:         true,
	}, make([]byte, 800), nil); err != nil {
		t.Fatalf("seed dm attachment: %v", err)
	}

	// 1. Unauthenticated -> 401.
	rec := httptest.NewRecorder()
	shared.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/api/v1/admin/attachments/stats", nil))
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("unauthenticated GET stats = %d, want 401", rec.Code)
	}

	// 2. RoleViewer allowed on GET /stats (both shared and dedicated listeners), zero leakage.
	for name, h := range map[string]http.Handler{"shared": shared, "dedicated": dedicated} {
		req := httptest.NewRequest(http.MethodGet, "/api/v1/admin/attachments/stats", nil)
		addAdminRoleCookie(req, adminauth.RoleViewer, false)
		rec = httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		if rec.Code != http.StatusOK {
			t.Fatalf("%s viewer GET stats = %d (%s), want 200", name, rec.Code, rec.Body.String())
		}
		bodyStr := rec.Body.String()
		if strings.Contains(bodyStr, rootDir) || strings.Contains(bodyStr, "bob-dm-secret") || strings.Contains(bodyStr, "alice-dm-secret") {
			t.Fatalf("%s stats leaked sensitive info: %s", name, bodyStr)
		}
		var stats attachments.Stats
		if err := json.Unmarshal(rec.Body.Bytes(), &stats); err != nil {
			t.Fatalf("decode stats: %v", err)
		}
		if stats.Backend != "local_disk" || stats.TotalCount != 2 || stats.ReferencedCount != 2 || stats.TotalBytes != 2300 {
			t.Fatalf("%s unexpected stats: %+v", name, stats)
		}
	}

	// 3. RoleViewer denied on DELETE /{id} -> 403.
	req := httptest.NewRequest(http.MethodDelete, "/api/v1/admin/attachments/"+dmAttID, nil)
	addAdminRoleCookie(req, adminauth.RoleViewer, true)
	rec = httptest.NewRecorder()
	shared.ServeHTTP(rec, req)
	if rec.Code != http.StatusForbidden {
		t.Fatalf("viewer DELETE = %d, want 403", rec.Code)
	}

	// 4. RoleModerator cookie session without CSRF header -> 403.
	noCSRFReq := httptest.NewRequest(http.MethodDelete, "/api/v1/admin/attachments/"+dmAttID, nil)
	addAdminRoleCookie(noCSRFReq, adminauth.RoleModerator, false)
	rec = httptest.NewRecorder()
	shared.ServeHTTP(rec, noCSRFReq)
	if rec.Code != http.StatusForbidden {
		t.Fatalf("DELETE without CSRF = %d, want 403", rec.Code)
	}

	// Invalid ID -> 400 invalid_attachment_id.
	badIDReq := httptest.NewRequest(http.MethodDelete, "/api/v1/admin/attachments/not-valid", nil)
	addAdminRoleCookie(badIDReq, adminauth.RoleModerator, true)
	rec = httptest.NewRecorder()
	shared.ServeHTTP(rec, badIDReq)
	if rec.Code != http.StatusBadRequest || !strings.Contains(rec.Body.String(), "invalid_attachment_id") {
		t.Fatalf("invalid ID DELETE = %d (%s), want 400 invalid_attachment_id", rec.Code, rec.Body.String())
	}

	// Unknown field in JSON body -> 400.
	unknownFieldReq := httptest.NewRequest(http.MethodDelete, "/api/v1/admin/attachments/"+dmAttID, strings.NewReader(`{"reason":"ok","extra":1}`))
	addAdminRoleCookie(unknownFieldReq, adminauth.RoleModerator, true)
	rec = httptest.NewRecorder()
	shared.ServeHTTP(rec, unknownFieldReq)
	if rec.Code != http.StatusBadRequest {
		t.Fatalf("unknown field DELETE = %d, want 400", rec.Code)
	}

	// Oversized body (>16 KiB) -> 400.
	bigBody := `{"reason":"` + strings.Repeat("x", 17*1024) + `"}`
	bigReq := httptest.NewRequest(http.MethodDelete, "/api/v1/admin/attachments/"+dmAttID, strings.NewReader(bigBody))
	addAdminRoleCookie(bigReq, adminauth.RoleModerator, true)
	rec = httptest.NewRecorder()
	shared.ServeHTTP(rec, bigReq)
	if rec.Code != http.StatusBadRequest {
		t.Fatalf("oversized body DELETE = %d, want 400", rec.Code)
	}

	// Missing ID -> 404 attachment_not_found.
	missingReq := httptest.NewRequest(http.MethodDelete, "/api/v1/admin/attachments/"+attachments.NewID(), nil)
	addAdminRoleCookie(missingReq, adminauth.RoleModerator, true)
	rec = httptest.NewRecorder()
	shared.ServeHTTP(rec, missingReq)
	if rec.Code != http.StatusNotFound || !strings.Contains(rec.Body.String(), "attachment_not_found") {
		t.Fatalf("missing ID DELETE = %d (%s), want 404 attachment_not_found", rec.Code, rec.Body.String())
	}

	// 5. Valid moderator takedown of ScopeDirect E2EE attachment with CSRF + reason.
	delReq := httptest.NewRequest(http.MethodDelete, "/api/v1/admin/attachments/"+dmAttID, bytes.NewBufferString(`{"reason":"abuse takedown"}`))
	addAdminRoleCookie(delReq, adminauth.RoleModerator, true)
	rec = httptest.NewRecorder()
	shared.ServeHTTP(rec, delReq)
	if rec.Code != http.StatusOK {
		t.Fatalf("moderator DELETE dm attachment = %d (%s), want 200", rec.Code, rec.Body.String())
	}
	var delResp adminDeleteAttachmentResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &delResp); err != nil {
		t.Fatalf("decode delete resp: %v", err)
	}
	if delResp.ID != dmAttID || !delResp.Deleted {
		t.Fatalf("unexpected delete resp: %+v", delResp)
	}

	// Subsequent download returns 404.
	minter, _ := livekit.NewMinter("api-key-test", "api-secret-test-0123456789abcdef", time.Hour)
	tokRes, err := minter.MintJoinToken(livekit.TokenRequest{RoomName: "mumbo-root", Identity: "alice-dm-secret"})
	if err != nil {
		t.Fatalf("mint token: %v", err)
	}
	getAttReq := httptest.NewRequest(http.MethodGet, "/api/v1/attachments/"+dmAttID, nil)
	getAttReq.Header.Set("Authorization", "Bearer "+tokRes.Token)
	rec = httptest.NewRecorder()
	shared.ServeHTTP(rec, getAttReq)
	if rec.Code != http.StatusNotFound {
		t.Fatalf("GET deleted attachment = %d, want 404", rec.Code)
	}

	// Audit entry persisted with reason and strictly omitting DM identities.
	page, err := auditStore.Query(ctx, audit.Query{Action: "admin.attachment.delete", Target: dmAttID})
	if err != nil {
		t.Fatalf("audit query: %v", err)
	}
	if len(page.Entries) != 1 {
		t.Fatalf("audit entries = %d, want 1", len(page.Entries))
	}
	entry := page.Entries[0]
	if entry.Reason != "abuse takedown" || entry.Outcome != "success" || entry.Actor != "moderator-ops" {
		t.Fatalf("unexpected audit entry: %+v", entry)
	}
	auditJSON, _ := json.Marshal(entry)
	if strings.Contains(string(auditJSON), "bob-dm-secret") || strings.Contains(string(auditJSON), "alice-dm-secret") || strings.Contains(string(auditJSON), "msg-secret-dm-1") {
		t.Fatalf("audit entry leaked DM identity/message: %s", auditJSON)
	}
	if _, hasRecip := entry.Metadata["recipient_identity"]; hasRecip {
		t.Fatalf("audit metadata must not contain recipient_identity")
	}
	if _, hasUploader := entry.Metadata["uploader_identity"]; hasUploader {
		t.Fatalf("audit metadata must not contain uploader_identity")
	}

	// Event log recorded attachment_deleted without DM identities.
	evts := eventLog.List("attachment_deleted", 10)
	if len(evts) != 1 {
		t.Fatalf("attachment_deleted events = %d, want 1", len(evts))
	}
	evtJSON, _ := json.Marshal(evts[0])
	if strings.Contains(string(evtJSON), "bob-dm-secret") || strings.Contains(string(evtJSON), "alice-dm-secret") || strings.Contains(string(evtJSON), "msg-secret-dm-1") {
		t.Fatalf("event log leaked DM identity/message: %s", evtJSON)
	}
}

func TestDedicatedAdminHandlerDefaultAttachmentStoreNoPanic(t *testing.T) {
	cfg := config.Config{
		ServerName:                 "MumboDedicated",
		LiveKitURL:                 "ws://127.0.0.1:7880",
		AdminEnabled:               true,
		AdminBootstrapToken:        testAttAdminToken,
		AttachmentMaxTotalBytes:    4096,
		AttachmentMaxUploaderBytes: 1024,
	}
	h := NewAdminHandlerWithOptions(cfg, nil, nil)
	if h == nil {
		t.Fatalf("expected non-nil dedicated admin handler")
	}
	req := httptest.NewRequest(http.MethodGet, "/api/v1/admin/attachments/stats", nil)
	req.Header.Set("Authorization", "Bearer "+testAttAdminToken)
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("dedicated GET stats = %d (%s), want 200", rec.Code, rec.Body.String())
	}
	var stats attachments.Stats
	if err := json.Unmarshal(rec.Body.Bytes(), &stats); err != nil {
		t.Fatalf("decode stats: %v", err)
	}
	if stats.Backend != "memory" || stats.MaxTotalBytes != 4096 || stats.MaxUploaderBytes != 1024 {
		t.Fatalf("unexpected default stats: %+v", stats)
	}
}
