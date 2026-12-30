package presence

import (
	"context"
	"io"
	"log/slog"
	"sync/atomic"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/observability"
)

const (
	// DefaultReconcileTimeout caps each reconciliation pass when the configured
	// interval is longer than 10s or disabled (0).
	DefaultReconcileTimeout = 10 * time.Second
)

// ReconcileMetrics receives bounded-cardinality reconciliation telemetry.
// Implemented by *observability.Metrics without introducing an import cycle.
type ReconcileMetrics interface {
	RecordPresenceReconcile(result string, ghostsRemoved, missingAdded int, duration time.Duration)
}

// ReconcilerOptions configures a periodic/on-demand LiveKit room-to-presence Reconciler.
type ReconcilerOptions struct {
	Tracker        *Tracker
	Rooms          livekit.RoomManager
	ResolveChannel func(roomName string) string
	Interval       time.Duration
	Timeout        time.Duration
	Metrics        ReconcileMetrics
	Logger         *slog.Logger
	// OnReconciled, when set, runs after each error-free reconciliation pass
	// (for example, to sweep orphaned empty temporary channels).
	OnReconciled func(ctx context.Context)
}

// Reconciler periodically reconciles live LiveKit room state into a presence
// Tracker using a non-reentrant singleflight guard so at most one pass runs at
// any instant.
type Reconciler struct {
	tracker        *Tracker
	rooms          livekit.RoomManager
	resolveChannel func(roomName string) string
	interval       time.Duration
	timeout        time.Duration
	metrics        ReconcileMetrics
	logger         *slog.Logger
	onReconciled   func(ctx context.Context)
	running        atomic.Bool
}

// NewReconciler constructs a Reconciler from opts.
func NewReconciler(opts ReconcilerOptions) *Reconciler {
	logger := opts.Logger
	if logger == nil {
		logger = slog.New(slog.NewTextHandler(io.Discard, nil))
	}
	interval := opts.Interval
	if interval < 0 {
		interval = 0
	}
	timeout := opts.Timeout
	if timeout <= 0 {
		timeout = ComputeReconcileTimeout(interval)
	}
	return &Reconciler{
		tracker:        opts.Tracker,
		rooms:          opts.Rooms,
		resolveChannel: opts.ResolveChannel,
		interval:       interval,
		timeout:        timeout,
		metrics:        opts.Metrics,
		logger:         logger,
		onReconciled:   opts.OnReconciled,
	}
}

// ComputeReconcileTimeout returns min(10s, interval) when interval > 0, or 10s
// when periodic reconciliation is disabled (interval == 0).
func ComputeReconcileTimeout(interval time.Duration) time.Duration {
	if interval > 0 && interval < DefaultReconcileTimeout {
		return interval
	}
	return DefaultReconcileTimeout
}

// RunOnce executes at most one reconciliation pass. If another pass is already
// running, it immediately returns (ReconcileSummary{}, true) and records a
// "skipped" metric. When Rooms or Tracker is nil, it safely returns without error.
func (r *Reconciler) RunOnce(ctx context.Context) (ReconcileSummary, bool) {
	if r == nil || r.tracker == nil || r.rooms == nil {
		return ReconcileSummary{}, false
	}
	if ctx == nil {
		ctx = context.Background()
	}
	if ctx.Err() != nil {
		return ReconcileSummary{}, false
	}
	if !r.running.CompareAndSwap(false, true) {
		if r.metrics != nil {
			r.metrics.RecordPresenceReconcile("skipped", 0, 0, 0)
		}
		return ReconcileSummary{}, true
	}
	defer r.running.Store(false)

	runCtx := ctx
	var cancel context.CancelFunc
	if r.timeout > 0 {
		runCtx, cancel = context.WithTimeout(ctx, r.timeout)
		defer cancel()
	}

	start := time.Now()
	summary := r.tracker.ReconcileAll(runCtx, r.rooms, r.resolveChannel)
	duration := time.Since(start)

	result := "ok"
	if summary.Errors > 0 {
		result = "error"
	}
	if r.metrics != nil {
		r.metrics.RecordPresenceReconcile(result, summary.Removed, summary.Added, duration)
	}

	if summary.Errors > 0 {
		r.logger.Warn("livekit presence reconciliation finished with errors",
			"rooms_checked", summary.RoomsChecked,
			"added", summary.Added,
			"removed", summary.Removed,
			"updated", summary.Updated,
			"errors", summary.Errors,
			"duration_ms", duration.Milliseconds(),
		)
	} else if summary.Changed() {
		r.logger.Info("livekit presence reconciliation applied diff",
			"rooms_checked", summary.RoomsChecked,
			"added", summary.Added,
			"removed", summary.Removed,
			"updated", summary.Updated,
			"duration_ms", duration.Milliseconds(),
		)
	}
	if summary.Errors == 0 && r.onReconciled != nil && ctx.Err() == nil {
		r.onReconciled(runCtx)
	}
	return summary, false
}

// Run performs an initial reconciliation pass and then repeats on Interval
// until ctx is canceled. When Interval == 0, only the initial pass runs and
// periodic ticking is disabled.
func (r *Reconciler) Run(ctx context.Context) {
	if r == nil || r.tracker == nil || r.rooms == nil {
		return
	}
	if ctx == nil {
		ctx = context.Background()
	}
	if ctx.Err() != nil {
		return
	}

	observability.RecoverPanic(r.logger, r.panicRecorder(), "presence_reconciler", func() {
		r.RunOnce(ctx)
	})
	if r.interval <= 0 {
		return
	}

	ticker := time.NewTicker(r.interval)
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			observability.RecoverPanic(r.logger, r.panicRecorder(), "presence_reconciler", func() {
				r.RunOnce(ctx)
			})
		}
	}
}

func (r *Reconciler) panicRecorder() observability.PanicRecorder {
	if pr, ok := r.metrics.(observability.PanicRecorder); ok {
		return pr
	}
	return nil
}
