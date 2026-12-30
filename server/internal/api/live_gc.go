package api

import (
	"context"
	"errors"
	"io"
	"log/slog"
	"strings"
	"sync"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/observability"
	"github.com/mumbo-org/mumbo/server/internal/presence"
)

// DefaultWHIPReapInterval bounds the background sweep cadence for WHIPReaper.
const DefaultWHIPReapInterval = time.Minute

// WHIPReaperOptions configures a WHIPReaper.
type WHIPReaperOptions struct {
	LiveSessions   *LiveSessionRegistry
	Presence       *presence.Tracker
	Ingress        livekit.IngressManager
	IngressForNode func(nodeID string) livekit.IngressManager
	Channels       *channel.Store
	PublicEvents   *PublicEventHub
	EventLog       *events.Log
	IdleTTL        time.Duration
	SweepInterval  time.Duration
	Now            func() time.Time
	Logger         *slog.Logger
	Metrics        *observability.Metrics
}

// WHIPReaper periodically reaps idle or expired non-publishing WHIP Ingress
// endpoints while protecting active ENDPOINT_PUBLISHING / live streams.
type WHIPReaper struct {
	liveSessions   *LiveSessionRegistry
	presence       *presence.Tracker
	ingress        livekit.IngressManager
	ingressForNode func(nodeID string) livekit.IngressManager
	channels       *channel.Store
	publicEvents   *PublicEventHub
	eventLog       *events.Log
	idleTTL        time.Duration
	sweepInterval  time.Duration
	now            func() time.Time
	logger         *slog.Logger
	metrics        *observability.Metrics

	mu            sync.Mutex
	stopped       bool
	cancel        context.CancelFunc
	firstSeenIdle map[string]time.Time
	wg            sync.WaitGroup
}

// NewWHIPReaper constructs a WHIPReaper from opts.
// When IdleTTL <= 0, orphan WHIP reaping is disabled.
func NewWHIPReaper(opts WHIPReaperOptions) *WHIPReaper {
	logger := opts.Logger
	if logger == nil {
		logger = slog.New(slog.NewTextHandler(io.Discard, nil))
	}
	nowFn := opts.Now
	if nowFn == nil {
		nowFn = func() time.Time { return time.Now().UTC() }
	}
	interval := opts.SweepInterval
	if interval <= 0 {
		interval = DefaultWHIPReapInterval
		if opts.IdleTTL > 0 && opts.IdleTTL/2 > 0 && opts.IdleTTL/2 < interval {
			interval = opts.IdleTTL / 2
		}
	}
	idleTTL := opts.IdleTTL
	if idleTTL < 0 {
		idleTTL = 0
	}
	return &WHIPReaper{
		liveSessions:   opts.LiveSessions,
		presence:       opts.Presence,
		ingress:        opts.Ingress,
		ingressForNode: opts.IngressForNode,
		channels:       opts.Channels,
		publicEvents:   opts.PublicEvents,
		eventLog:       opts.EventLog,
		idleTTL:        idleTTL,
		sweepInterval:  interval,
		now:            nowFn,
		logger:         logger,
		metrics:        opts.Metrics,
		firstSeenIdle:  make(map[string]time.Time),
	}
}

// Run sweeps periodically until ctx is canceled or Stop is called.
func (r *WHIPReaper) Run(ctx context.Context) {
	if r == nil || r.idleTTL <= 0 || r.ingress == nil {
		return
	}
	if ctx == nil {
		ctx = context.Background()
	}
	runCtx, cancel := context.WithCancel(ctx)
	r.mu.Lock()
	if r.stopped {
		r.mu.Unlock()
		cancel()
		return
	}
	r.cancel = cancel
	r.wg.Add(1)
	r.mu.Unlock()
	defer func() {
		cancel()
		r.wg.Done()
	}()

	observability.RecoverPanic(r.logger, r.metrics, "whip_reaper", func() {
		r.Sweep(runCtx)
	})

	ticker := time.NewTicker(r.sweepInterval)
	defer ticker.Stop()

	for {
		select {
		case <-runCtx.Done():
			return
		case <-ticker.C:
			observability.RecoverPanic(r.logger, r.metrics, "whip_reaper", func() {
				r.Sweep(runCtx)
			})
		}
	}
}

// Stop cancels a running reaper loop and waits for in-flight sweeps to finish.
func (r *WHIPReaper) Stop() {
	if r == nil {
		return
	}
	r.mu.Lock()
	r.stopped = true
	cancel := r.cancel
	r.cancel = nil
	r.mu.Unlock()
	if cancel != nil {
		cancel()
	}
	r.wg.Wait()
}

// Sweep executes a single deterministic orphan WHIP reconciliation and reap pass.
// It returns the number of WHIP Ingress endpoints successfully reaped.
func (r *WHIPReaper) Sweep(ctx context.Context) int {
	if r == nil || r.idleTTL <= 0 || r.ingress == nil {
		return 0
	}
	if ctx == nil {
		ctx = context.Background()
	}
	if ctx.Err() != nil {
		return 0
	}

	now := r.now().UTC()
	trackedByID := make(map[string]presence.LiveStream)
	if r.presence != nil {
		for _, st := range r.presence.ListLiveStreams("") {
			if st.Source == presence.LiveStreamSourceWHIP && st.IngressID != "" {
				trackedByID[st.IngressID] = st
			}
		}
	}

	sessions := make([]whipSession, 0)
	sessionByID := make(map[string]whipSession)
	if r.liveSessions != nil {
		sessions = r.liveSessions.listAll()
		for _, sess := range sessions {
			sessionByID[sess.IngressID] = sess
		}
	}

	remoteByID := make(map[string]livekit.IngressSnapshot)
	listCtx, cancelList := context.WithTimeout(ctx, roomCallTimeout)
	remoteItems, listErr := r.ingress.ListIngress(listCtx, "")
	cancelList()
	if listErr != nil {
		// Fail safe: skip reaping on transient ListIngress failures so active
		// streams whose webhook was dropped are never prematurely deleted.
		r.logger.Warn("WHIP reaper failed to list remote ingress endpoints; skipping sweep", "error", listErr)
		return 0
	}
	for _, item := range remoteItems {
		id := strings.TrimSpace(item.IngressID)
		if id == "" || livekit.IsLoopbackRoom(item.RoomName) {
			continue
		}
		remoteByID[id] = item
	}

	type reapCandidate struct {
		ingressID string
		channelID string
		roomName  string
		nodeID    string
		stream    presence.LiveStream
		reason    string
	}
	candidates := make([]reapCandidate, 0)
	seenCandidates := make(map[string]struct{})

	// 1. Evaluate locally registered WHIP sessions.
	for _, sess := range sessions {
		if livekit.IsLoopbackRoom(sess.RoomName) {
			continue
		}
		tracked, hasTracked := trackedByID[sess.IngressID]
		remote, hasRemote := remoteByID[sess.IngressID]

		if isProtectedWHIPStatus(tracked.Status) || isProtectedRemoteIngress(remote) {
			r.clearFirstSeenIdle(sess.IngressID)
			continue
		}
		// Keep sessions that have been marked live locally unless explicitly stale/ended.
		if isProtectedWHIPStatus(sess.Status) && (!hasRemote || isProtectedRemoteIngress(remote)) {
			r.clearFirstSeenIdle(sess.IngressID)
			continue
		}

		lastActive := latestTime(sess.CreatedAt, sess.UpdatedAt)
		if hasTracked && tracked.UpdatedAt != nil && !tracked.UpdatedAt.IsZero() {
			lastActive = latestTime(lastActive, *tracked.UpdatedAt)
		}
		expiredByIdleTTL := !lastActive.IsZero() && now.Sub(lastActive) >= r.idleTTL
		expiredByDeadline := sess.IdleExpiresAt != nil && !sess.IdleExpiresAt.IsZero() && !now.Before(sess.IdleExpiresAt.UTC())
		if !expiredByIdleTTL && !expiredByDeadline {
			continue
		}

		reason := "idle_ttl_expired"
		if hasTracked && tracked.Status == presence.LiveStreamStatusError {
			reason = "stale_error"
		} else if hasRemote && strings.EqualFold(remote.Status, "ENDPOINT_ERROR") {
			reason = "stale_error"
		}

		st := streamFromSession(sess)
		if hasTracked {
			st = mergeTrackedWithSession(tracked, sess)
		}
		seenCandidates[sess.IngressID] = struct{}{}
		candidates = append(candidates, reapCandidate{
			ingressID: sess.IngressID,
			channelID: firstNonEmptyStr(st.ChannelID, sess.ChannelID),
			roomName:  firstNonEmptyStr(st.RoomName, sess.RoomName),
			nodeID:    sess.NodeID,
			stream:    st,
			reason:    reason,
		})
	}

	// 2. Reconcile orphaned remote WHIP Ingress endpoints absent from local registry
	// (e.g., after a control-plane restart). Track first-seen idle time before reaping.
	{
		activeRemoteIDs := make(map[string]struct{}, len(remoteByID))
		for id, remote := range remoteByID {
			activeRemoteIDs[id] = struct{}{}
			if _, inSessions := sessionByID[id]; inSessions {
				r.clearFirstSeenIdle(id)
				continue
			}
			if !strings.EqualFold(strings.TrimSpace(remote.InputType), "WHIP_INPUT") {
				r.clearFirstSeenIdle(id)
				continue
			}
			tracked, hasTracked := trackedByID[id]
			if isProtectedWHIPStatus(tracked.Status) || isProtectedRemoteIngress(remote) {
				r.clearFirstSeenIdle(id)
				continue
			}
			firstSeen := r.recordFirstSeenIdle(id, now)
			if hasTracked && tracked.UpdatedAt != nil && !tracked.UpdatedAt.IsZero() {
				if tracked.Status == presence.LiveStreamStatusPending || tracked.Status == presence.LiveStreamStatusError {
					firstSeen = earliestTime(firstSeen, *tracked.UpdatedAt)
				} else {
					firstSeen = latestTime(firstSeen, *tracked.UpdatedAt)
				}
			}
			if now.Sub(firstSeen) < r.idleTTL {
				continue
			}
			channelID := tracked.ChannelID
			if channelID == "" && r.channels != nil {
				if ch, ok := r.channels.GetByRoomName(remote.RoomName); ok {
					channelID = ch.ID
				}
			}
			st := tracked
			if !hasTracked {
				startedAt := firstSeen
				updatedAt := now
				st = presence.LiveStream{
					StreamID:            id,
					ChannelID:           channelID,
					RoomName:            remote.RoomName,
					Source:              presence.LiveStreamSourceWHIP,
					IngressID:           id,
					ParticipantIdentity: remote.ParticipantIdentity,
					Title:               remote.Name,
					Status:              remoteStatusToLiveStatus(remote.Status),
					HasAudio:            false,
					HasVideo:            false,
					StartedAt:           &startedAt,
					UpdatedAt:           &updatedAt,
				}
			}
			if _, dup := seenCandidates[id]; !dup {
				candidates = append(candidates, reapCandidate{
					ingressID: id,
					channelID: channelID,
					roomName:  remote.RoomName,
					stream:    st,
					reason:    "orphan_idle_ttl_expired",
				})
			}
		}
		r.pruneFirstSeenIdle(activeRemoteIDs)
	}

	reaped := 0
	for _, cand := range candidates {
		if ctx.Err() != nil {
			break
		}
		targetIngress := r.ingress
		if r.ingressForNode != nil && strings.TrimSpace(cand.nodeID) != "" {
			if resolved := r.ingressForNode(cand.nodeID); resolved != nil {
				targetIngress = resolved
			}
		}
		if targetIngress == nil {
			continue
		}
		delCtx, cancelDel := context.WithTimeout(ctx, roomCallTimeout)
		_, err := targetIngress.DeleteIngress(delCtx, cand.ingressID)
		cancelDel()
		if err != nil && !errors.Is(err, livekit.ErrIngressNotFound) {
			r.logger.Warn("failed to reap idle WHIP ingress",
				"ingress_id", cand.ingressID,
				"channel_id", cand.channelID,
				"room_name", cand.roomName,
				"error", err,
			)
			continue
		}

		if r.liveSessions != nil {
			r.liveSessions.delete(cand.ingressID)
		}
		r.clearFirstSeenIdle(cand.ingressID)

		emittedByTracker := false
		if r.presence != nil {
			_, emittedByTracker = r.presence.RemoveLiveStream(cand.roomName, cand.ingressID)
		}
		if !emittedByTracker && r.publicEvents != nil {
			r.publicEvents.PublishLiveStreamChange(presence.LiveStreamChangeEvent{
				Action:    presence.LiveStreamActionEnded,
				ChannelID: cand.channelID,
				RoomName:  cand.roomName,
				Stream:    cand.stream,
			})
		}

		if r.eventLog != nil {
			r.eventLog.Record("whip_ingress_reaped", cand.ingressID, map[string]any{
				"ingress_id":       cand.ingressID,
				"channel_id":       cand.channelID,
				"room_name":        cand.roomName,
				"reason":           cand.reason,
				"idle_ttl_seconds": int64(r.idleTTL.Seconds()),
			})
		}
		r.logger.Info("reaped idle WHIP ingress",
			"ingress_id", cand.ingressID,
			"channel_id", cand.channelID,
			"room_name", cand.roomName,
			"reason", cand.reason,
		)
		reaped++
	}
	return reaped
}

func (r *WHIPReaper) recordFirstSeenIdle(ingressID string, now time.Time) time.Time {
	r.mu.Lock()
	defer r.mu.Unlock()
	if ts, ok := r.firstSeenIdle[ingressID]; ok {
		return ts
	}
	r.firstSeenIdle[ingressID] = now
	return now
}

func (r *WHIPReaper) clearFirstSeenIdle(ingressID string) {
	r.mu.Lock()
	delete(r.firstSeenIdle, ingressID)
	r.mu.Unlock()
}

func (r *WHIPReaper) pruneFirstSeenIdle(keep map[string]struct{}) {
	r.mu.Lock()
	defer r.mu.Unlock()
	for id := range r.firstSeenIdle {
		if _, ok := keep[id]; !ok {
			delete(r.firstSeenIdle, id)
		}
	}
}

func isProtectedWHIPStatus(status string) bool {
	switch strings.ToLower(strings.TrimSpace(status)) {
	case presence.LiveStreamStatusLive, presence.LiveStreamStatusBuffering:
		return true
	default:
		return false
	}
}

func isProtectedRemoteIngress(item livekit.IngressSnapshot) bool {
	switch strings.ToUpper(strings.TrimSpace(item.Status)) {
	case "ENDPOINT_PUBLISHING", "ENDPOINT_BUFFERING":
		return true
	default:
		return false
	}
}

func remoteStatusToLiveStatus(status string) string {
	switch strings.ToUpper(strings.TrimSpace(status)) {
	case "ENDPOINT_BUFFERING":
		return presence.LiveStreamStatusBuffering
	case "ENDPOINT_PUBLISHING":
		return presence.LiveStreamStatusLive
	case "ENDPOINT_ERROR":
		return presence.LiveStreamStatusError
	default:
		return presence.LiveStreamStatusPending
	}
}

func latestTime(a, b time.Time) time.Time {
	if a.IsZero() {
		return b.UTC()
	}
	if b.IsZero() {
		return a.UTC()
	}
	if b.After(a) {
		return b.UTC()
	}
	return a.UTC()
}

func earliestTime(a, b time.Time) time.Time {
	if a.IsZero() {
		return b.UTC()
	}
	if b.IsZero() {
		return a.UTC()
	}
	if b.Before(a) {
		return b.UTC()
	}
	return a.UTC()
}

func firstNonEmptyStr(a, b string) string {
	if trimmed := strings.TrimSpace(a); trimmed != "" {
		return trimmed
	}
	return strings.TrimSpace(b)
}
