package retention

import (
	"context"
	"io"
	"log/slog"
	"sync"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/observability"
)

// MessagePruner removes persisted messages created strictly before cutoff.
type MessagePruner interface {
	PruneExpired(before time.Time) (int, error)
}

// AttachmentCleaner removes expired orphan and retention-expired attachments.
type AttachmentCleaner interface {
	CleanupOrphans(ctx context.Context, now time.Time) (int, error)
}

// AttachmentBytesCleaner reports freed storage bytes alongside removed count.
type AttachmentBytesCleaner interface {
	CleanupOrphansWithBytes(ctx context.Context, now time.Time) (int, int64, error)
}

// CoordinatorOptions configures a retention Coordinator.
type CoordinatorOptions struct {
	Messages               MessagePruner
	Attachments            AttachmentCleaner
	MessageRetentionTTL    time.Duration
	AttachmentRetentionTTL time.Duration
	MaxTTL                 time.Duration
	Now                    func() time.Time
	Logger                 *slog.Logger
	Metrics                *observability.Metrics
}

// Coordinator executes periodic and manual retention sweeps for messages and
// attachments while maintaining thread-safe effective TTLs and the latest
// aggregate sweep summary. Logs contain aggregate counts only.
type Coordinator struct {
	mu           sync.RWMutex
	sweepMu      sync.Mutex
	messages     MessagePruner
	attachments  AttachmentCleaner
	messageTTL   time.Duration
	attTTL       time.Duration
	maxTTL       time.Duration
	lastSweep    *SweepResult
	hasLastSweep bool
	now          func() time.Time
	logger       *slog.Logger
	metrics      *observability.Metrics
}

// NewCoordinator constructs a Coordinator with normalized defaults.
func NewCoordinator(opts CoordinatorOptions) *Coordinator {
	maxTTL := opts.MaxTTL
	if maxTTL < MinTTL {
		maxTTL = DefaultMaxTTL
	}
	msgTTL := opts.MessageRetentionTTL
	if msgTTL <= 0 {
		msgTTL = DefaultMessageTTL
	}
	msgTTL, _ = ClampTTL(msgTTL, MinTTL, maxTTL)

	attTTL := opts.AttachmentRetentionTTL
	if attTTL <= 0 {
		attTTL = DefaultAttachmentTTL
	}
	attTTL, _ = ClampTTL(attTTL, MinTTL, maxTTL)

	now := opts.Now
	if now == nil {
		now = func() time.Time { return time.Now().UTC() }
	}
	logger := opts.Logger
	if logger == nil {
		logger = slog.New(slog.NewTextHandler(io.Discard, nil))
	}

	return &Coordinator{
		messages:    opts.Messages,
		attachments: opts.Attachments,
		messageTTL:  msgTTL,
		attTTL:      attTTL,
		maxTTL:      maxTTL,
		now:         now,
		logger:      logger,
		metrics:     opts.Metrics,
	}
}

// MessageRetentionTTL returns the current effective message retention TTL.
func (c *Coordinator) MessageRetentionTTL() time.Duration {
	if c == nil {
		return DefaultMessageTTL
	}
	c.mu.RLock()
	defer c.mu.RUnlock()
	return c.messageTTL
}

// AttachmentRetentionTTL returns the current effective attachment retention TTL.
func (c *Coordinator) AttachmentRetentionTTL() time.Duration {
	if c == nil {
		return DefaultAttachmentTTL
	}
	c.mu.RLock()
	defer c.mu.RUnlock()
	return c.attTTL
}

// SetTTLs updates the coordinator's effective message and attachment retention TTLs.
func (c *Coordinator) SetTTLs(msgTTL, attTTL time.Duration) {
	if c == nil {
		return
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if msgTTL > 0 {
		c.messageTTL, _ = ClampTTL(msgTTL, MinTTL, c.maxTTL)
	}
	if attTTL > 0 {
		c.attTTL, _ = ClampTTL(attTTL, MinTTL, c.maxTTL)
	}
}

// LastSweep returns a copy of the most recent sweep result, or nil before the first sweep.
func (c *Coordinator) LastSweep() *SweepResult {
	if c == nil {
		return nil
	}
	c.mu.RLock()
	defer c.mu.RUnlock()
	if !c.hasLastSweep || c.lastSweep == nil {
		return nil
	}
	cp := *c.lastSweep
	return &cp
}

// RecordAttachmentSweep updates LastSweep after a periodic attachment-only cleanup pass.
func (c *Coordinator) RecordAttachmentSweep(removed int, freedBytes int64, sweptAt time.Time) {
	if c == nil {
		return
	}
	if sweptAt.IsZero() {
		sweptAt = c.now().UTC()
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	res := SweepResult{
		PurgedAttachments: removed,
		FreedBytes:        freedBytes,
		SweptAt:           sweptAt.UTC(),
	}
	if c.hasLastSweep && c.lastSweep != nil && removed == 0 && freedBytes == 0 {
		// Preserve prior message purge counts when an idle periodic attachment tick finds nothing.
		c.lastSweep.SweptAt = sweptAt.UTC()
		return
	}
	c.lastSweep = &res
	c.hasLastSweep = true
}

// SweepMessages prunes expired messages using the current effective message retention TTL
// and updates LastSweep. Logs only aggregate counts.
func (c *Coordinator) SweepMessages(ctx context.Context) (int, error) {
	if c == nil || c.messages == nil {
		return 0, nil
	}
	if err := ctx.Err(); err != nil {
		return 0, err
	}
	c.sweepMu.Lock()
	defer c.sweepMu.Unlock()

	now := c.now().UTC()
	cutoff := now.Add(-c.MessageRetentionTTL())
	purged, err := c.messages.PruneExpired(cutoff)
	if err != nil {
		c.logger.Warn("message retention sweep failed", "error", "message prune error")
		return 0, err
	}
	if purged > 0 {
		c.logger.Info("message retention sweep completed", "purged_messages", purged)
	}
	c.mu.Lock()
	prevAtt := 0
	prevFreed := int64(0)
	if purged == 0 && c.hasLastSweep && c.lastSweep != nil {
		prevAtt = c.lastSweep.PurgedAttachments
		prevFreed = c.lastSweep.FreedBytes
	}
	c.lastSweep = &SweepResult{
		PurgedMessages:    purged,
		PurgedAttachments: prevAtt,
		FreedBytes:        prevFreed,
		SweptAt:           now,
	}
	c.hasLastSweep = true
	c.mu.Unlock()
	return purged, nil
}

// Sweep runs both message pruning and attachment cleanup sequentially, records
// the combined result as LastSweep, and logs only aggregate counts/bytes.
func (c *Coordinator) Sweep(ctx context.Context) (SweepResult, error) {
	if c == nil {
		return SweepResult{}, nil
	}
	if err := ctx.Err(); err != nil {
		return SweepResult{}, err
	}
	c.sweepMu.Lock()
	defer c.sweepMu.Unlock()

	now := c.now().UTC()
	res := SweepResult{SweptAt: now}

	var firstErr error
	if c.messages != nil {
		cutoff := now.Add(-c.MessageRetentionTTL())
		purged, err := c.messages.PruneExpired(cutoff)
		if err != nil {
			c.logger.Warn("message retention sweep failed", "error", "message prune error")
			firstErr = err
		} else {
			res.PurgedMessages = purged
		}
	}

	if c.attachments != nil {
		var (
			removed int
			freed   int64
			err     error
		)
		if bc, ok := c.attachments.(AttachmentBytesCleaner); ok {
			removed, freed, err = bc.CleanupOrphansWithBytes(ctx, now)
		} else {
			removed, err = c.attachments.CleanupOrphans(ctx, now)
		}
		if err != nil {
			c.logger.Warn("attachment retention sweep failed", "error", "attachment cleanup error")
			if firstErr == nil {
				firstErr = err
			}
		} else {
			res.PurgedAttachments = removed
			res.FreedBytes = freed
		}
	}

	if res.PurgedMessages > 0 || res.PurgedAttachments > 0 {
		c.logger.Info("retention sweep completed",
			"purged_messages", res.PurgedMessages,
			"purged_attachments", res.PurgedAttachments,
			"freed_bytes", res.FreedBytes,
		)
	}

	c.mu.Lock()
	cp := res
	c.lastSweep = &cp
	c.hasLastSweep = true
	c.mu.Unlock()
	return res, firstErr
}

// RunMessageSweeper periodically prunes expired messages until ctx is canceled.
func (c *Coordinator) RunMessageSweeper(ctx context.Context, interval time.Duration) {
	if c == nil || c.messages == nil || interval <= 0 {
		return
	}
	ticker := time.NewTicker(interval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			observability.RecoverPanic(c.logger, c.metrics, "message_sweeper", func() {
				_, _ = c.SweepMessages(ctx)
			})
		}
	}
}
