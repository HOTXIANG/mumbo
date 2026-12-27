package api

import (
	"bytes"
	"context"
	"encoding/json"
	"image"
	"image/color"
	"image/png"
	"io"
	"log/slog"
	"mime/multipart"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/acl"
	"github.com/mumbo-org/mumbo/server/internal/attachments"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/message"
	"github.com/mumbo-org/mumbo/server/internal/policy"
)

type attachmentTestEnv struct {
	handler     http.Handler
	channels    *channel.Store
	minter      *livekit.Minter
	aclStore    acl.Store
	policyStore policy.Store
	attachments attachments.Store
	now         *time.Time
}

func newAttachmentTestEnv(t *testing.T, maxBytes int64, rateLimitPerMin int) attachmentTestEnv {
	t.Helper()
	now := time.Date(2026, 12, 24, 15, 0, 0, 0, time.UTC)
	dir := t.TempDir()
	attStore, err := attachments.NewLocalDiskStore(dir, attachments.StoreOptions{
		OrphanTTL: time.Hour,
		Now:       func() time.Time { return now },
	})
	if err != nil {
		t.Fatalf("NewLocalDiskStore: %v", err)
	}
	cfg := config.Config{
		GuestDirectMessages:             true,
		ListenAddr:                      ":0",
		LiveKitURL:                      "ws://localhost:7880",
		LiveKitAPIKey:                   "devkey",
		LiveKitAPISecret:                "secret-test-key",
		ServerName:                      "Mumbo",
		ServerVersion:                   "0.1.0",
		ProtocolVersion:                 "1",
		TokenTTL:                        time.Hour,
		AttachmentMaxBytes:              maxBytes,
		AttachmentUploadRateLimitPerMin: rateLimitPerMin,
		AttachmentThumbMaxDim:           160,
	}
	chStore := channel.NewStore()
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	aclStore := acl.NewMemoryStore()
	polStore := policy.NewMemoryStore()
	msgStore := message.NewMemoryStore()

	h := NewHandlerWithOptions(
		cfg,
		chStore,
		minter,
		minter,
		slog.New(slog.NewTextHandler(io.Discard, nil)),
		WithACLStore(aclStore),
		WithPolicyStore(polStore),
		WithMessageStore(msgStore),
		WithAttachmentStore(attStore),
		WithAttachmentUploadRateLimiter(rateLimitPerMin, func() time.Time { return now }),
	)
	return attachmentTestEnv{
		handler:     h,
		channels:    chStore,
		minter:      minter,
		aclStore:    aclStore,
		policyStore: polStore,
		attachments: attStore,
		now:         &now,
	}
}

func makeSamplePNG(t *testing.T, w, h int) []byte {
	t.Helper()
	img := image.NewNRGBA(image.Rect(0, 0, w, h))
	for y := 0; y < h; y++ {
		for x := 0; x < w; x++ {
			img.SetNRGBA(x, y, color.NRGBA{R: uint8(x % 256), G: uint8(y % 256), B: 200, A: 255})
		}
	}
	var buf bytes.Buffer
	if err := png.Encode(&buf, img); err != nil {
		t.Fatalf("encode sample png: %v", err)
	}
	return buf.Bytes()
}

func uploadMultipartAttachment(t *testing.T, h http.Handler, authHeader string, filename string, data []byte, fields map[string]string) *httptest.ResponseRecorder {
	t.Helper()
	var body bytes.Buffer
	mw := multipart.NewWriter(&body)
	fw, err := mw.CreateFormFile("file", filename)
	if err != nil {
		t.Fatalf("CreateFormFile: %v", err)
	}
	if _, err := fw.Write(data); err != nil {
		t.Fatalf("write file: %v", err)
	}
	for k, v := range fields {
		if err := mw.WriteField(k, v); err != nil {
			t.Fatalf("WriteField(%s): %v", k, err)
		}
	}
	if err := mw.Close(); err != nil {
		t.Fatalf("close multipart writer: %v", err)
	}

	req := httptest.NewRequest(http.MethodPost, "/api/v1/attachments", &body)
	req.Header.Set("Content-Type", mw.FormDataContentType())
	if authHeader != "" {
		req.Header.Set("Authorization", authHeader)
	}
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	return rec
}

func TestAttachmentUploadValidationSizeAndRateLimit(t *testing.T) {
	env := newAttachmentTestEnv(t, 64<<10, 4)
	aliceAuth := mintBearerForTest(t, env.minter, "alice", "mumbo-root")

	// 1. Unauthenticated upload rejected with 401.
	rec := uploadMultipartAttachment(t, env.handler, "", "pic.png", makeSamplePNG(t, 40, 40), nil)
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("unauthenticated upload: got %d, want 401", rec.Code)
	}

	// 2. SVG upload rejected with 415 even when named .png.
	rec = uploadMultipartAttachment(t, env.handler, aliceAuth, "fake.png", []byte(`<svg xmlns="http://www.w3.org/2000/svg"><script>alert(1)</script></svg>`), nil)
	if rec.Code != http.StatusUnsupportedMediaType {
		t.Fatalf("svg upload: got %d, want 415 (%s)", rec.Code, rec.Body.String())
	}

	// 3. HTML upload rejected with 415.
	rec = uploadMultipartAttachment(t, env.handler, aliceAuth, "fake.jpg", []byte(`<!DOCTYPE html><html><body>hi</body></html>`), nil)
	if rec.Code != http.StatusUnsupportedMediaType {
		t.Fatalf("html upload: got %d, want 415 (%s)", rec.Code, rec.Body.String())
	}

	// 4. Oversized upload rejected with 413.
	oversized := bytes.Repeat([]byte{0x89, 'P', 'N', 'G'}, 25000) // ~100 KiB > 64 KiB cap
	rec = uploadMultipartAttachment(t, env.handler, aliceAuth, "big.png", oversized, nil)
	if rec.Code != http.StatusRequestEntityTooLarge {
		t.Fatalf("oversized upload: got %d, want 413 (%s)", rec.Code, rec.Body.String())
	}

	// 5. Rate limit triggered on 4th request from same IP (limit=3/min).
	rec = uploadMultipartAttachment(t, env.handler, aliceAuth, "ok.png", makeSamplePNG(t, 32, 32), nil)
	if rec.Code != http.StatusTooManyRequests {
		t.Fatalf("rate-limited upload: got %d, want 429 (%s)", rec.Code, rec.Body.String())
	}
	if rec.Header().Get("Retry-After") == "" {
		t.Fatal("expected Retry-After header on 429 response")
	}
}

func TestAttachmentUploadDownloadSecurityHeadersETagAndAccessControl(t *testing.T) {
	env := newAttachmentTestEnv(t, 1<<20, 60)
	pubCh, err := env.channels.Create(channel.CreateRequest{ParentID: channel.RootChannelID, Name: "General"})
	if err != nil {
		t.Fatal(err)
	}
	secretCh, err := env.channels.Create(channel.CreateRequest{ParentID: channel.RootChannelID, Name: "Secret", Password: "s3cr3t-password"})
	if err != nil {
		t.Fatal(err)
	}

	// Deny bob Enter permission on General via ACL.
	if _, err := env.aclStore.Put(context.Background(), acl.PutInput{
		ChannelID:        pubCh.ID,
		InheritParentACL: true,
		Rules: []acl.Rule{
			{
				TargetType: acl.TargetIdentity,
				Target:     "bob",
				Deny:       []acl.Permission{acl.PermEnter},
			},
		},
	}); err != nil {
		t.Fatalf("put acl: %v", err)
	}

	aliceAuth := mintBearerForTest(t, env.minter, "alice", pubCh.RoomName())
	bobAuth := mintBearerForTest(t, env.minter, "bob", "mumbo-root")
	charlieAuth := mintBearerForTest(t, env.minter, "charlie", pubCh.RoomName())
	charlieSecretAuth := mintBearerForTest(t, env.minter, "charlie", secretCh.RoomName())

	// Upload a 400x200 PNG as Alice (unbound initially).
	rec := uploadMultipartAttachment(t, env.handler, aliceAuth, "photo.png", makeSamplePNG(t, 400, 200), nil)
	if rec.Code != http.StatusCreated {
		t.Fatalf("upload png: got %d, want 201 (%s)", rec.Code, rec.Body.String())
	}
	var uploaded attachmentResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &uploaded); err != nil {
		t.Fatalf("decode upload response: %v", err)
	}
	if !attachments.IsValidID(uploaded.ID) || uploaded.MIMEType != "image/png" || uploaded.Width != 400 || uploaded.Height != 200 || uploaded.SizeBytes <= 0 {
		t.Fatalf("unexpected upload metadata: %+v", uploaded)
	}
	if uploaded.URL != "/api/v1/attachments/"+uploaded.ID || uploaded.ThumbURL != "/api/v1/attachments/"+uploaded.ID+"?variant=thumb" {
		t.Fatalf("unexpected URLs: %+v", uploaded)
	}

	// Path traversal / invalid ID on download rejected with 400.
	badReq := httptest.NewRequest(http.MethodGet, "/api/v1/attachments/..%2Fetc%2Fpasswd", nil)
	badReq.Header.Set("Authorization", aliceAuth)
	badRec := httptest.NewRecorder()
	env.handler.ServeHTTP(badRec, badReq)
	if badRec.Code != http.StatusBadRequest {
		t.Fatalf("path traversal download: got %d, want 400", badRec.Code)
	}

	// While unbound, Charlie cannot download Alice's orphan attachment (403).
	dlReq := httptest.NewRequest(http.MethodGet, uploaded.URL, nil)
	dlReq.Header.Set("Authorization", charlieAuth)
	dlRec := httptest.NewRecorder()
	env.handler.ServeHTTP(dlRec, dlReq)
	if dlRec.Code != http.StatusForbidden {
		t.Fatalf("third-party orphan download: got %d, want 403", dlRec.Code)
	}

	// Bob cannot bind Alice's attachment to his own channel message (403).
	msgPayload := `{"client_msg_id":"11111111-2222-4333-8444-000000000001","body":"stolen","attachment_ids":["` + uploaded.ID + `"]}`
	req := httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+pubCh.ID+"/messages", strings.NewReader(msgPayload))
	req.Header.Set("Authorization", bobAuth)
	req.Header.Set("Content-Type", "application/json")
	rec = httptest.NewRecorder()
	env.handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusForbidden {
		t.Fatalf("non-owner bind attachment: got %d, want 403 (%s)", rec.Code, rec.Body.String())
	}

	// Alice binds attachment to a channel message (image-only, empty body allowed).
	msgPayload = `{"client_msg_id":"11111111-2222-4333-8444-000000000002","body":"","attachment_ids":["` + uploaded.ID + `"]}`
	req = httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+pubCh.ID+"/messages", strings.NewReader(msgPayload))
	req.Header.Set("Authorization", aliceAuth)
	req.Header.Set("Content-Type", "application/json")
	rec = httptest.NewRecorder()
	env.handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusCreated {
		t.Fatalf("bind attachment to channel message: got %d, want 201 (%s)", rec.Code, rec.Body.String())
	}

	// Charlie (has ACL Enter on General) can now download original + thumb with security headers & ETag.
	dlReq = httptest.NewRequest(http.MethodGet, uploaded.ThumbURL, nil)
	dlReq.Header.Set("Authorization", charlieAuth)
	dlRec = httptest.NewRecorder()
	env.handler.ServeHTTP(dlRec, dlReq)
	if dlRec.Code != http.StatusOK {
		t.Fatalf("charlie thumb download: got %d, want 200 (%s)", dlRec.Code, dlRec.Body.String())
	}
	if got := dlRec.Header().Get("X-Content-Type-Options"); got != "nosniff" {
		t.Fatalf("X-Content-Type-Options = %q, want nosniff", got)
	}
	if got := dlRec.Header().Get("Content-Security-Policy"); got != "default-src 'none'" {
		t.Fatalf("Content-Security-Policy = %q, want default-src 'none'", got)
	}
	if !strings.Contains(dlRec.Header().Get("Content-Disposition"), uploaded.ID+".png") {
		t.Fatalf("unexpected Content-Disposition: %q", dlRec.Header().Get("Content-Disposition"))
	}
	etag := dlRec.Header().Get("ETag")
	if etag == "" {
		t.Fatal("expected non-empty ETag header")
	}
	thumbCfg, err := png.DecodeConfig(bytes.NewReader(dlRec.Body.Bytes()))
	if err != nil {
		t.Fatalf("decode downloaded thumb png: %v", err)
	}
	if thumbCfg.Width != 160 || thumbCfg.Height != 80 {
		t.Fatalf("thumb dims = %dx%d, want 160x80", thumbCfg.Width, thumbCfg.Height)
	}

	// Conditional GET with matching If-None-Match returns 304 Not Modified.
	condReq := httptest.NewRequest(http.MethodGet, uploaded.ThumbURL, nil)
	condReq.Header.Set("Authorization", charlieAuth)
	condReq.Header.Set("If-None-Match", etag)
	condRec := httptest.NewRecorder()
	env.handler.ServeHTTP(condRec, condReq)
	if condRec.Code != http.StatusNotModified {
		t.Fatalf("If-None-Match download: got %d, want 304", condRec.Code)
	}

	// Bob (denied Enter by ACL on General) gets 403.
	bobReq := httptest.NewRequest(http.MethodGet, uploaded.URL, nil)
	bobReq.Header.Set("Authorization", bobAuth)
	bobRec := httptest.NewRecorder()
	env.handler.ServeHTTP(bobRec, bobReq)
	if bobRec.Code != http.StatusForbidden {
		t.Fatalf("ACL-denied download: got %d, want 403", bobRec.Code)
	}

	// Password-protected channel attachment requires room membership/token for that channel.
	aliceSecretAuth := mintBearerForTest(t, env.minter, "alice", secretCh.RoomName())
	rec = uploadMultipartAttachment(t, env.handler, aliceSecretAuth, "secret.png", makeSamplePNG(t, 64, 64), map[string]string{
		"channel_id": secretCh.ID,
	})
	if rec.Code != http.StatusCreated {
		t.Fatalf("upload secret channel png: got %d, want 201 (%s)", rec.Code, rec.Body.String())
	}
	var secretAtt attachmentResponse
	_ = json.Unmarshal(rec.Body.Bytes(), &secretAtt)

	// Charlie with token for General cannot access Secret channel attachment (403).
	req = httptest.NewRequest(http.MethodGet, secretAtt.URL, nil)
	req.Header.Set("Authorization", charlieAuth)
	rec = httptest.NewRecorder()
	env.handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusForbidden {
		t.Fatalf("non-member secret channel download: got %d, want 403", rec.Code)
	}
	// Charlie with token for Secret channel CAN download it (200).
	req = httptest.NewRequest(http.MethodGet, secretAtt.URL, nil)
	req.Header.Set("Authorization", charlieSecretAuth)
	rec = httptest.NewRecorder()
	env.handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("member secret channel download: got %d, want 200", rec.Code)
	}

	// Direct message attachment: only Alice and Bob may access; Charlie gets 403.
	rec = uploadMultipartAttachment(t, env.handler, aliceAuth, "dm.png", makeSamplePNG(t, 48, 48), nil)
	if rec.Code != http.StatusCreated {
		t.Fatalf("upload dm png: got %d", rec.Code)
	}
	var dmAtt attachmentResponse
	_ = json.Unmarshal(rec.Body.Bytes(), &dmAtt)

	dmBody := `{"client_msg_id":"11111111-2222-4333-8444-000000000003","body":"private pic","attachment_ids":["` + dmAtt.ID + `"]}`
	req = httptest.NewRequest(http.MethodPost, "/api/v1/direct-messages/bob", strings.NewReader(dmBody))
	req.Header.Set("Authorization", aliceAuth)
	req.Header.Set("Content-Type", "application/json")
	rec = httptest.NewRecorder()
	env.handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusCreated {
		t.Fatalf("send dm with attachment: got %d (%s)", rec.Code, rec.Body.String())
	}

	// Bob (DM recipient) -> 200.
	req = httptest.NewRequest(http.MethodGet, dmAtt.URL, nil)
	req.Header.Set("Authorization", bobAuth)
	rec = httptest.NewRecorder()
	env.handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("dm recipient download: got %d, want 200", rec.Code)
	}

	// Charlie (third party) -> 403.
	req = httptest.NewRequest(http.MethodGet, dmAtt.URL, nil)
	req.Header.Set("Authorization", charlieAuth)
	rec = httptest.NewRecorder()
	env.handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusForbidden {
		t.Fatalf("dm third-party download: got %d, want 403", rec.Code)
	}
}

func TestAttachmentQuotaErrorMappingAndRecovery(t *testing.T) {
	// Use an image larger than ThumbMaxDimension (160) so original and thumbnail differ (non-deduplicated).
	pngBytes := makeSamplePNG(t, 320, 240)
	proc, err := attachments.ProcessImage(pngBytes, attachments.ProcessOptions{ThumbMaxDimension: 160})
	if err != nil {
		t.Fatalf("ProcessImage: %v", err)
	}
	if proc.ETag == proc.ThumbETag {
		t.Fatal("expected distinct ETags for non-deduplicated PNG test fixture")
	}
	oneItemBytes := int64(len(proc.Original) + len(proc.Thumb))

	now := time.Date(2026, 12, 24, 15, 0, 0, 0, time.UTC)
	attStore, err := attachments.NewLocalDiskStore(t.TempDir(), attachments.StoreOptions{
		OrphanTTL:        time.Hour,
		MaxUploaderBytes: oneItemBytes,
		MaxTotalBytes:    oneItemBytes * 2,
		Now:              func() time.Time { return now },
	})
	if err != nil {
		t.Fatalf("NewLocalDiskStore: %v", err)
	}
	cfg := config.Config{
		GuestDirectMessages:             true,
		ListenAddr:                      ":0",
		LiveKitURL:                      "ws://localhost:7880",
		LiveKitAPIKey:                   "devkey",
		LiveKitAPISecret:                "secret-test-key",
		ServerName:                      "Mumbo",
		ServerVersion:                   "0.1.0",
		ProtocolVersion:                 "1",
		TokenTTL:                        time.Hour,
		AttachmentMaxBytes:              1 << 20,
		AttachmentUploadRateLimitPerMin: 60,
		AttachmentThumbMaxDim:           160,
	}
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	h := NewHandlerWithOptions(
		cfg,
		channel.NewStore(),
		minter,
		minter,
		slog.New(slog.NewTextHandler(io.Discard, nil)),
		WithACLStore(acl.NewMemoryStore()),
		WithPolicyStore(policy.NewMemoryStore()),
		WithMessageStore(message.NewMemoryStore()),
		WithAttachmentStore(attStore),
		WithAttachmentUploadRateLimiter(60, func() time.Time { return now }),
	)

	aliceAuth := mintBearerForTest(t, minter, "alice", "mumbo-root")
	bobAuth := mintBearerForTest(t, minter, "bob", "mumbo-root")
	charlieAuth := mintBearerForTest(t, minter, "charlie", "mumbo-root")

	// Alice upload 1 succeeds (fills alice quota and half total quota).
	rec := uploadMultipartAttachment(t, h, aliceAuth, "a1.png", pngBytes, nil)
	if rec.Code != http.StatusCreated {
		t.Fatalf("alice upload 1: got %d, want 201 (%s)", rec.Code, rec.Body.String())
	}

	// Alice upload 2 hits per-uploader quota -> 413 attachment_quota_exceeded.
	rec = uploadMultipartAttachment(t, h, aliceAuth, "a2.png", pngBytes, nil)
	if rec.Code != http.StatusRequestEntityTooLarge {
		t.Fatalf("alice upload 2: got %d, want 413 (%s)", rec.Code, rec.Body.String())
	}
	var errResp struct {
		Error struct {
			Code string `json:"code"`
		} `json:"error"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &errResp); err != nil {
		t.Fatalf("decode 413 response: %v", err)
	}
	if errResp.Error.Code != "attachment_quota_exceeded" {
		t.Fatalf("413 error.code = %q, want attachment_quota_exceeded", errResp.Error.Code)
	}

	// Bob upload 1 succeeds (fills total quota 2/2).
	rec = uploadMultipartAttachment(t, h, bobAuth, "b1.png", pngBytes, nil)
	if rec.Code != http.StatusCreated {
		t.Fatalf("bob upload 1: got %d, want 201 (%s)", rec.Code, rec.Body.String())
	}

	// Charlie upload 1 hits total storage quota -> 507 storage_full.
	rec = uploadMultipartAttachment(t, h, charlieAuth, "c1.png", pngBytes, nil)
	if rec.Code != http.StatusInsufficientStorage {
		t.Fatalf("charlie upload 1: got %d, want 507 (%s)", rec.Code, rec.Body.String())
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &errResp); err != nil {
		t.Fatalf("decode 507 response: %v", err)
	}
	if errResp.Error.Code != "storage_full" {
		t.Fatalf("507 error.code = %q, want storage_full", errResp.Error.Code)
	}

	// Advance clock past orphan TTL and clean up; Alice and Charlie can upload again.
	now = now.Add(2 * time.Hour)
	removed, err := attStore.CleanupOrphans(context.Background(), now)
	if err != nil || removed != 2 {
		t.Fatalf("CleanupOrphans: removed=%d err=%v", removed, err)
	}
	rec = uploadMultipartAttachment(t, h, aliceAuth, "a3.png", pngBytes, nil)
	if rec.Code != http.StatusCreated {
		t.Fatalf("alice upload after cleanup: got %d, want 201 (%s)", rec.Code, rec.Body.String())
	}
}

func assertAPIErrorCode(t *testing.T, rec *httptest.ResponseRecorder, wantStatus int, wantCode string) {
	t.Helper()
	if rec.Code != wantStatus {
		t.Fatalf("status = %d, want %d (body=%s)", rec.Code, wantStatus, rec.Body.String())
	}
	var errResp struct {
		Error struct {
			Code string `json:"code"`
		} `json:"error"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &errResp); err != nil {
		t.Fatalf("decode error response: %v (body=%s)", err, rec.Body.String())
	}
	if errResp.Error.Code != wantCode {
		t.Fatalf("error.code = %q, want %q (body=%s)", errResp.Error.Code, wantCode, rec.Body.String())
	}
}

func TestE2EEChannelRejectsPlaintextUploadAndBind(t *testing.T) {
	env := newAttachmentTestEnv(t, 1<<20, 60)
	plainRoot, err := env.channels.Create(channel.CreateRequest{
		ParentID: channel.RootChannelID,
		Name:     "MixedRoot",
	})
	if err != nil {
		t.Fatal(err)
	}
	e2eeCh, err := env.channels.Create(channel.CreateRequest{
		ParentID:    plainRoot.ID,
		Name:        "Vault",
		E2EEEnabled: true,
		E2EEMode:    channel.E2EEModeSFrameSharedKey,
	})
	if err != nil {
		t.Fatal(err)
	}

	aliceAuth := mintBearerForTest(t, env.minter, "alice", e2eeCh.RoomName())

	// 1. Plaintext PNG upload scoped to E2EE channel fails closed with 409 and stores nothing.
	rec := uploadMultipartAttachment(t, env.handler, aliceAuth, "leak.png", makeSamplePNG(t, 32, 32), map[string]string{
		"channel_id": e2eeCh.ID,
	})
	assertAPIErrorCode(t, rec, http.StatusConflict, "e2ee_attachment_plaintext_forbidden")

	// Verify nothing was persisted in the attachment store.
	if removed, err := env.attachments.CleanupOrphans(context.Background(), env.now.Add(24*time.Hour)); err != nil || removed != 0 {
		t.Fatalf("expected 0 stored attachments after rejected E2EE plaintext upload, removed=%d err=%v", removed, err)
	}

	// 2. Unbound plaintext PNG uploaded first, then attempted bind into E2EE channel -> 409.
	rec = uploadMultipartAttachment(t, env.handler, aliceAuth, "unbound.png", makeSamplePNG(t, 32, 32), nil)
	if rec.Code != http.StatusCreated {
		t.Fatalf("unbound plaintext upload: got %d, want 201 (%s)", rec.Code, rec.Body.String())
	}
	var plainAtt attachmentResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &plainAtt); err != nil {
		t.Fatal(err)
	}

	bindBody := `{"client_msg_id":"22222222-2222-4222-8222-000000000001","body":"nope","attachment_ids":["` + plainAtt.ID + `"]}`
	req := httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+e2eeCh.ID+"/messages", strings.NewReader(bindBody))
	req.Header.Set("Authorization", aliceAuth)
	req.Header.Set("Content-Type", "application/json")
	rec = httptest.NewRecorder()
	env.handler.ServeHTTP(rec, req)
	assertAPIErrorCode(t, rec, http.StatusConflict, "e2ee_attachment_plaintext_forbidden")

	// 3. Tree broadcast spanning a plain root and an E2EE child with plaintext attachment -> 409.
	treeBody := `{"client_msg_id":"22222222-2222-4222-8222-000000000002","body":"broadcast","attachment_ids":["` + plainAtt.ID + `"]}`
	req = httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+plainRoot.ID+"/messages/tree", strings.NewReader(treeBody))
	req.Header.Set("Authorization", aliceAuth)
	req.Header.Set("Content-Type", "application/json")
	rec = httptest.NewRecorder()
	env.handler.ServeHTTP(rec, req)
	assertAPIErrorCode(t, rec, http.StatusConflict, "e2ee_attachment_plaintext_forbidden")
}

func TestEncryptedBlobUploadDownloadBindAndGuards(t *testing.T) {
	env := newAttachmentTestEnv(t, 64<<10, 60)
	plainCh, err := env.channels.Create(channel.CreateRequest{
		ParentID: channel.RootChannelID,
		Name:     "Plain",
	})
	if err != nil {
		t.Fatal(err)
	}
	e2eeCh, err := env.channels.Create(channel.CreateRequest{
		ParentID:    channel.RootChannelID,
		Name:        "E2EE",
		E2EEEnabled: true,
		E2EEMode:    channel.E2EEModeSFrameRatchet,
		Password:    "e2ee-pass",
	})
	if err != nil {
		t.Fatal(err)
	}
	// Deny bob Enter permission on E2EE channel.
	if _, err := env.aclStore.Put(context.Background(), acl.PutInput{
		ChannelID:        e2eeCh.ID,
		InheritParentACL: true,
		Rules: []acl.Rule{
			{
				TargetType: acl.TargetIdentity,
				Target:     "bob",
				Deny:       []acl.Permission{acl.PermEnter},
			},
		},
	}); err != nil {
		t.Fatal(err)
	}

	aliceE2EEAuth := mintBearerForTest(t, env.minter, "alice", e2eeCh.RoomName())
	alicePlainAuth := mintBearerForTest(t, env.minter, "alice", plainCh.RoomName())
	bobAuth := mintBearerForTest(t, env.minter, "bob", e2eeCh.RoomName())
	charliePlainAuth := mintBearerForTest(t, env.minter, "charlie", plainCh.RoomName())
	charlieE2EEAuth := mintBearerForTest(t, env.minter, "charlie", e2eeCh.RoomName())

	ciphertext := bytes.Repeat([]byte{0x4d, 0x9c, 0x17, 0xfe, 0x82, 0x3b, 0x55, 0x01}, 32)
	dummyKey := "super-secret-client-decryption-key-never-log"

	// 1. Invalid encrypted flag -> 400 invalid_request.
	rec := uploadMultipartAttachment(t, env.handler, aliceE2EEAuth, "blob.enc", ciphertext, map[string]string{
		"channel_id": e2eeCh.ID,
		"encrypted":  "not-a-bool",
	})
	assertAPIErrorCode(t, rec, http.StatusBadRequest, "invalid_request")

	// 2. Unbound encrypted upload -> 400 invalid_request.
	rec = uploadMultipartAttachment(t, env.handler, aliceE2EEAuth, "blob.enc", ciphertext, map[string]string{
		"encrypted": "true",
	})
	assertAPIErrorCode(t, rec, http.StatusBadRequest, "invalid_request")

	// 3. Encrypted upload targeting a non-E2EE channel -> 409 e2ee_not_enabled.
	rec = uploadMultipartAttachment(t, env.handler, alicePlainAuth, "blob.enc", ciphertext, map[string]string{
		"channel_id": plainCh.ID,
		"encrypted":  "true",
	})
	assertAPIErrorCode(t, rec, http.StatusConflict, "e2ee_not_enabled")

	// 4. Encrypted upload containing plaintext PNG / SVG magic bytes -> 400 invalid_encrypted_blob.
	rec = uploadMultipartAttachment(t, env.handler, aliceE2EEAuth, "fake.enc", makeSamplePNG(t, 16, 16), map[string]string{
		"channel_id": e2eeCh.ID,
		"encrypted":  "true",
	})
	assertAPIErrorCode(t, rec, http.StatusBadRequest, "invalid_encrypted_blob")

	rec = uploadMultipartAttachment(t, env.handler, aliceE2EEAuth, "fake.enc", []byte(`<svg xmlns="http://www.w3.org/2000/svg"/>`), map[string]string{
		"channel_id": e2eeCh.ID,
		"encrypted":  "true",
	})
	assertAPIErrorCode(t, rec, http.StatusBadRequest, "invalid_encrypted_blob")

	// 5. Oversized encrypted upload -> 413 attachment_too_large.
	oversized := bytes.Repeat([]byte{0x7a, 0x33}, 40000) // ~80 KiB > 64 KiB cap
	rec = uploadMultipartAttachment(t, env.handler, aliceE2EEAuth, "big.enc", oversized, map[string]string{
		"channel_id": e2eeCh.ID,
		"encrypted":  "true",
	})
	assertAPIErrorCode(t, rec, http.StatusRequestEntityTooLarge, "attachment_too_large")

	// 6. Valid encrypted multipart upload to E2EE channel (passing decoy key field to verify zero leakage).
	rec = uploadMultipartAttachment(t, env.handler, aliceE2EEAuth, "secret.enc", ciphertext, map[string]string{
		"channel_id":     e2eeCh.ID,
		"encrypted":      "true",
		"decryption_key": dummyKey,
	})
	if rec.Code != http.StatusCreated {
		t.Fatalf("valid encrypted upload: got %d, want 201 (%s)", rec.Code, rec.Body.String())
	}
	if strings.Contains(rec.Body.String(), dummyKey) {
		t.Fatal("response body must never echo client key material")
	}
	var rawJSON map[string]any
	if err := json.Unmarshal(rec.Body.Bytes(), &rawJSON); err != nil {
		t.Fatal(err)
	}
	if _, hasThumbURL := rawJSON["thumb_url"]; !hasThumbURL {
		t.Fatalf("expected thumb_url key to be retained as empty string for compatibility: %s", rec.Body.String())
	}
	var encAtt attachmentResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &encAtt); err != nil {
		t.Fatal(err)
	}
	if !encAtt.Encrypted || encAtt.MIMEType != attachments.EncryptedMIMEType || encAtt.Width != 0 || encAtt.Height != 0 || encAtt.ThumbURL != "" {
		t.Fatalf("unexpected encrypted upload response: %+v", encAtt)
	}

	// Bind encrypted blob to a message in the E2EE channel (empty body allowed).
	bindBody := `{"client_msg_id":"33333333-3333-4333-8333-000000000001","body":"","attachment_ids":["` + encAtt.ID + `"]}`
	req := httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+e2eeCh.ID+"/messages", strings.NewReader(bindBody))
	req.Header.Set("Authorization", aliceE2EEAuth)
	req.Header.Set("Content-Type", "application/json")
	rec = httptest.NewRecorder()
	env.handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusCreated {
		t.Fatalf("bind encrypted attachment to E2EE channel: got %d, want 201 (%s)", rec.Code, rec.Body.String())
	}

	// 7. ACL-denied user (bob) -> 403.
	req = httptest.NewRequest(http.MethodGet, encAtt.URL, nil)
	req.Header.Set("Authorization", bobAuth)
	rec = httptest.NewRecorder()
	env.handler.ServeHTTP(rec, req)
	assertAPIErrorCode(t, rec, http.StatusForbidden, "forbidden")

	// 8. Password-room non-member (charlie with token for Plain) -> 403.
	req = httptest.NewRequest(http.MethodGet, encAtt.URL, nil)
	req.Header.Set("Authorization", charliePlainAuth)
	rec = httptest.NewRecorder()
	env.handler.ServeHTTP(rec, req)
	assertAPIErrorCode(t, rec, http.StatusForbidden, "forbidden")

	// 9. Authorized member (charlie in E2EE room) gets exact ciphertext with strict headers.
	req = httptest.NewRequest(http.MethodGet, encAtt.URL, nil)
	req.Header.Set("Authorization", charlieE2EEAuth)
	rec = httptest.NewRecorder()
	env.handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("authorized encrypted download: got %d, want 200 (%s)", rec.Code, rec.Body.String())
	}
	if !bytes.Equal(rec.Body.Bytes(), ciphertext) {
		t.Fatal("downloaded ciphertext does not match uploaded bytes")
	}
	if got := rec.Header().Get("Content-Type"); got != attachments.EncryptedMIMEType {
		t.Fatalf("Content-Type = %q, want %q", got, attachments.EncryptedMIMEType)
	}
	if got := rec.Header().Get("Content-Disposition"); got != `attachment; filename="`+encAtt.ID+`.enc"` {
		t.Fatalf("Content-Disposition = %q, want attachment filename %s.enc", got, encAtt.ID)
	}
	if got := rec.Header().Get("X-Content-Type-Options"); got != "nosniff" {
		t.Fatalf("X-Content-Type-Options = %q, want nosniff", got)
	}
	if got := rec.Header().Get("Content-Security-Policy"); got != "default-src 'none'" {
		t.Fatalf("Content-Security-Policy = %q, want default-src 'none'", got)
	}
	if got := rec.Header().Get("Cache-Control"); got != "private, no-store" {
		t.Fatalf("Cache-Control = %q, want private, no-store", got)
	}
	etag := rec.Header().Get("ETag")
	if etag == "" {
		t.Fatal("expected non-empty ETag on encrypted download")
	}

	// Conditional GET -> 304.
	condReq := httptest.NewRequest(http.MethodGet, encAtt.URL, nil)
	condReq.Header.Set("Authorization", charlieE2EEAuth)
	condReq.Header.Set("If-None-Match", etag)
	condRec := httptest.NewRecorder()
	env.handler.ServeHTTP(condRec, condReq)
	if condRec.Code != http.StatusNotModified {
		t.Fatalf("If-None-Match encrypted download: got %d, want 304", condRec.Code)
	}

	// Thumbnail variant -> 404 variant_unavailable.
	thumbReq := httptest.NewRequest(http.MethodGet, encAtt.URL+"?variant=thumb", nil)
	thumbReq.Header.Set("Authorization", charlieE2EEAuth)
	thumbRec := httptest.NewRecorder()
	env.handler.ServeHTTP(thumbRec, thumbReq)
	assertAPIErrorCode(t, thumbRec, http.StatusNotFound, "variant_unavailable")

	// 10. Raw application/octet-stream upload with query params.
	rawReq := httptest.NewRequest(http.MethodPost, "/api/v1/attachments?channel_id="+e2eeCh.ID+"&encrypted=true", bytes.NewReader(ciphertext))
	rawReq.Header.Set("Authorization", aliceE2EEAuth)
	rawReq.Header.Set("Content-Type", attachments.EncryptedMIMEType)
	rawRec := httptest.NewRecorder()
	env.handler.ServeHTTP(rawRec, rawReq)
	if rawRec.Code != http.StatusCreated {
		t.Fatalf("raw encrypted upload: got %d, want 201 (%s)", rawRec.Code, rawRec.Body.String())
	}

	// 11. Binding an encrypted attachment to a non-E2EE channel fails closed with 409.
	unboundEncID := attachments.NewID()
	if _, err := env.attachments.Put(context.Background(), attachments.Metadata{
		ID:               unboundEncID,
		MIMEType:         attachments.EncryptedMIMEType,
		SizeBytes:        int64(len(ciphertext)),
		ETag:             `"enc-etag"`,
		UploaderIdentity: "alice",
		Encrypted:        true,
	}, ciphertext, nil); err != nil {
		t.Fatalf("seed unbound encrypted attachment: %v", err)
	}
	mismatchBody := `{"client_msg_id":"33333333-3333-4333-8333-000000000002","body":"mismatch","attachment_ids":["` + unboundEncID + `"]}`
	req = httptest.NewRequest(http.MethodPost, "/api/v1/channels/"+plainCh.ID+"/messages", strings.NewReader(mismatchBody))
	req.Header.Set("Authorization", alicePlainAuth)
	req.Header.Set("Content-Type", "application/json")
	rec = httptest.NewRecorder()
	env.handler.ServeHTTP(rec, req)
	assertAPIErrorCode(t, rec, http.StatusConflict, "encrypted_attachment_channel_mismatch")

	// 12. Encrypted DM upload + bind + authorized participant download (200) + third-party (403).
	rec = uploadMultipartAttachment(t, env.handler, alicePlainAuth, "dm.enc", ciphertext, map[string]string{
		"recipient_identity": "bob",
		"encrypted":          "true",
	})
	if rec.Code != http.StatusCreated {
		t.Fatalf("encrypted DM upload: got %d, want 201 (%s)", rec.Code, rec.Body.String())
	}
	var dmEnc attachmentResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &dmEnc); err != nil {
		t.Fatal(err)
	}
	dmBind := `{"client_msg_id":"33333333-3333-4333-8333-000000000003","body":"","attachment_ids":["` + dmEnc.ID + `"]}`
	req = httptest.NewRequest(http.MethodPost, "/api/v1/direct-messages/bob", strings.NewReader(dmBind))
	req.Header.Set("Authorization", alicePlainAuth)
	req.Header.Set("Content-Type", "application/json")
	rec = httptest.NewRecorder()
	env.handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusCreated {
		t.Fatalf("bind encrypted DM attachment: got %d, want 201 (%s)", rec.Code, rec.Body.String())
	}

	// Bob (recipient) -> 200 with exact ciphertext.
	req = httptest.NewRequest(http.MethodGet, dmEnc.URL, nil)
	req.Header.Set("Authorization", bobAuth)
	rec = httptest.NewRecorder()
	env.handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || !bytes.Equal(rec.Body.Bytes(), ciphertext) {
		t.Fatalf("bob encrypted DM download: status=%d match=%v", rec.Code, bytes.Equal(rec.Body.Bytes(), ciphertext))
	}

	// Charlie (third party) -> 403.
	req = httptest.NewRequest(http.MethodGet, dmEnc.URL, nil)
	req.Header.Set("Authorization", charliePlainAuth)
	rec = httptest.NewRecorder()
	env.handler.ServeHTTP(rec, req)
	assertAPIErrorCode(t, rec, http.StatusForbidden, "forbidden")
}

func TestAttachmentDefaultThumbMaxDim1024RoundTrip(t *testing.T) {
	now := time.Date(2026, 12, 25, 12, 0, 0, 0, time.UTC)
	attStore, err := attachments.NewLocalDiskStore(t.TempDir(), attachments.StoreOptions{
		OrphanTTL: time.Hour,
		Now:       func() time.Time { return now },
	})
	if err != nil {
		t.Fatalf("NewLocalDiskStore: %v", err)
	}
	cfg := config.Config{
		GuestDirectMessages:   true,
		ListenAddr:            ":0",
		LiveKitURL:            "ws://localhost:7880",
		LiveKitAPIKey:         "devkey",
		LiveKitAPISecret:      "secret-test-key",
		ServerName:            "Mumbo",
		ServerVersion:         "0.1.0",
		ProtocolVersion:       "1",
		TokenTTL:              time.Hour,
		AttachmentMaxBytes:    10 << 20,
		AttachmentThumbMaxDim: 0, // falls back to 1024 default
	}
	chStore := channel.NewStore()
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	h := NewHandlerWithOptions(
		cfg,
		chStore,
		minter,
		minter,
		slog.New(slog.NewTextHandler(io.Discard, nil)),
		WithMessageStore(message.NewMemoryStore()),
		WithAttachmentStore(attStore),
	)
	aliceAuth := mintBearerForTest(t, minter, "alice", "mumbo-root")

	rec := uploadMultipartAttachment(t, h, aliceAuth, "wide.png", makeSamplePNG(t, 1600, 800), nil)
	if rec.Code != http.StatusCreated {
		t.Fatalf("upload 1600x800 png: got %d (%s)", rec.Code, rec.Body.String())
	}
	var uploaded attachmentResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &uploaded); err != nil {
		t.Fatalf("decode upload response: %v", err)
	}
	dlReq := httptest.NewRequest(http.MethodGet, uploaded.ThumbURL, nil)
	dlReq.Header.Set("Authorization", aliceAuth)
	dlRec := httptest.NewRecorder()
	h.ServeHTTP(dlRec, dlReq)
	if dlRec.Code != http.StatusOK {
		t.Fatalf("download thumb: got %d (%s)", dlRec.Code, dlRec.Body.String())
	}
	etag := dlRec.Header().Get("ETag")
	if etag == "" {
		t.Fatal("expected non-empty ETag header")
	}
	thumbCfg, err := png.DecodeConfig(bytes.NewReader(dlRec.Body.Bytes()))
	if err != nil {
		t.Fatalf("decode thumb png: %v", err)
	}
	if thumbCfg.Width != 1024 || thumbCfg.Height != 512 {
		t.Fatalf("default thumb dims = %dx%d, want 1024x512", thumbCfg.Width, thumbCfg.Height)
	}
	condReq := httptest.NewRequest(http.MethodGet, uploaded.ThumbURL, nil)
	condReq.Header.Set("Authorization", aliceAuth)
	condReq.Header.Set("If-None-Match", etag)
	condRec := httptest.NewRecorder()
	h.ServeHTTP(condRec, condReq)
	if condRec.Code != http.StatusNotModified {
		t.Fatalf("conditional GET ETag: got %d, want 304", condRec.Code)
	}
}
