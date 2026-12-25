package api

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/HOTXIANG/mumbo/server/internal/channel"
	"github.com/HOTXIANG/mumbo/server/internal/livekit"
	"github.com/HOTXIANG/mumbo/server/internal/message"
	"github.com/HOTXIANG/mumbo/server/internal/presence"
)

const (
	defaultPublicEventCapacity   = 256
	defaultPublicSubscriberQueue = 64
)

// PublicEventType enumerates the client-facing real-time event types pushed
// over GET /api/v1/events.
const (
	PublicEventChannelCreated    = "channel_created"
	PublicEventChannelUpdated    = "channel_updated"
	PublicEventChannelDeleted    = "channel_deleted"
	PublicEventPresenceUpdated   = "presence_updated"
	PublicEventMessageCreated    = "message_created"
	PublicEventLiveStreamStarted = "live_stream_started"
	PublicEventLiveStreamUpdated = "live_stream_updated"
	PublicEventLiveStreamEnded   = "live_stream_ended"
)

// PublicEvent is the JSON payload emitted for each Server-Sent Event frame on
// GET /api/v1/events. It intentionally contains only public channel metadata,
// public channel/tree messages, participant presence snapshots, and sanitized
// live stream metadata (never direct messages, stream keys, WHIP URLs, secrets,
// JWTs, or admin telemetry).
type PublicEvent struct {
	ID           uint64                  `json:"id"`
	Timestamp    time.Time               `json:"timestamp"`
	Type         string                  `json:"type"`
	ChannelID    string                  `json:"channel_id,omitempty"`
	RoomName     string                  `json:"room_name,omitempty"`
	Identity     string                  `json:"identity,omitempty"`
	Action       string                  `json:"action,omitempty"`
	Channel      *channel.Channel        `json:"channel,omitempty"`
	Participants *[]presence.Participant `json:"participants,omitempty"`
	Message      *message.Message        `json:"message,omitempty"`
	LiveStream   *presence.LiveStream    `json:"live_stream,omitempty"`
}

type publicEventSub struct {
	events    <-chan PublicEvent
	hub       *PublicEventHub
	ch        chan PublicEvent
	types     map[string]struct{}
	dropped   atomic.Uint64
	closeOnce sync.Once
}

func (sub *publicEventSub) takeDropped() uint64 {
	if sub == nil {
		return 0
	}
	return sub.dropped.Swap(0)
}

func (sub *publicEventSub) close() {
	if sub == nil {
		return
	}
	sub.closeOnce.Do(func() {
		if sub.hub != nil {
			sub.hub.unsubscribe(sub)
		}
	})
}

func (sub *publicEventSub) matches(eventType string) bool {
	if len(sub.types) == 0 {
		return true
	}
	_, ok := sub.types[eventType]
	return ok
}

// PublicEventHub is a thread-safe, bounded ring-buffer broadcast hub for
// client-facing channel and presence events. Slow subscribers drop their oldest
// unread frame and never block producers.
type PublicEventHub struct {
	mu       sync.RWMutex
	capacity int
	nextID   uint64
	items    []PublicEvent
	subs     map[*publicEventSub]struct{}
	now      func() time.Time
}

// NewPublicEventHub constructs a bounded PublicEventHub.
func NewPublicEventHub(capacity int) *PublicEventHub {
	if capacity <= 0 {
		capacity = defaultPublicEventCapacity
	}
	return &PublicEventHub{
		capacity: capacity,
		nextID:   1,
		items:    make([]PublicEvent, 0, capacity),
		subs:     make(map[*publicEventSub]struct{}),
		now:      func() time.Time { return time.Now().UTC() },
	}
}

// SubscriberCount returns the number of currently active SSE subscribers.
func (h *PublicEventHub) SubscriberCount() int {
	if h == nil {
		return 0
	}
	h.mu.RLock()
	defer h.mu.RUnlock()
	return len(h.subs)
}

// Publish appends ev to the ring buffer and delivers a copy non-blockingly to
// every matching subscriber.
func (h *PublicEventHub) Publish(ev PublicEvent) PublicEvent {
	if h == nil {
		return PublicEvent{}
	}
	ev.Type = sanitizeSSEField(ev.Type)
	if !isAllowedPublicEventType(ev.Type) {
		return PublicEvent{}
	}
	// Fail closed: private direct messages must never enter the public SSE hub.
	if ev.Message != nil && (ev.Message.Scope == message.ScopeDirect || ev.Message.RecipientIdentity != "") {
		return PublicEvent{}
	}

	h.mu.Lock()
	defer h.mu.Unlock()

	ev.ID = h.nextID
	ev.Timestamp = h.now()
	h.nextID++
	ev = clonePublicEvent(ev)

	if len(h.items) >= h.capacity {
		copy(h.items, h.items[1:])
		h.items[len(h.items)-1] = ev
	} else {
		h.items = append(h.items, ev)
	}

	for sub := range h.subs {
		if !sub.matches(ev.Type) {
			continue
		}
		select {
		case sub.ch <- clonePublicEvent(ev):
		default:
			// Drop oldest unread event so slow clients never stall mutations.
			select {
			case <-sub.ch:
				sub.dropped.Add(1)
			default:
			}
			select {
			case sub.ch <- clonePublicEvent(ev):
			default:
				sub.dropped.Add(1)
			}
		}
	}
	return clonePublicEvent(ev)
}

func (h *PublicEventHub) subscribeWithReplay(afterID uint64, bufferSize int, types []string) ([]PublicEvent, bool, *publicEventSub) {
	if bufferSize <= 0 {
		bufferSize = defaultPublicSubscriberQueue
	}
	typeSet := makePublicEventFilter(types)
	ch := make(chan PublicEvent, bufferSize)
	sub := &publicEventSub{
		events: ch,
		hub:    h,
		ch:     ch,
		types:  typeSet,
	}

	h.mu.Lock()
	defer h.mu.Unlock()

	var (
		replayed []PublicEvent
		gap      bool
	)
	if afterID > 0 {
		replayed, gap = h.listAfterLocked(afterID, typeSet)
	}
	h.subs[sub] = struct{}{}
	return replayed, gap, sub
}

func (h *PublicEventHub) listAfterLocked(afterID uint64, typeSet map[string]struct{}) ([]PublicEvent, bool) {
	if afterID == 0 {
		return nil, false
	}
	if len(h.items) == 0 {
		gap := h.nextID > afterID+1 || afterID >= h.nextID
		return nil, gap
	}
	oldestID := h.items[0].ID
	gap := oldestID > afterID+1 || afterID >= h.nextID
	matched := make([]PublicEvent, 0, len(h.items))
	for _, ev := range h.items {
		if ev.ID <= afterID {
			continue
		}
		if len(typeSet) > 0 {
			if _, ok := typeSet[ev.Type]; !ok {
				continue
			}
		}
		matched = append(matched, clonePublicEvent(ev))
	}
	return matched, gap
}

func (h *PublicEventHub) unsubscribe(sub *publicEventSub) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if _, ok := h.subs[sub]; ok {
		delete(h.subs, sub)
		close(sub.ch)
	}
}

// PublishChannelChange converts a channel.ChangeEvent into a PublicEvent and broadcasts it.
func (h *PublicEventHub) PublishChannelChange(ev channel.ChangeEvent) {
	if h == nil {
		return
	}
	pub := PublicEvent{
		Type:      string(ev.Type),
		ChannelID: ev.ChannelID,
	}
	if ev.Channel != nil {
		pub.RoomName = ev.Channel.RoomName()
		if ev.Type != channel.EventDeleted {
			copied := clonePublicChannel(*ev.Channel)
			pub.Channel = &copied
		}
	}
	h.Publish(pub)
}

// PublishPresenceChange converts a presence.ChangeEvent into a PublicEvent and broadcasts it.
func (h *PublicEventHub) PublishPresenceChange(ev presence.ChangeEvent) {
	if h == nil || livekit.IsLoopbackRoom(ev.RoomName) {
		return
	}
	list := make([]presence.Participant, 0, len(ev.Participants))
	for _, p := range ev.Participants {
		if livekit.IsLoopbackRoom(p.RoomName) {
			continue
		}
		list = append(list, p)
	}
	h.Publish(PublicEvent{
		Type:         PublicEventPresenceUpdated,
		Action:       ev.Action,
		ChannelID:    ev.ChannelID,
		RoomName:     ev.RoomName,
		Identity:     ev.Identity,
		Participants: &list,
	})
}

// PublishMessageCreated broadcasts a public channel/tree message on GET /api/v1/events.
// Direct messages are strictly refused and never emitted publicly.
func (h *PublicEventHub) PublishMessageCreated(msg message.Message, roomName string) {
	if h == nil || msg.Scope == message.ScopeDirect || msg.RecipientIdentity != "" {
		return
	}
	copied := msg
	h.Publish(PublicEvent{
		Type:      PublicEventMessageCreated,
		ChannelID: msg.ChannelID,
		RoomName:  roomName,
		Identity:  msg.SenderIdentity,
		Message:   &copied,
	})
}

// PublishLiveStreamChange converts a presence.LiveStreamChangeEvent into a
// sanitized PublicEvent and broadcasts it over GET /api/v1/events.
// Private loopback rooms are strictly dropped.
func (h *PublicEventHub) PublishLiveStreamChange(ev presence.LiveStreamChangeEvent) {
	if h == nil {
		return
	}
	roomName := strings.TrimSpace(ev.RoomName)
	if roomName == "" {
		roomName = strings.TrimSpace(ev.Stream.RoomName)
	}
	if livekit.IsLoopbackRoom(roomName) || livekit.IsLoopbackRoom(ev.Stream.RoomName) {
		return
	}
	stream := clonePublicLiveStream(ev.Stream)
	if stream.RoomName == "" {
		stream.RoomName = roomName
	}
	channelID := strings.TrimSpace(ev.ChannelID)
	if channelID == "" {
		channelID = stream.ChannelID
	}
	if stream.ChannelID == "" {
		stream.ChannelID = channelID
	}
	h.Publish(PublicEvent{
		Type:       strings.TrimSpace(ev.Action),
		ChannelID:  channelID,
		RoomName:   roomName,
		Identity:   stream.ParticipantIdentity,
		LiveStream: &stream,
	})
}

func (s *Server) handleEventsStream(w http.ResponseWriter, r *http.Request) {
	if s.publicEvents == nil {
		writeError(w, http.StatusServiceUnavailable, "events_unavailable", "event stream is not configured")
		return
	}

	var afterID uint64
	if rawLastID := strings.TrimSpace(r.Header.Get("Last-Event-ID")); rawLastID != "" {
		parsed, err := strconv.ParseUint(rawLastID, 10, 64)
		if err != nil {
			writeError(w, http.StatusBadRequest, "invalid_last_event_id", "Last-Event-ID must be a non-negative integer")
			return
		}
		afterID = parsed
	}

	types := parseSSETypeFilters(r.URL.Query()["types"])
	heartbeatInterval := s.sseHeartbeat
	if heartbeatInterval <= 0 {
		heartbeatInterval = defaultSSEHeartbeat
	}

	// Clear per-response write deadline so SSE connections survive past the
	// server's default WriteTimeout.
	rc := http.NewResponseController(w)
	if err := rc.SetWriteDeadline(time.Time{}); err != nil && !errors.Is(err, http.ErrNotSupported) {
		s.logger.Warn("failed to clear SSE write deadline", "error", err)
	}

	headers := w.Header()
	headers.Set("Content-Type", "text/event-stream; charset=utf-8")
	headers.Set("Cache-Control", "no-store, no-transform")
	headers.Set("Connection", "keep-alive")
	headers.Set("X-Accel-Buffering", "no")
	w.WriteHeader(http.StatusOK)

	if err := flushSSE(rc); err != nil && !errors.Is(err, http.ErrNotSupported) {
		return
	}

	replayed, gap, sub := s.publicEvents.subscribeWithReplay(afterID, s.publicSubBuffer(), types)
	defer sub.close()

	if gap {
		if err := writeSSELagEvent(w, map[string]any{
			"reason":   "replay_gap",
			"after_id": afterID,
		}); err != nil {
			return
		}
	}
	for _, ev := range replayed {
		if err := writePublicSSEEvent(w, ev); err != nil {
			return
		}
	}
	if _, err := io.WriteString(w, ": connected\n\n"); err != nil {
		return
	}
	if err := flushSSE(rc); err != nil && !errors.Is(err, http.ErrNotSupported) {
		return
	}

	ticker := time.NewTicker(heartbeatInterval)
	defer ticker.Stop()

	ctx := r.Context()
	for {
		select {
		case <-ctx.Done():
			return
		case ev, ok := <-sub.events:
			if !ok {
				return
			}
			if dropped := sub.takeDropped(); dropped > 0 {
				if err := writeSSELagEvent(w, map[string]any{
					"reason":  "slow_consumer",
					"dropped": dropped,
				}); err != nil {
					return
				}
			}
			if err := writePublicSSEEvent(w, ev); err != nil {
				return
			}
			if err := flushSSE(rc); err != nil && !errors.Is(err, http.ErrNotSupported) {
				return
			}
		case <-ticker.C:
			if dropped := sub.takeDropped(); dropped > 0 {
				if err := writeSSELagEvent(w, map[string]any{
					"reason":  "slow_consumer",
					"dropped": dropped,
				}); err != nil {
					return
				}
			}
			if _, err := io.WriteString(w, ": keepalive\n\n"); err != nil {
				return
			}
			if err := flushSSE(rc); err != nil && !errors.Is(err, http.ErrNotSupported) {
				return
			}
		}
	}
}

func (s *Server) publicSubBuffer() int {
	if s.publicEventSubBuf > 0 {
		return s.publicEventSubBuf
	}
	return defaultPublicSubscriberQueue
}

func writePublicSSEEvent(w io.Writer, ev PublicEvent) error {
	payload, err := json.Marshal(ev)
	if err != nil {
		return err
	}
	evType := sanitizeSSEField(ev.Type)
	if evType == "" {
		evType = "message"
	}
	_, err = fmt.Fprintf(w, "id: %d\nevent: %s\ndata: %s\n\n", ev.ID, evType, payload)
	return err
}

func isAllowedPublicEventType(evType string) bool {
	switch evType {
	case PublicEventChannelCreated,
		PublicEventChannelUpdated,
		PublicEventChannelDeleted,
		PublicEventPresenceUpdated,
		PublicEventMessageCreated,
		PublicEventLiveStreamStarted,
		PublicEventLiveStreamUpdated,
		PublicEventLiveStreamEnded:
		return true
	default:
		return false
	}
}

func makePublicEventFilter(types []string) map[string]struct{} {
	if len(types) == 0 {
		return nil
	}
	var set map[string]struct{}
	for _, t := range types {
		name := strings.TrimSpace(t)
		if name == "" {
			continue
		}
		if set == nil {
			set = make(map[string]struct{})
		}
		set[name] = struct{}{}
	}
	return set
}

func clonePublicEvent(ev PublicEvent) PublicEvent {
	if ev.Channel != nil {
		c := clonePublicChannel(*ev.Channel)
		ev.Channel = &c
	}
	if ev.Participants != nil {
		list := make([]presence.Participant, len(*ev.Participants))
		copy(list, *ev.Participants)
		ev.Participants = &list
	}
	if ev.Message != nil {
		m := *ev.Message
		ev.Message = &m
	}
	if ev.LiveStream != nil {
		s := clonePublicLiveStream(*ev.LiveStream)
		ev.LiveStream = &s
	}
	return ev
}

func clonePublicLiveStream(s presence.LiveStream) presence.LiveStream {
	if s.EnableTranscoding != nil {
		v := *s.EnableTranscoding
		s.EnableTranscoding = &v
	}
	if s.HasStreamKey != nil {
		v := *s.HasStreamKey
		s.HasStreamKey = &v
	}
	if s.StartedAt != nil {
		v := s.StartedAt.UTC()
		s.StartedAt = &v
	}
	if s.UpdatedAt != nil {
		v := s.UpdatedAt.UTC()
		s.UpdatedAt = &v
	}
	return s
}

func clonePublicChannel(ch channel.Channel) channel.Channel {
	if ch.ParentID != nil {
		p := *ch.ParentID
		ch.ParentID = &p
	}
	return ch
}
