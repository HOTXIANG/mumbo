package attachments

import (
	"context"
	"errors"
	"sync"
	"testing"
	"time"
)

func TestDynamicRetentionAllStoresAndRaceSafety(t *testing.T) {
	ctx := context.Background()
	now := time.Date(2026, 12, 26, 12, 0, 0, 0, time.UTC)
	var clockMu sync.RWMutex
	getNow := func() time.Time {
		clockMu.RLock()
		defer clockMu.RUnlock()
		return now
	}
	setNow := func(ts time.Time) {
		clockMu.Lock()
		now = ts
		clockMu.Unlock()
	}

	stores := []struct {
		name  string
		build func(t *testing.T) Store
	}{
		{
			name: "memory",
			build: func(_ *testing.T) Store {
				return NewMemoryStore(StoreOptions{OrphanTTL: time.Hour, RetentionTTL: 30 * 24 * time.Hour, Now: getNow})
			},
		},
		{
			name: "local_disk",
			build: func(t *testing.T) Store {
				s, err := NewLocalDiskStore(t.TempDir(), StoreOptions{OrphanTTL: time.Hour, RetentionTTL: 30 * 24 * time.Hour, Now: getNow})
				if err != nil {
					t.Fatalf("NewLocalDiskStore: %v", err)
				}
				return s
			},
		},
		{
			name: "object_s3",
			build: func(_ *testing.T) Store {
				s, err := NewObjectStore(&mockObjectBackend{objects: make(map[string][]byte)}, "att/", StoreOptions{OrphanTTL: time.Hour, RetentionTTL: 30 * 24 * time.Hour, Now: getNow})
				if err != nil {
					t.Fatalf("NewObjectStore: %v", err)
				}
				return s
			},
		},
	}

	for _, tc := range stores {
		t.Run(tc.name, func(t *testing.T) {
			setNow(time.Date(2026, 12, 26, 12, 0, 0, 0, time.UTC))
			store := tc.build(t)
			ctrl := store.(RetentionController)
			if ctrl.RetentionTTL() != 30*24*time.Hour {
				t.Fatalf("initial RetentionTTL = %v, want 720h", ctrl.RetentionTTL())
			}

			id := NewID()
			if _, err := store.Put(ctx, Metadata{
				ID:               id,
				MIMEType:         "image/png",
				ThumbMIMEType:    "image/jpeg",
				SizeBytes:        10,
				ThumbSizeBytes:   5,
				UploaderIdentity: "alice",
				CreatedAt:        getNow(),
			}, []byte("0123456789"), []byte("12345")); err != nil {
				t.Fatalf("Put: %v", err)
			}

			if err := store.BindMessage(ctx, BindRequest{
				AttachmentIDs:    []string{id},
				UploaderIdentity: "alice",
				Scope:            ScopeChannel,
				ChannelID:        "general",
				MessageID:        "msg-1",
			}); err != nil {
				t.Fatalf("BindMessage: %v", err)
			}

			meta, err := store.GetMetadata(ctx, id)
			if err != nil {
				t.Fatalf("GetMetadata bound: %v", err)
			}
			wantExp := getNow().Add(30 * 24 * time.Hour)
			if !meta.ExpiresAt.Equal(wantExp) {
				t.Fatalf("bound ExpiresAt = %v, want %v", meta.ExpiresAt, wantExp)
			}

			// Dynamically lower retention TTL to 2h.
			ctrl.SetRetentionTTL(2 * time.Hour)
			if ctrl.RetentionTTL() != 2*time.Hour {
				t.Fatalf("updated RetentionTTL = %v, want 2h", ctrl.RetentionTTL())
			}

			// Advance clock 3h: attachment is expired (not yet purged) -> ErrExpired on GetMetadata and Open.
			setNow(getNow().Add(3 * time.Hour))
			if _, err := store.GetMetadata(ctx, id); !errors.Is(err, ErrExpired) {
				t.Fatalf("GetMetadata expired = %v, want ErrExpired", err)
			}
			if _, _, err := store.Open(ctx, id, VariantOriginal); !errors.Is(err, ErrExpired) {
				t.Fatalf("Open expired = %v, want ErrExpired", err)
			}

			// Sweep reports removed count and freed bytes.
			cleaner := store.(SweepBytesCleaner)
			removed, freed, err := cleaner.CleanupOrphansWithBytes(ctx, getNow())
			if err != nil {
				t.Fatalf("CleanupOrphansWithBytes: %v", err)
			}
			if removed != 1 || freed != 15 {
				t.Fatalf("sweep = (removed=%d, freed=%d), want (1, 15)", removed, freed)
			}

			// After purge -> ErrNotFound.
			if _, err := store.GetMetadata(ctx, id); !errors.Is(err, ErrNotFound) {
				t.Fatalf("GetMetadata after purge = %v, want ErrNotFound", err)
			}

			// Concurrent SetRetentionTTL / RetentionTTL / GetMetadata under -race.
			var wg sync.WaitGroup
			for i := 0; i < 8; i++ {
				wg.Add(1)
				go func(idx int) {
					defer wg.Done()
					for j := 0; j < 25; j++ {
						if idx%2 == 0 {
							ctrl.SetRetentionTTL(time.Duration((j%5)+1) * time.Hour)
						} else {
							_ = ctrl.RetentionTTL()
							_, _ = store.GetMetadata(ctx, id)
						}
					}
				}(i)
			}
			wg.Wait()
		})
	}
}
