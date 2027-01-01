package events

import (
	"maps"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/livekit"
)

const (
	// DefaultLogCapacity is the default ring-buffer size for diagnostic events.
	DefaultLogCapacity = 256
	// DefaultListLimit is the default maximum number of events returned by List.
	DefaultListLimit = 50
	// DefaultSubscriberBuffer is the default per-subscriber buffered event capacity.
	DefaultSubscriberBuffer = 64
)

// Event represents a single structured control-plane diagnostic event.
type Event struct {
	ID        uint64         `json:"id"`
	Timestamp time.Time      `json:"timestamp"`
	Type      string         `json:"type"`
	Summary   string         `json:"summary"`
	Data      map[string]any `json:"data,omitempty"`
}

// Subscription represents a bounded, non-blocking live event subscriber.
type Subscription struct {
	Events <-chan Event

	log       *Log
	ch        chan Event
	types     map[string]struct{}
	dropped   atomic.Uint64
	closeOnce sync.Once
}

// TakeDropped returns and resets the number of events dropped for this
// subscriber due to slow consumption since the last call.
func (s *Subscription) TakeDropped() uint64 {
	if s == nil {
		return 0
	}
	return s.dropped.Swap(0)
}

// Close unsubscribes and closes the subscription event channel.
func (s *Subscription) Close() {
	if s == nil {
		return
	}
	s.closeOnce.Do(func() {
		if s.log != nil {
			s.log.unsubscribe(s)
		}
	})
}

func (s *Subscription) matches(eventType string) bool {
	if len(s.types) == 0 {
		return true
	}
	_, ok := s.types[eventType]
	return ok
}

// Log is a thread-safe fixed-capacity ring buffer of recent diagnostic events.
type Log struct {
	mu            sync.RWMutex
	capacity      int
	nextID        uint64
	totalRecorded uint64
	mcpToolCalls  uint64
	mcpToolErrors uint64
	items         []Event
	subs          map[*Subscription]struct{}
	now           func() time.Time
}

// NewLog creates a diagnostic event ring buffer with the given capacity.
// Non-positive capacities fall back to DefaultLogCapacity.
func NewLog(capacity int) *Log {
	if capacity <= 0 {
		capacity = DefaultLogCapacity
	}
	return &Log{
		capacity: capacity,
		nextID:   1,
		items:    make([]Event, 0, capacity),
		subs:     make(map[*Subscription]struct{}),
		now:      func() time.Time { return time.Now().UTC() },
	}
}

// Record appends a new redacted event to the ring buffer, evicting the oldest
// entry if full, and fans out non-blockingly to active subscribers.
func (l *Log) Record(eventType, summary string, data map[string]any) Event {
	if l == nil {
		return Event{}
	}
	l.mu.Lock()
	defer l.mu.Unlock()

	var redacted map[string]any
	if len(data) > 0 {
		redacted = RedactMap(data)
	}
	ev := Event{
		ID:        l.nextID,
		Timestamp: l.now(),
		Type:      strings.TrimSpace(eventType),
		Summary:   RedactString(strings.TrimSpace(summary)),
		Data:      redacted,
	}
	l.nextID++
	l.totalRecorded++
	if ev.Type == "mcp_tool_call" {
		l.mcpToolCalls++
		if isErr, ok := redacted["is_error"].(bool); ok && isErr {
			l.mcpToolErrors++
		}
	}

	if len(l.items) >= l.capacity {
		copy(l.items, l.items[1:])
		l.items[len(l.items)-1] = ev
	} else {
		l.items = append(l.items, ev)
	}

	for sub := range l.subs {
		if !sub.matches(ev.Type) {
			continue
		}
		select {
		case sub.ch <- cloneEvent(ev):
		default:
			// Drop the oldest unread event so slow subscribers never block Record.
			select {
			case <-sub.ch:
				sub.dropped.Add(1)
			default:
			}
			select {
			case sub.ch <- cloneEvent(ev):
			default:
				sub.dropped.Add(1)
			}
		}
	}

	return cloneEvent(ev)
}

// Subscribe registers a bounded subscriber for live events matching types
// (empty matches all event types).
func (l *Log) Subscribe(bufferSize int, types []string) *Subscription {
	_, _, sub := l.SubscribeWithReplay(0, bufferSize, types)
	return sub
}

// SubscribeWithReplay atomically collects retained events with ID > afterID
// matching types and registers a live subscriber so no events are missed or
// duplicated across the replay handoff. The returned gap boolean is true when
// events strictly after afterID were already evicted or the log was reset.
func (l *Log) SubscribeWithReplay(afterID uint64, bufferSize int, types []string) (replayed []Event, gap bool, sub *Subscription) {
	if l == nil {
		ch := make(chan Event)
		close(ch)
		return nil, false, &Subscription{Events: ch}
	}
	if bufferSize <= 0 {
		bufferSize = DefaultSubscriberBuffer
	}
	typeSet := makeTypeFilter(types)

	ch := make(chan Event, bufferSize)
	sub = &Subscription{
		Events: ch,
		log:    l,
		ch:     ch,
		types:  typeSet,
	}

	l.mu.Lock()
	defer l.mu.Unlock()

	if afterID > 0 {
		replayed, gap = l.listAfterLocked(afterID, typeSet)
	}
	l.subs[sub] = struct{}{}
	return replayed, gap, sub
}

// ListAfter returns retained events with ID > afterID matching types in
// chronological order, plus whether a replay gap occurred.
func (l *Log) ListAfter(afterID uint64, types []string) ([]Event, bool) {
	if l == nil || afterID == 0 {
		return []Event{}, false
	}
	typeSet := makeTypeFilter(types)
	l.mu.RLock()
	defer l.mu.RUnlock()
	return l.listAfterLocked(afterID, typeSet)
}

func (l *Log) listAfterLocked(afterID uint64, typeSet map[string]struct{}) ([]Event, bool) {
	if afterID == 0 {
		return []Event{}, false
	}
	gap := false
	if len(l.items) == 0 {
		if l.nextID > afterID+1 || afterID >= l.nextID {
			gap = true
		}
		return []Event{}, gap
	}
	oldestID := l.items[0].ID
	if oldestID > afterID+1 || afterID >= l.nextID {
		gap = true
	}
	matched := make([]Event, 0, len(l.items))
	for _, ev := range l.items {
		if ev.ID <= afterID {
			continue
		}
		if len(typeSet) > 0 {
			if _, ok := typeSet[ev.Type]; !ok {
				continue
			}
		}
		matched = append(matched, cloneEvent(ev))
	}
	return matched, gap
}

func (l *Log) unsubscribe(sub *Subscription) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if _, ok := l.subs[sub]; ok {
		delete(l.subs, sub)
		close(sub.ch)
	}
}

func makeTypeFilter(types []string) map[string]struct{} {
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

// List returns the last `limit` matching events in chronological order (oldest first).
// An empty eventType returns events of all types.
func (l *Log) List(eventType string, limit int) []Event {
	if l == nil {
		return []Event{}
	}
	filter := strings.TrimSpace(eventType)
	if limit <= 0 {
		limit = DefaultListLimit
	}
	if limit > l.capacity {
		limit = l.capacity
	}

	l.mu.RLock()
	defer l.mu.RUnlock()

	matched := make([]Event, 0, min(len(l.items), limit))
	for _, ev := range l.items {
		if filter != "" && ev.Type != filter {
			continue
		}
		matched = append(matched, cloneEvent(ev))
	}
	if len(matched) > limit {
		matched = matched[len(matched)-limit:]
	}
	return matched
}

// TotalRecorded returns the total number of events recorded since creation or last reset.
func (l *Log) TotalRecorded() uint64 {
	if l == nil {
		return 0
	}
	l.mu.RLock()
	defer l.mu.RUnlock()
	return l.totalRecorded
}

// Len returns the current number of events retained in the ring buffer.
func (l *Log) Len() int {
	if l == nil {
		return 0
	}
	l.mu.RLock()
	defer l.mu.RUnlock()
	return len(l.items)
}

// MCPToolCounts returns the total MCP tool calls and errored calls recorded in this log.
func (l *Log) MCPToolCounts() (calls, errors uint64) {
	if l == nil {
		return 0, 0
	}
	l.mu.RLock()
	defer l.mu.RUnlock()
	return l.mcpToolCalls, l.mcpToolErrors
}

// Reset clears all recorded diagnostic events.
func (l *Log) Reset() {
	if l == nil {
		return
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	l.items = l.items[:0]
	l.nextID = 1
	l.totalRecorded = 0
	l.mcpToolCalls = 0
	l.mcpToolErrors = 0
}

func cloneEvent(ev Event) Event {
	if len(ev.Data) > 0 {
		ev.Data = CloneMap(ev.Data)
	}
	return ev
}

// ParticipantPresence captures an active participant reconciled from LiveKit webhooks.
type ParticipantPresence struct {
	Identity    string    `json:"identity"`
	DisplayName string    `json:"display_name"`
	JoinedAt    time.Time `json:"joined_at"`
}

// RoomPresence captures an active LiveKit room and its participants.
type RoomPresence struct {
	RoomName     string                         `json:"room_name"`
	StartedAt    time.Time                      `json:"started_at"`
	Participants map[string]ParticipantPresence `json:"participants"`
}

const (
	// PresenceSourceNone indicates no presence update has been observed yet.
	PresenceSourceNone = "none"
	// PresenceSourceWebhook indicates presence was last updated from a LiveKit webhook.
	PresenceSourceWebhook = "webhook"
	// PresenceSourceLiveKitPoll indicates presence was last updated by polling LiveKit.
	PresenceSourceLiveKitPoll = "livekit_poll"
	// DefaultPresenceStaleAfter is the default threshold before presence is flagged stale.
	DefaultPresenceStaleAfter = 2 * time.Minute
)

// PresenceFreshness describes the origin and recency of a presence snapshot.
type PresenceFreshness struct {
	Source        string     `json:"source"`
	LastUpdatedAt *time.Time `json:"last_updated_at,omitempty"`
	Stale         bool       `json:"stale"`
	Warning       string     `json:"warning,omitempty"`
}

// PresenceBackend allows PresenceStore to delegate reads and mutations to a
// single canonical presence tracker without introducing a duplicate store.
type PresenceBackend interface {
	RoomSnapshots() []RoomPresence
	RoomSnapshot(roomName string) (RoomPresence, bool)
	ActiveRoomCount() int
	ApplyWebhookEvent(event, roomName, participantIdentity, participantName string)
	Freshness() PresenceFreshness
	Reset()
}

// PresenceStore tracks live room and participant state reconciled from LiveKit webhooks.
// When constructed with NewPresenceStoreWithBackend, all operations delegate to
// that shared backend so MCP and HTTP/admin APIs read one canonical source of truth.
type PresenceStore struct {
	mu            sync.RWMutex
	backend       PresenceBackend
	rooms         map[string]*RoomPresence
	lastSource    string
	lastUpdatedAt time.Time
	staleAfter    time.Duration
	now           func() time.Time
}

// NewPresenceStore constructs an empty thread-safe standalone PresenceStore.
func NewPresenceStore() *PresenceStore {
	return &PresenceStore{
		rooms:      make(map[string]*RoomPresence),
		lastSource: PresenceSourceNone,
		staleAfter: DefaultPresenceStaleAfter,
		now:        func() time.Time { return time.Now().UTC() },
	}
}

// NewPresenceStoreWithBackend constructs a PresenceStore backed by a shared
// canonical PresenceBackend (such as presence.Tracker).
func NewPresenceStoreWithBackend(backend PresenceBackend) *PresenceStore {
	if backend == nil {
		return NewPresenceStore()
	}
	return &PresenceStore{
		backend:    backend,
		lastSource: PresenceSourceNone,
		staleAfter: DefaultPresenceStaleAfter,
		now:        func() time.Time { return time.Now().UTC() },
	}
}

// ApplyWebhook updates presence state for room_started, room_finished,
// participant_joined, and participant_left webhook events.
func (p *PresenceStore) ApplyWebhook(event, roomName, participantIdentity, participantName string) {
	if p == nil {
		return
	}
	if p.backend != nil {
		p.backend.ApplyWebhookEvent(event, roomName, participantIdentity, participantName)
		return
	}
	event = strings.TrimSpace(event)
	roomName = strings.TrimSpace(roomName)
	participantIdentity = strings.TrimSpace(participantIdentity)
	participantName = strings.TrimSpace(participantName)
	if roomName == "" || livekit.IsLoopbackRoom(roomName) {
		return
	}
	// The hidden server-side mixer (ADR-0009) is never tracked as a participant.
	if livekit.IsMixerIdentity(participantIdentity) && (event == "participant_joined" || event == "participant_left") {
		return
	}

	p.mu.Lock()
	defer p.mu.Unlock()

	now := p.now()
	switch event {
	case "room_started":
		if _, ok := p.rooms[roomName]; !ok {
			p.rooms[roomName] = &RoomPresence{
				RoomName:     roomName,
				StartedAt:    now,
				Participants: make(map[string]ParticipantPresence),
			}
		}
		p.lastSource = PresenceSourceWebhook
		p.lastUpdatedAt = now
	case "room_finished":
		delete(p.rooms, roomName)
		p.lastSource = PresenceSourceWebhook
		p.lastUpdatedAt = now
	case "participant_joined":
		if participantIdentity == "" {
			return
		}
		room, ok := p.rooms[roomName]
		if !ok {
			room = &RoomPresence{
				RoomName:     roomName,
				StartedAt:    now,
				Participants: make(map[string]ParticipantPresence),
			}
			p.rooms[roomName] = room
		}
		displayName := participantName
		if displayName == "" {
			displayName = participantIdentity
		}
		room.Participants[participantIdentity] = ParticipantPresence{
			Identity:    participantIdentity,
			DisplayName: displayName,
			JoinedAt:    now,
		}
		p.lastSource = PresenceSourceWebhook
		p.lastUpdatedAt = now
	case "participant_left":
		if participantIdentity == "" {
			return
		}
		if room, ok := p.rooms[roomName]; ok {
			delete(room.Participants, participantIdentity)
		}
		p.lastSource = PresenceSourceWebhook
		p.lastUpdatedAt = now
	}
}

// Snapshot returns a deep copy of all active rooms sorted by room name.
func (p *PresenceStore) Snapshot() []RoomPresence {
	if p == nil {
		return []RoomPresence{}
	}
	if p.backend != nil {
		return p.backend.RoomSnapshots()
	}
	p.mu.RLock()
	defer p.mu.RUnlock()

	out := make([]RoomPresence, 0, len(p.rooms))
	for _, room := range p.rooms {
		if livekit.IsLoopbackRoom(room.RoomName) {
			continue
		}
		out = append(out, cloneRoomPresence(room))
	}
	sort.Slice(out, func(i, j int) bool {
		return out[i].RoomName < out[j].RoomName
	})
	return out
}

// Room returns a deep copy of the named active room, if present.
func (p *PresenceStore) Room(roomName string) (RoomPresence, bool) {
	if p == nil {
		return RoomPresence{}, false
	}
	if p.backend != nil {
		return p.backend.RoomSnapshot(roomName)
	}
	roomName = strings.TrimSpace(roomName)
	if livekit.IsLoopbackRoom(roomName) {
		return RoomPresence{}, false
	}
	p.mu.RLock()
	defer p.mu.RUnlock()

	room, ok := p.rooms[roomName]
	if !ok {
		return RoomPresence{}, false
	}
	return cloneRoomPresence(room), true
}

// ActiveRoomCount returns the number of currently active rooms.
func (p *PresenceStore) ActiveRoomCount() int {
	if p == nil {
		return 0
	}
	if p.backend != nil {
		return p.backend.ActiveRoomCount()
	}
	p.mu.RLock()
	defer p.mu.RUnlock()
	count := 0
	for roomName := range p.rooms {
		if livekit.IsLoopbackRoom(roomName) {
			continue
		}
		count++
	}
	return count
}

// Freshness reports the origin and staleness of the underlying presence state.
func (p *PresenceStore) Freshness() PresenceFreshness {
	if p == nil {
		return PresenceFreshness{
			Source:  PresenceSourceNone,
			Stale:   true,
			Warning: "presence store is not configured",
		}
	}
	if p.backend != nil {
		return p.backend.Freshness()
	}
	p.mu.RLock()
	defer p.mu.RUnlock()
	return ComputePresenceFreshness(p.lastSource, p.lastUpdatedAt, p.staleAfter, p.now())
}

// ParticipantCount returns the total number of active participants across all rooms.
func (p *PresenceStore) ParticipantCount() int {
	if p == nil {
		return 0
	}
	if p.backend != nil {
		total := 0
		for _, room := range p.backend.RoomSnapshots() {
			total += len(room.Participants)
		}
		return total
	}
	p.mu.RLock()
	defer p.mu.RUnlock()
	total := 0
	for _, room := range p.rooms {
		if livekit.IsLoopbackRoom(room.RoomName) {
			continue
		}
		total += len(room.Participants)
	}
	return total
}

// Reset clears all tracked rooms and participants.
func (p *PresenceStore) Reset() {
	if p == nil {
		return
	}
	if p.backend != nil {
		p.backend.Reset()
		return
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	clear(p.rooms)
	p.lastSource = PresenceSourceNone
	p.lastUpdatedAt = time.Time{}
}

// ComputePresenceFreshness builds a standardized PresenceFreshness indicator.
func ComputePresenceFreshness(source string, lastUpdated time.Time, staleAfter time.Duration, now time.Time) PresenceFreshness {
	source = strings.TrimSpace(source)
	if source == "" {
		source = PresenceSourceNone
	}
	if staleAfter <= 0 {
		staleAfter = DefaultPresenceStaleAfter
	}
	if lastUpdated.IsZero() {
		return PresenceFreshness{
			Source:  source,
			Stale:   true,
			Warning: "presence has not been updated from webhook or livekit_poll yet",
		}
	}
	ts := lastUpdated.UTC()
	stale := now.UTC().Sub(ts) > staleAfter
	f := PresenceFreshness{
		Source:        source,
		LastUpdatedAt: &ts,
		Stale:         stale,
	}
	if stale {
		f.Warning = "presence snapshot is stale; awaiting fresh webhook or livekit_poll update"
	}
	return f
}

func cloneRoomPresence(room *RoomPresence) RoomPresence {
	participants := make(map[string]ParticipantPresence, len(room.Participants))
	maps.Copy(participants, room.Participants)
	return RoomPresence{
		RoomName:     room.RoomName,
		StartedAt:    room.StartedAt,
		Participants: participants,
	}
}
