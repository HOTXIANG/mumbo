package presence

import (
	"bytes"
	"context"
	"log/slog"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/observability"
)

func TestReconcilerRunSurvivesPanickingPass(t *testing.T) {
	var logBuf bytes.Buffer
	metrics := observability.NewMetrics(time.Now().UTC())
	var calls atomic.Int32
	rooms := &stubRoomManager{
		listRoomsFn: func(context.Context) ([]livekit.RoomSnapshot, error) {
			if calls.Add(1) <= 2 {
				panic("presence-reconciler-secret-payload")
			}
			return nil, nil
		},
	}
	reconciler := NewReconciler(ReconcilerOptions{
		Tracker:  NewTracker(),
		Rooms:    rooms,
		Interval: 5 * time.Millisecond,
		Metrics:  metrics,
		Logger:   slog.New(slog.NewJSONHandler(&logBuf, nil)),
	})

	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		defer close(done)
		reconciler.Run(ctx)
	}()

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if calls.Load() >= 4 {
			break
		}
		time.Sleep(5 * time.Millisecond)
	}
	cancel()

	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("Reconciler.Run did not stop after cancel")
	}

	if got := calls.Load(); got < 4 {
		t.Fatalf("ListRooms calls = %d, want >= 4 after panicking initial + ticker passes", got)
	}
	if !strings.Contains(string(metrics.Render()), `mumbo_panics_total{component="presence_reconciler"} 2`) {
		t.Fatalf("expected presence_reconciler panic metric = 2:\n%s", metrics.Render())
	}
	if strings.Contains(logBuf.String(), "presence-reconciler-secret-payload") {
		t.Fatalf("presence reconciler log leaked payload: %s", logBuf.String())
	}
}
