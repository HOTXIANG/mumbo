package attachments

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

type fakeObjectBackend struct {
	objects map[string][]byte
}

func newFakeObjectBackend() *fakeObjectBackend {
	return &fakeObjectBackend{objects: make(map[string][]byte)}
}

func (f *fakeObjectBackend) PutObject(_ context.Context, key string, data []byte, _ string) error {
	f.objects[key] = append([]byte(nil), data...)
	return nil
}

func (f *fakeObjectBackend) GetObject(_ context.Context, key string) (io.ReadCloser, error) {
	b, ok := f.objects[key]
	if !ok {
		return nil, ErrNotFound
	}
	return io.NopCloser(bytes.NewReader(b)), nil
}

func (f *fakeObjectBackend) DeleteObject(_ context.Context, key string) error {
	delete(f.objects, key)
	return nil
}

func (f *fakeObjectBackend) ListKeys(_ context.Context, prefix string) ([]string, error) {
	keys := make([]string, 0, len(f.objects))
	for k := range f.objects {
		if strings.HasPrefix(k, prefix) {
			keys = append(keys, k)
		}
	}
	return keys, nil
}

func TestMemoryStoreStats(t *testing.T) {
	now := time.Date(2026, 12, 25, 0, 0, 0, 0, time.UTC)
	store := NewMemoryStore(StoreOptions{
		OrphanTTL:        time.Hour,
		MaxTotalBytes:    100_000,
		MaxUploaderBytes: 50_000,
		Now:              func() time.Time { return now },
	})
	ctx := context.Background()

	// 1. Referenced channel PNG with separate thumbnail.
	idPNG := NewID()
	if _, err := store.Put(ctx, Metadata{
		ID:               idPNG,
		MIMEType:         "image/png",
		ThumbMIMEType:    "image/png",
		SizeBytes:        1000,
		ThumbSizeBytes:   250,
		ETag:             "etag-png-orig",
		ThumbETag:        "etag-png-thumb",
		UploaderIdentity: "alice",
		Scope:            ScopeChannel,
		ChannelID:        "ch-general",
		Referenced:       true,
	}, make([]byte, 1000), make([]byte, 250)); err != nil {
		t.Fatalf("Put png: %v", err)
	}

	// 2. Deduplicated WebP (ETag == ThumbETag): ThumbBytes must not double-count.
	idWebP := NewID()
	webpData := bytes.Repeat([]byte("w"), 600)
	if _, err := store.Put(ctx, Metadata{
		ID:                idWebP,
		MIMEType:          "image/webp",
		ThumbMIMEType:     "image/webp",
		SizeBytes:         600,
		ThumbSizeBytes:    600,
		ETag:              "etag-webp-same",
		ThumbETag:         "etag-webp-same",
		UploaderIdentity:  "alice",
		Scope:             ScopeDirect,
		RecipientIdentity: "bob-secret-dm-peer",
		Referenced:        true,
	}, webpData, webpData); err != nil {
		t.Fatalf("Put webp: %v", err)
	}

	// 3. E2EE encrypted blob (unbound orphan, Encrypted: true, ThumbBytes: 0).
	idEnc := NewID()
	if _, err := store.Put(ctx, Metadata{
		ID:               idEnc,
		MIMEType:         EncryptedMIMEType,
		SizeBytes:        400,
		ThumbSizeBytes:   0,
		ETag:             "etag-enc",
		UploaderIdentity: "bob",
		Scope:            ScopeUnbound,
		Referenced:       false,
		Encrypted:        true,
	}, make([]byte, 400), nil); err != nil {
		t.Fatalf("Put enc: %v", err)
	}

	// 4. Expired orphan (must be excluded from stats).
	idExpired := NewID()
	if _, err := store.Put(ctx, Metadata{
		ID:               idExpired,
		MIMEType:         "image/jpeg",
		ThumbMIMEType:    "image/jpeg",
		SizeBytes:        999,
		ThumbSizeBytes:   111,
		ETag:             "etag-exp",
		ThumbETag:        "etag-exp-t",
		UploaderIdentity: "charlie",
		CreatedAt:        now.Add(-2 * time.Hour),
		ExpiresAt:        now.Add(-time.Hour),
		Referenced:       false,
	}, make([]byte, 999), make([]byte, 111)); err != nil {
		t.Fatalf("Put expired: %v", err)
	}

	stats, err := store.Stats(ctx)
	if err != nil {
		t.Fatalf("Stats: %v", err)
	}
	if stats.Backend != "memory" {
		t.Fatalf("Backend = %q, want memory", stats.Backend)
	}
	if stats.TotalCount != 3 || stats.ReferencedCount != 2 || stats.OrphanCount != 1 {
		t.Fatalf("counts = total:%d ref:%d orphan:%d, want 3/2/1", stats.TotalCount, stats.ReferencedCount, stats.OrphanCount)
	}
	if stats.OriginalBytes != 2000 || stats.ThumbBytes != 250 || stats.TotalBytes != 2250 {
		t.Fatalf("bytes = orig:%d thumb:%d total:%d, want 2000/250/2250", stats.OriginalBytes, stats.ThumbBytes, stats.TotalBytes)
	}
	if stats.MaxTotalBytes != 100_000 || stats.MaxUploaderBytes != 50_000 {
		t.Fatalf("quotas = %d/%d, want 100000/50000", stats.MaxTotalBytes, stats.MaxUploaderBytes)
	}
	if stats.ByMIMEType["image/png"] != 1 || stats.ByMIMEType["image/webp"] != 1 || stats.ByMIMEType[EncryptedMIMEType] != 1 {
		t.Fatalf("ByMIMEType = %#v", stats.ByMIMEType)
	}
	if stats.BytesByMIMEType["image/png"] != 1250 || stats.BytesByMIMEType["image/webp"] != 600 || stats.BytesByMIMEType[EncryptedMIMEType] != 400 {
		t.Fatalf("BytesByMIMEType = %#v", stats.BytesByMIMEType)
	}
	if stats.ByScope["channel"] != 1 || stats.ByScope["direct"] != 1 || stats.ByScope["unbound"] != 1 || stats.ByScope["tree"] != 0 {
		t.Fatalf("ByScope = %#v", stats.ByScope)
	}

	raw, _ := json.Marshal(stats)
	if strings.Contains(string(raw), "bob-secret-dm-peer") {
		t.Fatalf("stats leaked DM recipient identity: %s", raw)
	}
}

func TestLocalDiskStoreStatsFlatShardedDedupAndEncrypted(t *testing.T) {
	now := time.Date(2026, 12, 25, 0, 0, 0, 0, time.UTC)
	rootDir := t.TempDir()
	store, err := NewLocalDiskStore(rootDir, StoreOptions{
		OrphanTTL:        time.Hour,
		MaxTotalBytes:    500_000,
		MaxUploaderBytes: 200_000,
		Now:              func() time.Time { return now },
	})
	if err != nil {
		t.Fatalf("NewLocalDiskStore: %v", err)
	}
	ctx := context.Background()

	// Sharded deduped WebP.
	idWebP := NewID()
	webpData := bytes.Repeat([]byte("a"), 512)
	if _, err := store.Put(ctx, Metadata{
		ID:               idWebP,
		MIMEType:         "image/webp",
		ThumbMIMEType:    "image/webp",
		SizeBytes:        512,
		ThumbSizeBytes:   512,
		ETag:             "same-etag",
		ThumbETag:        "same-etag",
		UploaderIdentity: "alice",
		Scope:            ScopeTree,
		ChannelID:        "ch-root",
		Referenced:       true,
	}, webpData, webpData); err != nil {
		t.Fatalf("Put webp: %v", err)
	}

	// Sharded encrypted E2EE blob.
	idEnc := NewID()
	if _, err := store.Put(ctx, Metadata{
		ID:               idEnc,
		MIMEType:         EncryptedMIMEType,
		SizeBytes:        768,
		ThumbSizeBytes:   0,
		ETag:             "enc-etag",
		UploaderIdentity: "alice",
		Scope:            ScopeChannel,
		ChannelID:        "ch-e2ee",
		Referenced:       true,
		Encrypted:        true,
	}, make([]byte, 768), nil); err != nil {
		t.Fatalf("Put enc: %v", err)
	}

	// Legacy flat file entry directly in rootDir.
	idLegacy := NewID()
	legacyMeta := Metadata{
		ID:               idLegacy,
		MIMEType:         "image/jpeg",
		ThumbMIMEType:    "image/jpeg",
		SizeBytes:        1024,
		ThumbSizeBytes:   200,
		ETag:             "leg-orig",
		ThumbETag:        "leg-thumb",
		UploaderIdentity: "bob",
		Scope:            ScopeUnbound,
		CreatedAt:        now,
		ExpiresAt:        now.Add(time.Hour),
		Referenced:       false,
	}
	encodedLegacy, _ := json.Marshal(legacyMeta)
	if err := os.WriteFile(filepath.Join(rootDir, idLegacy+".meta.json"), encodedLegacy, 0o600); err != nil {
		t.Fatalf("write legacy meta: %v", err)
	}
	// Corrupt metadata file should be safely skipped.
	corruptID := NewID()
	if err := os.WriteFile(filepath.Join(rootDir, corruptID+".meta.json"), []byte("{corrupt"), 0o600); err != nil {
		t.Fatalf("write corrupt meta: %v", err)
	}

	stats, err := store.Stats(ctx)
	if err != nil {
		t.Fatalf("Stats: %v", err)
	}
	if stats.Backend != "local_disk" {
		t.Fatalf("Backend = %q, want local_disk", stats.Backend)
	}
	if stats.TotalCount != 3 || stats.ReferencedCount != 2 || stats.OrphanCount != 1 {
		t.Fatalf("counts = total:%d ref:%d orphan:%d, want 3/2/1", stats.TotalCount, stats.ReferencedCount, stats.OrphanCount)
	}
	// orig: 512 + 768 + 1024 = 2304; thumb: 0 (dedup) + 0 (enc) + 200 = 200; total: 2504.
	if stats.OriginalBytes != 2304 || stats.ThumbBytes != 200 || stats.TotalBytes != 2504 {
		t.Fatalf("bytes = orig:%d thumb:%d total:%d, want 2304/200/2504", stats.OriginalBytes, stats.ThumbBytes, stats.TotalBytes)
	}
	if stats.ByScope["tree"] != 1 || stats.ByScope["channel"] != 1 || stats.ByScope["unbound"] != 1 {
		t.Fatalf("ByScope = %#v", stats.ByScope)
	}

	raw, _ := json.Marshal(stats)
	if strings.Contains(string(raw), rootDir) {
		t.Fatalf("stats leaked rootDir %q: %s", rootDir, raw)
	}
}

func TestObjectStoreStats(t *testing.T) {
	now := time.Date(2026, 12, 25, 0, 0, 0, 0, time.UTC)
	backend := newFakeObjectBackend()
	store, err := NewObjectStore(backend, "tenant/attachments", StoreOptions{
		OrphanTTL:        time.Hour,
		MaxTotalBytes:    1_000_000,
		MaxUploaderBytes: 250_000,
		Now:              func() time.Time { return now },
	})
	if err != nil {
		t.Fatalf("NewObjectStore: %v", err)
	}
	ctx := context.Background()

	idGIF := NewID()
	if _, err := store.Put(ctx, Metadata{
		ID:               idGIF,
		MIMEType:         "image/gif",
		ThumbMIMEType:    "image/png",
		SizeBytes:        2048,
		ThumbSizeBytes:   300,
		ETag:             "gif-orig",
		ThumbETag:        "gif-thumb",
		UploaderIdentity: "alice",
		Scope:            ScopeChannel,
		ChannelID:        "ch-1",
		Referenced:       true,
	}, make([]byte, 2048), make([]byte, 300)); err != nil {
		t.Fatalf("Put gif: %v", err)
	}

	idEnc := NewID()
	if _, err := store.Put(ctx, Metadata{
		ID:                idEnc,
		MIMEType:          EncryptedMIMEType,
		SizeBytes:         500,
		ThumbSizeBytes:    0,
		ETag:              "enc-etag",
		UploaderIdentity:  "alice",
		Scope:             ScopeDirect,
		RecipientIdentity: "secret-dm-user",
		Referenced:        true,
		Encrypted:         true,
	}, make([]byte, 500), nil); err != nil {
		t.Fatalf("Put enc: %v", err)
	}

	// Corrupt metadata object should be safely skipped.
	corruptID := NewID()
	backend.objects["tenant/attachments/"+corruptID+".meta.json"] = []byte("not-json")

	stats, err := store.Stats(ctx)
	if err != nil {
		t.Fatalf("Stats: %v", err)
	}
	if stats.Backend != "s3" {
		t.Fatalf("Backend = %q, want s3", stats.Backend)
	}
	if stats.TotalCount != 2 || stats.ReferencedCount != 2 || stats.OrphanCount != 0 {
		t.Fatalf("counts = total:%d ref:%d orphan:%d, want 2/2/0", stats.TotalCount, stats.ReferencedCount, stats.OrphanCount)
	}
	if stats.OriginalBytes != 2548 || stats.ThumbBytes != 300 || stats.TotalBytes != 2848 {
		t.Fatalf("bytes = orig:%d thumb:%d total:%d, want 2548/300/2848", stats.OriginalBytes, stats.ThumbBytes, stats.TotalBytes)
	}
	if stats.ByMIMEType["image/gif"] != 1 || stats.ByMIMEType[EncryptedMIMEType] != 1 {
		t.Fatalf("ByMIMEType = %#v", stats.ByMIMEType)
	}

	raw, _ := json.Marshal(stats)
	if strings.Contains(string(raw), "tenant/attachments") || strings.Contains(string(raw), "secret-dm-user") {
		t.Fatalf("stats leaked object prefix or DM identity: %s", raw)
	}
}
