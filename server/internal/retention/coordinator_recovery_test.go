package retention

import (
	"bytes"
	"context"
	"log/slog"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/observability"
)

type panickingMessagePruner struct {
	calls atomic.Int32
}

func (p *panickingMessagePruner) PruneExpired(time.Time) (int, error) {
	if p.calls.Add(1) == 1 {
		panic("message-sweeper-secret-payload")
	}
	return 0, nil
}

func TestRunMessageSweeperSurvivesPanickingTick(t *testing.T) {
	var logBuf bytes.Buffer
	metrics := observability.NewMetrics(time.Now().UTC())
	pruner := &panickingMessagePruner{}
	coord := NewCoordinator(CoordinatorOptions{
		Messages: pruner,
		Logger:   slog.New(slog.NewJSONHandler(&logBuf, nil)),
		Metrics:  metrics,
	})

	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		defer close(done)
		coord.RunMessageSweeper(ctx, 5*time.Millisecond)
	}()

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if pruner.calls.Load() >= 3 {
			break
		}
		time.Sleep(5 * time.Millisecond)
	}
	cancel()

	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("RunMessageSweeper did not stop after cancel")
	}

	if got := pruner.calls.Load(); got < 3 {
		t.Fatalf("PruneExpired calls = %d, want >= 3", got)
	}
	if !strings.Contains(string(metrics.Render()), `mumbo_panics_total{component="message_sweeper"} 1`) {
		t.Fatalf("expected message_sweeper panic metric:\n%s", metrics.Render())
	}
	if strings.Contains(logBuf.String(), "message-sweeper-secret-payload") {
		t.Fatalf("message sweeper log leaked payload: %s", logBuf.String())
	}
}
