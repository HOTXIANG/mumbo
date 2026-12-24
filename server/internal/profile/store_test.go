package profile

import (
	"bytes"
	"context"
	"errors"
	"path/filepath"
	"strings"
	"testing"
)

func samplePNG() []byte {
	return append([]byte{0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A}, []byte("fake-png-payload")...)
}

func sampleJPEG() []byte {
	return append([]byte{0xFF, 0xD8, 0xFF, 0xE0}, []byte("fake-jpeg-payload")...)
}

func sampleWebP() []byte {
	out := make([]byte, 0, 20)
	out = append(out, []byte("RIFF")...)
	out = append(out, 0x10, 0x00, 0x00, 0x00)
	out = append(out, []byte("WEBP")...)
	out = append(out, []byte("VP8 ")...)
	return out
}

func TestSanitizeBioRejectsHTMLAndControlChars(t *testing.T) {
	cleaned, err := SanitizeBio("  Hello\x00 world\r\nLine 2\t!  ")
	if err != nil {
		t.Fatalf("SanitizeBio valid: %v", err)
	}
	if cleaned != "Hello world\nLine 2\t!" {
		t.Fatalf("unexpected cleaned bio: %q", cleaned)
	}

	// Empty bio is allowed.
	empty, err := SanitizeBio("   ")
	if err != nil || empty != "" {
		t.Fatalf("expected empty bio to succeed, got %q, err=%v", empty, err)
	}

	// Oversized bio rejected.
	if _, err := SanitizeBio(strings.Repeat("a", MaxBioBytes+1)); !errors.Is(err, ErrBioTooLarge) {
		t.Fatalf("expected ErrBioTooLarge, got %v", err)
	}

	// Raw HTML and dangerous schemes rejected.
	for _, bad := range []string{
		"<script>alert(1)</script>",
		"hi <img src=x onerror=alert(1)>",
		"<b>bold</b>",
		"<!-- comment -->",
		"click javascript:alert(1)",
		"data:text/html,<svg>",
	} {
		if _, err := SanitizeBio(bad); !errors.Is(err, ErrInvalidInput) {
			t.Fatalf("expected ErrInvalidInput for %q, got %v", bad, err)
		}
	}
}

func TestDetectAvatarContentTypeAndETag(t *testing.T) {
	cases := []struct {
		name string
		data []byte
		want string
	}{
		{"png", samplePNG(), "image/png"},
		{"jpeg", sampleJPEG(), "image/jpeg"},
		{"webp", sampleWebP(), "image/webp"},
	}
	for _, tc := range cases {
		got, err := DetectAvatarContentType(tc.data)
		if err != nil || got != tc.want {
			t.Fatalf("%s: want %q, got %q (err=%v)", tc.name, tc.want, got, err)
		}
	}

	for _, bad := range [][]byte{
		[]byte("<svg xmlns='http://www.w3.org/2000/svg'></svg>"),
		[]byte("GIF89a..."),
		[]byte("<html><body>nope</body></html>"),
		[]byte("RIFF\x00\x00\x00\x00WAVE"),
	} {
		if _, err := DetectAvatarContentType(bad); !errors.Is(err, ErrUnsupportedMediaType) {
			t.Fatalf("expected ErrUnsupportedMediaType for %q, got %v", string(bad), err)
		}
	}

	etag := ComputeETag(samplePNG())
	if len(etag) != 64 {
		t.Fatalf("expected 64-char sha256 hex etag, got %q", etag)
	}
	if !MatchesIfNoneMatch(FormatHTTPETag(etag), etag) {
		t.Fatal("expected exact strong ETag match")
	}
	if !MatchesIfNoneMatch(`W/`+FormatHTTPETag(etag), etag) {
		t.Fatal("expected weak ETag match")
	}
	if !MatchesIfNoneMatch(`"other", `+FormatHTTPETag(etag), etag) {
		t.Fatal("expected comma-separated ETag match")
	}
	if !MatchesIfNoneMatch("*", etag) {
		t.Fatal("expected wildcard ETag match")
	}
	if MatchesIfNoneMatch(`"deadbeef"`, etag) {
		t.Fatal("unexpected ETag match")
	}
}

func TestJSONFileProfileStorePersistenceAndIsolatedResetBio(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "profiles.json")
	store, err := NewJSONFileProfileStore(path)
	if err != nil {
		t.Fatalf("NewJSONFileProfileStore: %v", err)
	}

	aliceBio := "Alice bio"
	bobBio := "Bob bio"
	if _, err := store.Patch(ctx, "alice", PatchInput{Bio: &aliceBio}); err != nil {
		t.Fatalf("patch alice: %v", err)
	}
	if _, err := store.Patch(ctx, "bob", PatchInput{Bio: &bobBio}); err != nil {
		t.Fatalf("patch bob: %v", err)
	}

	res, err := store.ResetBio(ctx, "bob")
	if err != nil {
		t.Fatalf("ResetBio bob: %v", err)
	}
	if !res.HadBio || res.PreviousBioBytes != len(bobBio) || res.Profile.Bio != "" {
		t.Fatalf("unexpected ResetBio result: %+v", res)
	}

	// Reopen from disk and verify bob's bio is empty while alice's bio is untouched.
	reopened, err := NewJSONFileProfileStore(path)
	if err != nil {
		t.Fatalf("reopen JSONFileProfileStore: %v", err)
	}
	alice, err := reopened.Get(ctx, "alice")
	if err != nil || alice.Bio != aliceBio {
		t.Fatalf("expected alice bio %q untouched, got %+v (err=%v)", aliceBio, alice, err)
	}
	bob, err := reopened.Get(ctx, "bob")
	if err != nil || bob.Bio != "" {
		t.Fatalf("expected bob bio cleared, got %+v (err=%v)", bob, err)
	}
}

func TestFileAvatarStorageRoundTripAndLimits(t *testing.T) {
	ctx := context.Background()
	dir := filepath.Join(t.TempDir(), "avatars")
	storage, err := NewFileAvatarStorage(dir, 64)
	if err != nil {
		t.Fatalf("NewFileAvatarStorage: %v", err)
	}

	png := samplePNG()
	meta, err := storage.Put(ctx, "alice", png, "image/png")
	if err != nil {
		t.Fatalf("Put png: %v", err)
	}
	if meta.ContentType != "image/png" || meta.ETag != ComputeETag(png) || meta.SizeBytes != int64(len(png)) {
		t.Fatalf("unexpected meta: %+v", meta)
	}

	// Mismatched claimed Content-Type rejected.
	if _, err := storage.Put(ctx, "alice", png, "image/jpeg"); !errors.Is(err, ErrUnsupportedMediaType) {
		t.Fatalf("expected ErrUnsupportedMediaType for mismatched content-type, got %v", err)
	}

	// Oversized payload rejected.
	bigPNG := append(samplePNG(), bytes.Repeat([]byte{'x'}, 100)...)
	if _, err := storage.Put(ctx, "alice", bigPNG, "image/png"); !errors.Is(err, ErrAvatarTooLarge) {
		t.Fatalf("expected ErrAvatarTooLarge, got %v", err)
	}

	// Round-trip returns exact raw bytes (zero transcoding).
	obj, err := storage.Get(ctx, "alice")
	if err != nil {
		t.Fatalf("Get: %v", err)
	}
	if !bytes.Equal(obj.Data, png) || obj.ContentType != "image/png" || obj.ETag != meta.ETag {
		t.Fatalf("unexpected avatar object: %+v", obj)
	}

	// Delete removes avatar cleanly and is idempotent.
	if err := storage.Delete(ctx, "alice"); err != nil {
		t.Fatalf("Delete: %v", err)
	}
	if err := storage.Delete(ctx, "alice"); err != nil {
		t.Fatalf("second Delete should be idempotent: %v", err)
	}
	if _, err := storage.Get(ctx, "alice"); !errors.Is(err, ErrAvatarNotFound) {
		t.Fatalf("expected ErrAvatarNotFound after delete, got %v", err)
	}
}
