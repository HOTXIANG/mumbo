package attachments

import (
	"bytes"
	"context"
	"errors"
	"io"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestProcessEncryptedBlobValidOpaqueCiphertext(t *testing.T) {
	// Arbitrary high-entropy opaque ciphertext that is not a valid image format.
	ciphertext := []byte{
		0x4d, 0x55, 0x4d, 0x42, 0x01, 0x9f, 0xe3, 0x2c,
		0xa1, 0x00, 0x7b, 0xd4, 0x58, 0x11, 0xfe, 0x62,
		0x0c, 0x89, 0x3a, 0x77, 0xb5, 0xef, 0x20, 0x44,
	}

	got1, err := ProcessEncryptedBlob(ciphertext, 1024)
	if err != nil {
		t.Fatalf("ProcessEncryptedBlob: %v", err)
	}
	if got1.MIMEType != EncryptedMIMEType {
		t.Fatalf("MIMEType = %q, want %q", got1.MIMEType, EncryptedMIMEType)
	}
	if got1.ThumbMIMEType != "" || got1.ThumbETag != "" || len(got1.Thumb) != 0 {
		t.Fatalf("expected empty thumbnail fields, got %+v", got1)
	}
	if got1.Width != 0 || got1.Height != 0 || got1.ThumbWidth != 0 || got1.ThumbHeight != 0 {
		t.Fatalf("expected zero dimensions, got %dx%d thumb %dx%d", got1.Width, got1.Height, got1.ThumbWidth, got1.ThumbHeight)
	}
	if !bytes.Equal(got1.Original, ciphertext) {
		t.Fatal("ciphertext was altered during ProcessEncryptedBlob")
	}
	if got1.ETag == "" {
		t.Fatal("expected non-empty deterministic ETag")
	}

	// Deterministic ETag on identical bytes.
	got2, err := ProcessEncryptedBlob(ciphertext, 1024)
	if err != nil {
		t.Fatalf("second ProcessEncryptedBlob: %v", err)
	}
	if got1.ETag != got2.ETag {
		t.Fatalf("ETag not deterministic: %q != %q", got1.ETag, got2.ETag)
	}

	// Extension mapping for encrypted blobs.
	if ext := ExtensionForMIME(EncryptedMIMEType); ext != "enc" {
		t.Fatalf("ExtensionForMIME(%q) = %q, want enc", EncryptedMIMEType, ext)
	}

	// Exact maxBytes boundary succeeds.
	if _, err := ProcessEncryptedBlob(ciphertext, int64(len(ciphertext))); err != nil {
		t.Fatalf("exact maxBytes should succeed: %v", err)
	}
}

func TestProcessEncryptedBlobRejectsEmptyOversizedAndPlaintextMagic(t *testing.T) {
	if _, err := ProcessEncryptedBlob(nil, 1024); !errors.Is(err, ErrInvalidEncryptedBlob) {
		t.Fatalf("nil payload: got %v, want ErrInvalidEncryptedBlob", err)
	}
	if _, err := ProcessEncryptedBlob([]byte{}, 1024); !errors.Is(err, ErrInvalidEncryptedBlob) {
		t.Fatalf("empty payload: got %v, want ErrInvalidEncryptedBlob", err)
	}

	oversized := bytes.Repeat([]byte{0xaa, 0xbb}, 16)
	if _, err := ProcessEncryptedBlob(oversized, 10); !errors.Is(err, ErrTooLarge) {
		t.Fatalf("oversized payload: got %v, want ErrTooLarge", err)
	}

	cases := []struct {
		name string
		data []byte
	}{
		{name: "png", data: []byte{0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d}},
		{name: "jpeg", data: []byte{0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 'J', 'F', 'I', 'F'}},
		{name: "gif87a", data: []byte("GIF87a\x01\x00\x01\x00\x00\x00\x00;")},
		{name: "gif89a", data: []byte("GIF89a\x01\x00\x01\x00\x00\x00\x00;")},
		{name: "webp", data: []byte("RIFF\x24\x00\x00\x00WEBPVP8 ")},
		{name: "svg", data: []byte(`<svg xmlns="http://www.w3.org/2000/svg"></svg>`)},
		{name: "svg-leading-ws", data: []byte("  \n\t<SVG width='10'></SVG>")},
		{name: "xml-bom", data: append([]byte{0xef, 0xbb, 0xbf}, []byte(`<?xml version="1.0"?><svg/>`)...)},
		{name: "doctype", data: []byte(`<!DOCTYPE html><html></html>`)},
		{name: "html", data: []byte(`<html><body>plaintext</body></html>`)},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := ProcessEncryptedBlob(tc.data, 1024); !errors.Is(err, ErrInvalidEncryptedBlob) {
				t.Fatalf("%s: got %v, want ErrInvalidEncryptedBlob", tc.name, err)
			}
		})
	}
}

func TestStoresHandleEncryptedBlobWithoutThumb(t *testing.T) {
	ctx := context.Background()
	now := time.Date(2026, 12, 25, 1, 0, 0, 0, time.UTC)
	ciphertext := bytes.Repeat([]byte{0xde, 0xad, 0xbe, 0xef, 0x01, 0x23}, 16) // 96 bytes
	processed, err := ProcessEncryptedBlob(ciphertext, 1024)
	if err != nil {
		t.Fatalf("ProcessEncryptedBlob: %v", err)
	}

	buildMeta := func() Metadata {
		return Metadata{
			ID:               NewID(),
			MIMEType:         processed.MIMEType,
			ThumbMIMEType:    processed.ThumbMIMEType,
			Width:            processed.Width,
			Height:           processed.Height,
			ThumbWidth:       processed.ThumbWidth,
			ThumbHeight:      processed.ThumbHeight,
			SizeBytes:        int64(len(processed.Original)),
			ThumbSizeBytes:   0,
			ETag:             processed.ETag,
			ThumbETag:        "",
			UploaderIdentity: "alice",
			Scope:            ScopeChannel,
			ChannelID:        "ch_e2ee",
			Encrypted:        true,
		}
	}

	t.Run("memory", func(t *testing.T) {
		store := NewMemoryStore(StoreOptions{
			OrphanTTL:        time.Hour,
			MaxUploaderBytes: int64(len(ciphertext)),
			MaxTotalBytes:    int64(len(ciphertext)),
			Now:              func() time.Time { return now },
		})
		meta := buildMeta()
		if _, err := store.Put(ctx, meta, processed.Original, nil); err != nil {
			t.Fatalf("Put encrypted: %v", err)
		}
		if _, _, err := store.Open(ctx, meta.ID, VariantThumb); !errors.Is(err, ErrVariantUnavailable) {
			t.Fatalf("Open(VariantThumb): got %v, want ErrVariantUnavailable", err)
		}
		gotMeta, rc, err := store.Open(ctx, meta.ID, VariantOriginal)
		if err != nil {
			t.Fatalf("Open(VariantOriginal): %v", err)
		}
		defer func() { _ = rc.Close() }()
		gotBytes, _ := io.ReadAll(rc)
		if !gotMeta.Encrypted || !bytes.Equal(gotBytes, ciphertext) {
			t.Fatalf("round-trip mismatch: encrypted=%v len=%d", gotMeta.Encrypted, len(gotBytes))
		}
		removed, err := store.CleanupOrphans(ctx, now.Add(2*time.Hour))
		if err != nil || removed != 1 {
			t.Fatalf("CleanupOrphans: removed=%d err=%v", removed, err)
		}
	})

	t.Run("local_disk", func(t *testing.T) {
		dir := t.TempDir()
		store, err := NewLocalDiskStore(dir, StoreOptions{
			OrphanTTL:        time.Hour,
			MaxUploaderBytes: int64(len(ciphertext)),
			MaxTotalBytes:    int64(len(ciphertext)),
			Now:              func() time.Time { return now },
		})
		if err != nil {
			t.Fatalf("NewLocalDiskStore: %v", err)
		}
		meta := buildMeta()
		if _, err := store.Put(ctx, meta, processed.Original, nil); err != nil {
			t.Fatalf("Put encrypted: %v", err)
		}
		thumbPath := filepath.Join(dir, meta.ID[4:6], meta.ID[6:8], meta.ID+".thumb")
		if _, err := os.Stat(thumbPath); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("expected no .thumb file on disk for encrypted blob, stat err=%v", err)
		}
		if _, _, err := store.Open(ctx, meta.ID, VariantThumb); !errors.Is(err, ErrVariantUnavailable) {
			t.Fatalf("Open(VariantThumb): got %v, want ErrVariantUnavailable", err)
		}
		gotMeta, rc, err := store.Open(ctx, meta.ID, VariantOriginal)
		if err != nil {
			t.Fatalf("Open(VariantOriginal): %v", err)
		}
		defer func() { _ = rc.Close() }()
		gotBytes, _ := io.ReadAll(rc)
		if !gotMeta.Encrypted || !bytes.Equal(gotBytes, ciphertext) {
			t.Fatalf("round-trip mismatch: encrypted=%v len=%d", gotMeta.Encrypted, len(gotBytes))
		}
		if err := store.Delete(ctx, meta.ID); err != nil {
			t.Fatalf("Delete encrypted: %v", err)
		}
	})

	t.Run("object_store", func(t *testing.T) {
		backend := &mockObjectBackend{objects: make(map[string][]byte)}
		store, err := NewObjectStore(backend, "enc-prefix", StoreOptions{
			OrphanTTL: time.Hour,
			Now:       func() time.Time { return now },
		})
		if err != nil {
			t.Fatalf("NewObjectStore: %v", err)
		}
		meta := buildMeta()
		if _, err := store.Put(ctx, meta, processed.Original, nil); err != nil {
			t.Fatalf("Put encrypted: %v", err)
		}
		keys, err := backend.ListKeys(ctx, "enc-prefix/")
		if err != nil {
			t.Fatalf("ListKeys: %v", err)
		}
		for _, k := range keys {
			if filepath.Ext(k) == ".thumb" {
				t.Fatalf("unexpected .thumb object written for encrypted blob: %s", k)
			}
		}
		if _, _, err := store.Open(ctx, meta.ID, VariantThumb); !errors.Is(err, ErrVariantUnavailable) {
			t.Fatalf("Open(VariantThumb): got %v, want ErrVariantUnavailable", err)
		}
		gotMeta, rc, err := store.Open(ctx, meta.ID, VariantOriginal)
		if err != nil {
			t.Fatalf("Open(VariantOriginal): %v", err)
		}
		defer func() { _ = rc.Close() }()
		gotBytes, _ := io.ReadAll(rc)
		if !gotMeta.Encrypted || !bytes.Equal(gotBytes, ciphertext) {
			t.Fatalf("round-trip mismatch: encrypted=%v len=%d", gotMeta.Encrypted, len(gotBytes))
		}
		if err := store.Delete(ctx, meta.ID); err != nil {
			t.Fatalf("Delete encrypted: %v", err)
		}
	})
}
