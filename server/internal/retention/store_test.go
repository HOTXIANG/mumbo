package retention

import (
	"bytes"
	"context"
	"errors"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestJSONFileStorePersistenceAndCeilingClamp(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "retention.json")
	now := time.Date(2026, 12, 26, 1, 0, 0, 0, time.UTC)

	store, err := NewJSONFileStore(path, StoreOptions{
		MaxTTL: 90 * 24 * time.Hour,
		Now:    func() time.Time { return now },
	})
	if err != nil {
		t.Fatalf("NewJSONFileStore: %v", err)
	}
	if _, found, err := store.Get(context.Background()); err != nil || found {
		t.Fatalf("expected empty store, found=%v err=%v", found, err)
	}

	// Reject 0, negative, < 1h, and > max.
	for _, bad := range []time.Duration{0, -time.Hour, 30 * time.Minute, 91 * 24 * time.Hour} {
		if _, err := store.Update(context.Background(), bad, 24*time.Hour, "admin"); !errors.Is(err, ErrInvalidTTL) {
			t.Fatalf("expected ErrInvalidTTL for msgTTL=%v, got %v", bad, err)
		}
		if _, err := store.Update(context.Background(), 24*time.Hour, bad, "admin"); !errors.Is(err, ErrInvalidTTL) {
			t.Fatalf("expected ErrInvalidTTL for attTTL=%v, got %v", bad, err)
		}
	}

	updated, err := store.Update(context.Background(), 60*24*time.Hour, 45*24*time.Hour, "ops-admin")
	if err != nil {
		t.Fatalf("Update: %v", err)
	}
	if updated.Source != "admin" || updated.UpdatedBy != "ops-admin" || updated.MessageRetentionTTL != 60*24*time.Hour {
		t.Fatalf("unexpected updated policy: %+v", updated)
	}

	fi, err := os.Stat(path)
	if err != nil {
		t.Fatalf("stat retention.json: %v", err)
	}
	if perm := fi.Mode().Perm(); perm != 0o600 {
		t.Fatalf("expected 0600 permissions, got %o", perm)
	}

	// Reload with same ceiling -> preserves persisted values.
	reloaded, err := NewJSONFileStore(path, StoreOptions{MaxTTL: 90 * 24 * time.Hour})
	if err != nil {
		t.Fatalf("reload store: %v", err)
	}
	got, found, err := reloaded.Get(context.Background())
	if err != nil || !found {
		t.Fatalf("reloaded Get: found=%v err=%v", found, err)
	}
	if got.Source != "persisted" || got.MessageRetentionTTL != 60*24*time.Hour || got.AttachmentRetentionTTL != 45*24*time.Hour {
		t.Fatalf("unexpected reloaded policy: %+v", got)
	}

	// Reload with lower ceiling -> clamps and logs metadata-only warning.
	var logBuf bytes.Buffer
	logger := slog.New(slog.NewTextHandler(&logBuf, &slog.HandlerOptions{Level: slog.LevelWarn}))
	clamped, err := NewJSONFileStore(path, StoreOptions{MaxTTL: 30 * 24 * time.Hour, Logger: logger})
	if err != nil {
		t.Fatalf("reload clamped store: %v", err)
	}
	cp, found, err := clamped.Get(context.Background())
	if err != nil || !found {
		t.Fatalf("clamped Get: found=%v err=%v", found, err)
	}
	if cp.MessageRetentionTTL != 30*24*time.Hour || cp.AttachmentRetentionTTL != 30*24*time.Hour {
		t.Fatalf("expected values clamped to 30d, got %+v", cp)
	}
	if !strings.Contains(logBuf.String(), "persisted retention policy clamped") {
		t.Fatalf("expected clamping warning log, got %q", logBuf.String())
	}
}

type fakeMsgPruner struct {
	lastCutoff time.Time
	ret        int
}

func (f *fakeMsgPruner) PruneExpired(before time.Time) (int, error) {
	f.lastCutoff = before
	return f.ret, nil
}

type fakeAttCleaner struct {
	removed int
	freed   int64
}

func (f *fakeAttCleaner) CleanupOrphans(_ context.Context, _ time.Time) (int, error) {
	return f.removed, nil
}

func (f *fakeAttCleaner) CleanupOrphansWithBytes(_ context.Context, _ time.Time) (int, int64, error) {
	return f.removed, f.freed, nil
}

func TestCoordinatorSweepAndLastSweep(t *testing.T) {
	now := time.Date(2026, 12, 26, 12, 0, 0, 0, time.UTC)
	mp := &fakeMsgPruner{ret: 7}
	ac := &fakeAttCleaner{removed: 3, freed: 4096}

	coord := NewCoordinator(CoordinatorOptions{
		Messages:               mp,
		Attachments:            ac,
		MessageRetentionTTL:    30 * 24 * time.Hour,
		AttachmentRetentionTTL: 14 * 24 * time.Hour,
		MaxTTL:                 365 * 24 * time.Hour,
		Now:                    func() time.Time { return now },
	})

	if coord.LastSweep() != nil {
		t.Fatal("expected nil LastSweep before first sweep")
	}

	res, err := coord.Sweep(context.Background())
	if err != nil {
		t.Fatalf("Sweep: %v", err)
	}
	if res.PurgedMessages != 7 || res.PurgedAttachments != 3 || res.FreedBytes != 4096 || !res.SweptAt.Equal(now) {
		t.Fatalf("unexpected sweep result: %+v", res)
	}
	wantCutoff := now.Add(-30 * 24 * time.Hour)
	if !mp.lastCutoff.Equal(wantCutoff) {
		t.Fatalf("cutoff = %v, want %v", mp.lastCutoff, wantCutoff)
	}

	ls := coord.LastSweep()
	if ls == nil || *ls != res {
		t.Fatalf("LastSweep = %+v, want %+v", ls, res)
	}

	// Dynamic TTL update affects subsequent sweeps.
	coord.SetTTLs(24*time.Hour, 48*time.Hour)
	mp.ret = 2
	ac.removed = 0
	ac.freed = 0
	if _, err := coord.SweepMessages(context.Background()); err != nil {
		t.Fatalf("SweepMessages: %v", err)
	}
	if !mp.lastCutoff.Equal(now.Add(-24 * time.Hour)) {
		t.Fatalf("updated cutoff = %v, want %v", mp.lastCutoff, now.Add(-24*time.Hour))
	}
	if ls := coord.LastSweep(); ls == nil || ls.PurgedMessages != 2 {
		t.Fatalf("expected LastSweep updated with purged_messages=2, got %+v", ls)
	}
}
