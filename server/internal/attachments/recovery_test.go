package attachments

import (
	"bytes"
	"context"
	"errors"
	"log/slog"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/observability"
)

type panickingCleanerStore struct {
	Store
	calls atomic.Int32
}

func (p *panickingCleanerStore) CleanupOrphans(context.Context, time.Time) (int, error) {
	if p.calls.Add(1) == 1 {
		panic("attachment-cleaner-secret-payload")
	}
	return 0, nil
}

type failingReader struct{}

func (failingReader) Read([]byte) (int, error) {
	return 0, errors.New("rand failure")
}

func TestCleanerRunSurvivesPanickingTick(t *testing.T) {
	var logBuf bytes.Buffer
	metrics := observability.NewMetrics(time.Now().UTC())
	store := &panickingCleanerStore{}
	cleaner := NewCleaner(store, 5*time.Millisecond, slog.New(slog.NewJSONHandler(&logBuf, nil)))
	cleaner.SetMetrics(metrics)

	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		defer close(done)
		cleaner.Run(ctx)
	}()

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if store.calls.Load() >= 3 {
			break
		}
		time.Sleep(5 * time.Millisecond)
	}
	cancel()

	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("Cleaner.Run did not stop after cancel")
	}

	if got := store.calls.Load(); got < 3 {
		t.Fatalf("CleanupOrphans calls = %d, want >= 3", got)
	}
	if !strings.Contains(string(metrics.Render()), `mumbo_panics_total{component="attachment_cleaner"} 1`) {
		t.Fatalf("expected attachment_cleaner panic metric:\n%s", metrics.Render())
	}
	if strings.Contains(logBuf.String(), "attachment-cleaner-secret-payload") {
		t.Fatalf("attachment cleaner log leaked payload: %s", logBuf.String())
	}
}

func TestGenerateIDAndNewID(t *testing.T) {
	id, err := GenerateID()
	if err != nil {
		t.Fatalf("GenerateID: %v", err)
	}
	if !IsValidID(id) {
		t.Fatalf("GenerateID returned invalid id %q", id)
	}
	if !IsValidID(NewID()) {
		t.Fatal("NewID returned invalid id")
	}
	if _, err := generateIDWithReader(failingReader{}); err == nil || !strings.Contains(err.Error(), "attachments: crypto/rand failed") {
		t.Fatalf("generateIDWithReader error = %v, want wrapped crypto/rand failure", err)
	}
}
