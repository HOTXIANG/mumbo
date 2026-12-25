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

	"github.com/HOTXIANG/mumbo/server/internal/acl"
	"github.com/HOTXIANG/mumbo/server/internal/attachments"
	"github.com/HOTXIANG/mumbo/server/internal/channel"
	"github.com/HOTXIANG/mumbo/server/internal/config"
	"github.com/HOTXIANG/mumbo/server/internal/livekit"
	"github.com/HOTXIANG/mumbo/server/internal/message"
	"github.com/HOTXIANG/mumbo/server/internal/policy"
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
