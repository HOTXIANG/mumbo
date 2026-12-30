package api

import (
	"context"
	"errors"
	"io"
	"log/slog"
	"sync"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/acl"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/observability"
	"github.com/mumbo-org/mumbo/server/internal/presence"
)

// ReaperTimer is the minimal timer handle required by TempChannelReaper.
type ReaperTimer interface {
	Stop() bool
}

// ReaperClock abstracts time.AfterFunc so unit tests can drive debounce
// expiration deterministically without wall-clock sleeps.
type ReaperClock interface {
	AfterFunc(d time.Duration, f func()) ReaperTimer
}

type realReaperClock struct{}

func (realReaperClock) AfterFunc(d time.Duration, f func()) ReaperTimer {
	return time.AfterFunc(d, f)
}

// TempChannelReaperOptions configures a TempChannelReaper.
type TempChannelReaperOptions struct {
	Channels    *channel.Store
	Presence    *presence.Tracker
	Rooms       livekit.RoomManager
	ACL         acl.Store
	EventLog    *events.Log
	GracePeriod time.Duration
	Clock       ReaperClock
	Logger      *slog.Logger
	Metrics     *observability.Metrics
}

type pendingReap struct {
	gen   uint64
	timer ReaperTimer
}

// TempChannelReaper automatically reclaims temporary: true leaf channels after
// they remain empty for GracePeriod. Any participant join cancels the pending
// timer; leaving again starts a fresh debounce window.
//
// Root, permanent channels, and channels with child channels are never reaped.
// Channel deletion emits channel.EventDeleted through the Store listener, which
// broadcasts channel_deleted over GET /api/v1/events.
type TempChannelReaper struct {
	channels    *channel.Store
	presence    *presence.Tracker
	rooms       livekit.RoomManager
	acl         acl.Store
	eventLog    *events.Log
	gracePeriod time.Duration
	clock       ReaperClock
	logger      *slog.Logger
	metrics     *observability.Metrics

	mu                 sync.Mutex
	started            bool
	stopped            bool
	nextGen            uint64
	pending            map[string]pendingReap
	runCtx             context.Context
	unregisterChannels func()
	wg                 sync.WaitGroup
}

// NewTempChannelReaper constructs a TempChannelReaper from opts.
// When GracePeriod <= 0, automatic reaping is disabled.
func NewTempChannelReaper(opts TempChannelReaperOptions) *TempChannelReaper {
	logger := opts.Logger
	if logger == nil {
		logger = slog.New(slog.NewTextHandler(io.Discard, nil))
	}
	clock := opts.Clock
	if clock == nil {
		clock = realReaperClock{}
	}
	grace := opts.GracePeriod
	if grace < 0 {
		grace = 0
	}
	return &TempChannelReaper{
		channels:    opts.Channels,
		presence:    opts.Presence,
		rooms:       opts.Rooms,
		acl:         opts.ACL,
		eventLog:    opts.EventLog,
		gracePeriod: grace,
		clock:       clock,
		logger:      logger,
		metrics:     opts.Metrics,
		pending:     make(map[string]pendingReap),
	}
}

// Run starts the reaper, performs an initial sweep, and blocks until ctx is
// canceled, then cancels all pending timers and waits for in-flight reaps.
func (r *TempChannelReaper) Run(ctx context.Context) {
	if r == nil || r.channels == nil || r.gracePeriod <= 0 {
		return
	}
	if ctx == nil {
		ctx = context.Background()
	}
	if ctx.Err() != nil {
		return
	}
	defer func() {
		if rec := recover(); rec != nil {
			observability.LogRecoveredPanic(r.logger, r.metrics, "temp_reaper", rec)
			r.Stop()
		}
	}()
	r.Start(ctx)
	<-ctx.Done()
	r.Stop()
}

// Start registers Store/Tracker hooks and sweeps orphaned empty temporary leaf
// channels. It is idempotent once started.
func (r *TempChannelReaper) Start(ctx context.Context) {
	if r == nil || r.channels == nil || r.gracePeriod <= 0 {
		return
	}
	if ctx == nil {
		ctx = context.Background()
	}

	r.mu.Lock()
	if r.started || r.stopped {
		r.mu.Unlock()
		return
	}
	r.started = true
	r.runCtx = ctx
	r.mu.Unlock()

	unregister := r.channels.AddChangeListener(r.OnChannelChange)
	r.mu.Lock()
	if r.stopped {
		r.mu.Unlock()
		unregister()
		return
	}
	r.unregisterChannels = unregister
	r.mu.Unlock()

	if r.presence != nil {
		r.presence.SetTempChannelHook(r.OnRoomPresenceChange)
	}
	r.Sweep()
}

// Stop unregisters hooks, cancels all pending debounce timers, and waits for
// any in-flight reap operation to complete. Safe to call multiple times.
func (r *TempChannelReaper) Stop() {
	if r == nil {
		return
	}
	r.mu.Lock()
	if r.stopped {
		r.mu.Unlock()
		r.wg.Wait()
		return
	}
	r.stopped = true
	unregister := r.unregisterChannels
	r.unregisterChannels = nil
	timers := make([]ReaperTimer, 0, len(r.pending))
	for id, entry := range r.pending {
		if entry.timer != nil {
			timers = append(timers, entry.timer)
		}
		delete(r.pending, id)
	}
	r.mu.Unlock()

	if unregister != nil {
		unregister()
	}
	if r.presence != nil {
		r.presence.SetTempChannelHook(nil)
	}
	for _, t := range timers {
		t.Stop()
	}
	r.wg.Wait()
}

// PendingCount returns the number of temporary channels currently armed for reap.
func (r *TempChannelReaper) PendingCount() int {
	if r == nil {
		return 0
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	return len(r.pending)
}

// OnChannelChange updates pending timers in response to channel store mutations.
func (r *TempChannelReaper) OnChannelChange(ev channel.ChangeEvent) {
	if r == nil || r.channels == nil || r.gracePeriod <= 0 {
		return
	}
	switch ev.Type {
	case channel.EventCreated:
		if ev.Channel != nil && ev.Channel.ParentID != nil {
			r.cancel(*ev.Channel.ParentID)
		}
		if ev.Channel != nil && ev.Channel.Temporary {
			r.scheduleIfEligible(ev.ChannelID)
		}
	case channel.EventUpdated:
		if ev.Channel == nil {
			return
		}
		if ev.Channel.ParentID != nil {
			r.cancel(*ev.Channel.ParentID)
		}
		if ev.Channel.Temporary {
			r.scheduleIfEligible(ev.ChannelID)
		} else {
			r.cancel(ev.ChannelID)
		}
	case channel.EventDeleted:
		r.cancel(ev.ChannelID)
		if ev.Channel != nil && ev.Channel.ParentID != nil {
			r.scheduleIfEligible(*ev.Channel.ParentID)
		}
	}
}

// OnRoomPresenceChange cancels a pending reap when a room becomes occupied, or
// arms a new debounce timer when a temporary leaf channel becomes empty.
func (r *TempChannelReaper) OnRoomPresenceChange(roomName, channelID string, participantCount int) {
	if r == nil || r.channels == nil || r.gracePeriod <= 0 {
		return
	}
	if channelID == "" {
		if ch, ok := r.channels.GetByRoomName(roomName); ok {
			channelID = ch.ID
		}
	}
	if channelID == "" {
		return
	}
	if participantCount > 0 {
		r.cancel(channelID)
		return
	}
	r.scheduleIfEligible(channelID)
}

// Sweep schedules all currently empty orphaned temporary leaf channels that do
// not already have a pending timer, and cancels stale timers for channels that
// are no longer eligible.
func (r *TempChannelReaper) Sweep() {
	if r == nil || r.channels == nil || r.gracePeriod <= 0 {
		return
	}
	r.mu.Lock()
	stopped := r.stopped
	r.mu.Unlock()
	if stopped {
		return
	}

	eligible := r.channels.TemporaryLeafChannels()
	eligibleSet := make(map[string]struct{}, len(eligible))
	for _, ch := range eligible {
		if r.presence != nil && r.presence.RoomParticipantCount(ch.RoomName()) > 0 {
			r.cancel(ch.ID)
			continue
		}
		eligibleSet[ch.ID] = struct{}{}
		r.scheduleIfEligible(ch.ID)
	}

	r.mu.Lock()
	var staleIDs []string
	for id := range r.pending {
		if _, ok := eligibleSet[id]; !ok {
			staleIDs = append(staleIDs, id)
		}
	}
	r.mu.Unlock()

	for _, id := range staleIDs {
		ch, err := r.channels.Get(id)
		if err != nil || !r.channels.IsTemporaryLeaf(id) {
			r.cancel(id)
			continue
		}
		if r.presence != nil && r.presence.RoomParticipantCount(ch.RoomName()) > 0 {
			r.cancel(id)
		}
	}
}

func (r *TempChannelReaper) scheduleIfEligible(channelID string) {
	if channelID == "" || !r.channels.IsTemporaryLeaf(channelID) {
		r.cancel(channelID)
		return
	}
	ch, err := r.channels.Get(channelID)
	if err != nil {
		r.cancel(channelID)
		return
	}
	if r.presence != nil && r.presence.RoomParticipantCount(ch.RoomName()) > 0 {
		r.cancel(channelID)
		return
	}

	r.mu.Lock()
	if r.stopped || r.gracePeriod <= 0 {
		r.mu.Unlock()
		return
	}
	if _, exists := r.pending[channelID]; exists {
		r.mu.Unlock()
		return
	}
	r.nextGen++
	gen := r.nextGen
	timer := r.clock.AfterFunc(r.gracePeriod, func() {
		observability.RecoverPanic(r.logger, r.metrics, "temp_reaper", func() {
			r.onTimerFired(channelID, gen)
		})
	})
	r.pending[channelID] = pendingReap{gen: gen, timer: timer}
	r.mu.Unlock()
}

func (r *TempChannelReaper) cancel(channelID string) {
	if channelID == "" {
		return
	}
	r.mu.Lock()
	entry, ok := r.pending[channelID]
	if ok {
		delete(r.pending, channelID)
	}
	r.mu.Unlock()
	if ok && entry.timer != nil {
		entry.timer.Stop()
	}
}

func (r *TempChannelReaper) onTimerFired(channelID string, gen uint64) {
	r.mu.Lock()
	if r.stopped {
		r.mu.Unlock()
		return
	}
	entry, ok := r.pending[channelID]
	if !ok || entry.gen != gen {
		r.mu.Unlock()
		return
	}
	delete(r.pending, channelID)
	ctx := r.runCtx
	if ctx == nil {
		ctx = context.Background()
	}
	r.wg.Add(1)
	r.mu.Unlock()
	defer r.wg.Done()

	if ctx.Err() != nil {
		return
	}

	ch, err := r.channels.Get(channelID)
	if err != nil || !r.channels.IsTemporaryLeaf(channelID) {
		return
	}
	if r.presence != nil && r.presence.RoomParticipantCount(ch.RoomName()) > 0 {
		return
	}

	deleted, err := r.channels.DeleteIfTemporaryLeaf(channelID)
	if err != nil {
		if errors.Is(err, channel.ErrNotFound) ||
			errors.Is(err, channel.ErrRootProtected) ||
			errors.Is(err, channel.ErrNotTemporary) ||
			errors.Is(err, channel.ErrHasChildren) {
			return
		}
		r.logger.Warn("failed to auto-reap empty temporary channel",
			"channel_id", channelID,
			"error", err,
		)
		return
	}

	if r.acl != nil {
		_ = r.acl.Delete(ctx, deleted.ID)
	}
	if r.presence != nil {
		r.presence.RemoveRoom(deleted.RoomName())
	}
	if r.rooms != nil {
		delCtx, cancel := context.WithTimeout(ctx, roomCallTimeout)
		defer cancel()
		if err := r.rooms.DeleteRoom(delCtx, deleted.RoomName()); err != nil {
			r.logger.Warn("best-effort livekit room deletion failed for reaped temporary channel",
				"channel_id", deleted.ID,
				"room_name", deleted.RoomName(),
				"error", err,
			)
		}
	}
	if r.eventLog != nil {
		r.eventLog.Record("channel_deleted", deleted.ID, map[string]any{
			"channel_id": deleted.ID,
			"room_name":  deleted.RoomName(),
			"temporary":  true,
			"reason":     "empty_timeout",
			"source":     "reaper",
		})
	}
	r.logger.Info("auto-reaped empty temporary channel",
		"channel_id", deleted.ID,
		"room_name", deleted.RoomName(),
		"grace_period", r.gracePeriod.String(),
	)
}
