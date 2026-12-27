package api

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	"github.com/mumbo-org/mumbo/server/internal/audit"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/profile"
)

func testPNGBytes() []byte {
	return append([]byte{0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A}, []byte("raw-png-data-0123456789")...)
}

func testJPEGBytes() []byte {
	return append([]byte{0xFF, 0xD8, 0xFF, 0xE0}, []byte("raw-jpeg-data-0123456789")...)
}

func testWebPBytes() []byte {
	out := make([]byte, 0, 24)
	out = append(out, []byte("RIFF")...)
	out = append(out, 0x14, 0x00, 0x00, 0x00)
	out = append(out, []byte("WEBP")...)
	out = append(out, []byte("VP8 ")...)
	out = append(out, []byte("raw-webp")...)
	return out
}

func newProfileTestEnv(t *testing.T, maxAvatarBytes int64) (http.Handler, *livekit.Minter, profile.ProfileStore, audit.Store) {
	t.Helper()

	store := channel.NewStore()
	cfg := config.Config{
		ListenAddr:          ":0",
		LiveKitURL:          "ws://localhost:7880",
		LiveKitAPIKey:       testAPIKey,
		LiveKitAPISecret:    testAPISecret,
		ServerName:          "Mumbo Profile Test",
		ServerVersion:       "0.1.0",
		ProtocolVersion:     "1",
		TokenTTL:            2 * time.Hour,
		AdminEnabled:        true,
		AdminBootstrapToken: "bootstrap-secret-318",
		AvatarMaxBytes:      maxAvatarBytes,
	}
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}

	sessStore := &roleSessionStore{sessions: map[string]adminauth.Session{
		"viewer-sess": {
			ID:         "viewer-sess",
			Subject:    "viewer-sam",
			Role:       adminauth.RoleViewer,
			AuthMethod: adminauth.AuthMethodSession,
			CSRFToken:  "viewer-csrf",
			ExpiresAt:  time.Now().Add(time.Hour),
		},
		"mod-sess": {
			ID:         "mod-sess",
			Subject:    "mod-alice",
			Role:       adminauth.RoleModerator,
			AuthMethod: adminauth.AuthMethodSession,
			CSRFToken:  "mod-csrf",
			ExpiresAt:  time.Now().Add(time.Hour),
		},
	}}
	adminSvc, err := adminauth.NewService(adminauth.Options{
		BootstrapToken: cfg.AdminBootstrapToken,
		Store:          sessStore,
		CookiePath:     adminauth.SharedCookiePath,
	})
	if err != nil {
		t.Fatalf("adminauth.NewService: %v", err)
	}

	profStore := profile.NewMemoryProfileStore()
	avatarStorage, err := profile.NewFileAvatarStorage(filepath.Join(t.TempDir(), "avatars"), maxAvatarBytes)
	if err != nil {
		t.Fatalf("NewFileAvatarStorage: %v", err)
	}
	auditStore := audit.NewMemoryStore()

	h := NewHandlerWithOptions(
		cfg, store, minter, minter, nil,
		WithAdminService(adminSvc),
		WithProfileStore(profStore),
		WithAvatarStorage(avatarStorage),
		WithAuditStore(auditStore),
	)
	return h, minter, profStore, auditStore
}

func mintTestUserToken(t *testing.T, minter *livekit.Minter, identity string) string {
	t.Helper()
	res, err := minter.MintJoinToken(livekit.TokenRequest{
		Identity:    identity,
		DisplayName: identity,
		RoomName:    "mumbo-root",
	})
	if err != nil {
		t.Fatalf("MintJoinToken(%s): %v", identity, err)
	}
	return res.Token
}

func TestUserProfileGetPatchAndBioSanitization(t *testing.T) {
	h, minter, _, _ := newProfileTestEnv(t, 1024)
	aliceToken := mintTestUserToken(t, minter, "alice")
	bobToken := mintTestUserToken(t, minter, "bob")

	// Unauthenticated GET rejected with 401.
	req := httptest.NewRequest(http.MethodGet, "/api/v1/users/alice/profile", nil)
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("unauth GET profile: want 401, got %d", rec.Code)
	}

	// Authenticated PATCH updates own profile.
	body := `{"display_name":"Alice L.","bio":"Voice engineer\nLoves Opus"}`
	req = httptest.NewRequest(http.MethodPatch, "/api/v1/users/alice/profile", strings.NewReader(body))
	req.Header.Set("Authorization", "Bearer "+aliceToken)
	req.Header.Set("Content-Type", "application/json")
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("PATCH own profile: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}
	var got profile.Profile
	if err := json.Unmarshal(rec.Body.Bytes(), &got); err != nil {
		t.Fatalf("decode profile: %v", err)
	}
	if got.UserID != "alice" || got.DisplayName != "Alice L." || got.Bio != "Voice engineer\nLoves Opus" || got.HasAvatar {
		t.Fatalf("unexpected profile: %+v", got)
	}

	// Bob can read Alice's profile, but cannot PATCH Alice's profile.
	req = httptest.NewRequest(http.MethodGet, "/api/v1/users/alice/profile", nil)
	req.Header.Set("Authorization", "Bearer "+bobToken)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("GET other profile: want 200, got %d", rec.Code)
	}

	req = httptest.NewRequest(http.MethodPatch, "/api/v1/users/alice/profile", strings.NewReader(`{"bio":"hijacked"}`))
	req.Header.Set("Authorization", "Bearer "+bobToken)
	req.Header.Set("Content-Type", "application/json")
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusForbidden {
		t.Fatalf("cross-user PATCH profile: want 403, got %d", rec.Code)
	}

	// Raw HTML in bio is rejected with 400.
	req = httptest.NewRequest(http.MethodPatch, "/api/v1/users/alice/profile", strings.NewReader(`{"bio":"<script>alert(1)</script>"}`))
	req.Header.Set("Authorization", "Bearer "+aliceToken)
	req.Header.Set("Content-Type", "application/json")
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusBadRequest {
		t.Fatalf("HTML bio PATCH: want 400, got %d (%s)", rec.Code, rec.Body.String())
	}

	// Oversized bio rejected with 413.
	tooBig, _ := json.Marshal(map[string]string{"bio": strings.Repeat("x", profile.MaxBioBytes+1)})
	req = httptest.NewRequest(http.MethodPatch, "/api/v1/users/alice/profile", bytes.NewReader(tooBig))
	req.Header.Set("Authorization", "Bearer "+aliceToken)
	req.Header.Set("Content-Type", "application/json")
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusRequestEntityTooLarge {
		t.Fatalf("oversized bio PATCH: want 413, got %d (%s)", rec.Code, rec.Body.String())
	}
}

func TestUserAvatarUploadValidationETagAndDelete(t *testing.T) {
	h, minter, _, _ := newProfileTestEnv(t, 128)
	aliceToken := mintTestUserToken(t, minter, "alice")
	bobToken := mintTestUserToken(t, minter, "bob")

	// Reject unsupported media type (SVG).
	req := httptest.NewRequest(http.MethodPut, "/api/v1/users/alice/avatar", strings.NewReader(`<svg xmlns="http://www.w3.org/2000/svg"></svg>`))
	req.Header.Set("Authorization", "Bearer "+aliceToken)
	req.Header.Set("Content-Type", "image/svg+xml")
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusUnsupportedMediaType {
		t.Fatalf("SVG avatar upload: want 415, got %d (%s)", rec.Code, rec.Body.String())
	}

	// Reject oversized payload (> 128 bytes).
	oversized := append(testPNGBytes(), bytes.Repeat([]byte{'A'}, 200)...)
	req = httptest.NewRequest(http.MethodPut, "/api/v1/users/alice/avatar", bytes.NewReader(oversized))
	req.Header.Set("Authorization", "Bearer "+aliceToken)
	req.Header.Set("Content-Type", "image/png")
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusRequestEntityTooLarge {
		t.Fatalf("oversized avatar upload: want 413, got %d (%s)", rec.Code, rec.Body.String())
	}

	// Reject cross-user avatar upload.
	req = httptest.NewRequest(http.MethodPut, "/api/v1/users/alice/avatar", bytes.NewReader(testPNGBytes()))
	req.Header.Set("Authorization", "Bearer "+bobToken)
	req.Header.Set("Content-Type", "image/png")
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusForbidden {
		t.Fatalf("cross-user avatar upload: want 403, got %d", rec.Code)
	}

	// Upload PNG, JPEG, WebP and verify exact bytes (zero transcoding) + ETag + 304.
	for _, tc := range []struct {
		name string
		data []byte
		mime string
	}{
		{"png", testPNGBytes(), "image/png"},
		{"jpeg", testJPEGBytes(), "image/jpeg"},
		{"webp", testWebPBytes(), "image/webp"},
	} {
		req = httptest.NewRequest(http.MethodPut, "/api/v1/users/alice/avatar", bytes.NewReader(tc.data))
		req.Header.Set("Authorization", "Bearer "+aliceToken)
		req.Header.Set("Content-Type", tc.mime)
		rec = httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		if rec.Code != http.StatusOK {
			t.Fatalf("PUT %s avatar: want 200, got %d (%s)", tc.name, rec.Code, rec.Body.String())
		}
		wantETag := profile.FormatHTTPETag(profile.ComputeETag(tc.data))
		if gotETag := rec.Header().Get("ETag"); gotETag != wantETag {
			t.Fatalf("PUT %s ETag: want %q, got %q", tc.name, wantETag, gotETag)
		}

		// GET returns exact raw bytes and ETag.
		req = httptest.NewRequest(http.MethodGet, "/api/v1/users/alice/avatar", nil)
		req.Header.Set("Authorization", "Bearer "+bobToken)
		rec = httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		if rec.Code != http.StatusOK {
			t.Fatalf("GET %s avatar: want 200, got %d", tc.name, rec.Code)
		}
		if rec.Header().Get("Content-Type") != tc.mime {
			t.Fatalf("GET %s Content-Type: want %q, got %q", tc.name, tc.mime, rec.Header().Get("Content-Type"))
		}
		if rec.Header().Get("ETag") != wantETag {
			t.Fatalf("GET %s ETag: want %q, got %q", tc.name, wantETag, rec.Header().Get("ETag"))
		}
		if !bytes.Equal(rec.Body.Bytes(), tc.data) {
			t.Fatalf("GET %s avatar bytes modified (expected zero transcoding)", tc.name)
		}

		// GET with matching If-None-Match returns 304 Not Modified with empty body.
		req = httptest.NewRequest(http.MethodGet, "/api/v1/users/alice/avatar", nil)
		req.Header.Set("Authorization", "Bearer "+bobToken)
		req.Header.Set("If-None-Match", wantETag)
		rec = httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		if rec.Code != http.StatusNotModified {
			t.Fatalf("GET %s If-None-Match: want 304, got %d", tc.name, rec.Code)
		}
		if rec.Body.Len() != 0 {
			t.Fatalf("GET %s 304 expected empty body, got %d bytes", tc.name, rec.Body.Len())
		}
		if rec.Header().Get("ETag") != wantETag {
			t.Fatalf("GET %s 304 ETag: want %q, got %q", tc.name, wantETag, rec.Header().Get("ETag"))
		}
	}

	// Profile reflects uploaded avatar metadata.
	req = httptest.NewRequest(http.MethodGet, "/api/v1/users/alice/profile", nil)
	req.Header.Set("Authorization", "Bearer "+aliceToken)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	var prof profile.Profile
	if err := json.Unmarshal(rec.Body.Bytes(), &prof); err != nil {
		t.Fatalf("decode profile: %v", err)
	}
	if !prof.HasAvatar || prof.AvatarMimeType != "image/webp" || prof.AvatarETag != profile.ComputeETag(testWebPBytes()) {
		t.Fatalf("unexpected profile avatar metadata: %+v", prof)
	}

	// DELETE clears avatar and subsequent GET returns 404.
	req = httptest.NewRequest(http.MethodDelete, "/api/v1/users/alice/avatar", nil)
	req.Header.Set("Authorization", "Bearer "+aliceToken)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusNoContent {
		t.Fatalf("DELETE avatar: want 204, got %d", rec.Code)
	}

	req = httptest.NewRequest(http.MethodGet, "/api/v1/users/alice/avatar", nil)
	req.Header.Set("Authorization", "Bearer "+aliceToken)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusNotFound {
		t.Fatalf("GET deleted avatar: want 404, got %d", rec.Code)
	}
}

func TestAdminResetTargetUserBioLeavesCallerUntouchedAndWritesRedactedAudit(t *testing.T) {
	h, minter, profStore, auditStore := newProfileTestEnv(t, 1024)
	ctx := context.Background()

	// Seed BOTH the moderator caller ("mod-alice") and the target ("target-bob") with distinct bios.
	callerBio := "Moderator Alice personal bio - MUST NOT BE WIPED"
	targetBio := "Target Bob abusive bio secret-content-9999"
	if _, err := profStore.Patch(ctx, "mod-alice", profile.PatchInput{Bio: &callerBio}); err != nil {
		t.Fatalf("seed mod-alice bio: %v", err)
	}
	if _, err := profStore.Patch(ctx, "target-bob", profile.PatchInput{Bio: &targetBio}); err != nil {
		t.Fatalf("seed target-bob bio: %v", err)
	}

	// Viewer role must be rejected with 403.
	rec := doAdminRequest(t, h, http.MethodDelete, "/api/v1/admin/users/target-bob/bio", "viewer-sess", "viewer-csrf", map[string]any{"reason": "nope"})
	if rec.Code != http.StatusForbidden {
		t.Fatalf("viewer DELETE target bio: want 403, got %d (%s)", rec.Code, rec.Body.String())
	}

	// Moderator resets target-bob's bio with a reason containing a Bearer token to verify redaction.
	rec = doAdminRequest(
		t,
		h,
		http.MethodDelete,
		"/api/v1/admin/users/target-bob/bio",
		"mod-sess",
		"mod-csrf",
		map[string]any{"reason": "policy violation Bearer super-secret-token-value"},
	)
	if rec.Code != http.StatusOK {
		t.Fatalf("moderator DELETE target bio: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}

	var resp adminResetUserBioResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &resp); err != nil {
		t.Fatalf("decode reset response: %v", err)
	}
	if resp.UserID != "target-bob" || !resp.HadBio || resp.Profile.Bio != "" {
		t.Fatalf("unexpected reset response: %+v", resp)
	}

	// CRITICAL ASSERTION 1: Target's bio is cleared.
	targetTok := mintTestUserToken(t, minter, "target-bob")
	req := httptest.NewRequest(http.MethodGet, "/api/v1/users/target-bob/profile", nil)
	req.Header.Set("Authorization", "Bearer "+targetTok)
	getRec := httptest.NewRecorder()
	h.ServeHTTP(getRec, req)
	var targetProf profile.Profile
	if err := json.Unmarshal(getRec.Body.Bytes(), &targetProf); err != nil {
		t.Fatalf("decode target profile: %v", err)
	}
	if targetProf.Bio != "" {
		t.Fatalf("expected target-bob bio to be cleared, got %q", targetProf.Bio)
	}

	// CRITICAL ASSERTION 2: Caller's ("mod-alice") own bio is completely untouched!
	callerProf, err := profStore.Get(ctx, "mod-alice")
	if err != nil {
		t.Fatalf("get mod-alice profile: %v", err)
	}
	if callerProf.Bio != callerBio {
		t.Fatalf("REGRESSION: caller mod-alice bio was mutated! want %q, got %q", callerBio, callerProf.Bio)
	}

	// CRITICAL ASSERTION 3: Redacted audit entry written (never leaks raw bio or bearer token).
	page, err := auditStore.Query(ctx, audit.Query{Action: audit.ActionAdminUserBioReset})
	if err != nil {
		t.Fatalf("query audit store: %v", err)
	}
	if len(page.Entries) != 1 {
		t.Fatalf("expected 1 bio reset audit entry, got %d", len(page.Entries))
	}
	entry := page.Entries[0]
	if entry.Actor != "mod-alice" || entry.Role != "moderator" || entry.Target != "target-bob" || entry.Outcome != "success" {
		t.Fatalf("unexpected audit entry: %+v", entry)
	}
	if entry.Metadata["had_bio"] != true || entry.Metadata["bio_redacted"] != true {
		t.Fatalf("unexpected audit metadata: %+v", entry.Metadata)
	}
	rawAuditJSON, _ := json.Marshal(entry)
	if strings.Contains(string(rawAuditJSON), "secret-content-9999") {
		t.Fatalf("audit entry leaked target raw bio content: %s", string(rawAuditJSON))
	}
	if strings.Contains(string(rawAuditJSON), "super-secret-token-value") {
		t.Fatalf("audit entry leaked bearer token from reason: %s", string(rawAuditJSON))
	}
}
