package events

import (
	"maps"
	"sort"
	"strings"
	"sync"
	"time"
)

const (
	// DefaultLogCapacity is the default ring-buffer size for diagnostic events.
	DefaultLogCapacity = 256
	// DefaultListLimit is the default maximum number of events returned by List.
	DefaultListLimit = 50
)

// Event represents a single structured control-plane diagnostic event.
type Event struct {
	ID        uint64         `json:"id"`
	Timestamp time.Time      `json:"timestamp"`
	Type      string         `json:"type"`
	Summary   string         `json:"summary"`
	Data      map[string]any `json:"data,omitempty"`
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
		now:      func() time.Time { return time.Now().UTC() },
	}
}

// Record appends a new event to the ring buffer, evicting the oldest entry if full.
func (l *Log) Record(eventType, summary string, data map[string]any) Event {
	if l == nil {
		return Event{}
	}
	l.mu.Lock()
	defer l.mu.Unlock()

	var copied map[string]any
	if len(data) > 0 {
		copied = maps.Clone(data)
	}
	ev := Event{
		ID:        l.nextID,
		Timestamp: l.now(),
		Type:      strings.TrimSpace(eventType),
		Summary:   strings.TrimSpace(summary),
		Data:      copied,
	}
	l.nextID++
	l.totalRecorded++
	if ev.Type == "mcp_tool_call" {
		l.mcpToolCalls++
		if isErr, ok := copied["is_error"].(bool); ok && isErr {
			l.mcpToolErrors++
		}
	}

	if len(l.items) >= l.capacity {
		copy(l.items, l.items[1:])
		l.items[len(l.items)-1] = ev
	} else {
		l.items = append(l.items, ev)
	}
	return cloneEvent(ev)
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
		ev.Data = maps.Clone(ev.Data)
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

// PresenceStore tracks live room and participant state reconciled from LiveKit webhooks.
type PresenceStore struct {
	mu    sync.RWMutex
	rooms map[string]*RoomPresence
	now   func() time.Time
}

// NewPresenceStore constructs an empty thread-safe PresenceStore.
func NewPresenceStore() *PresenceStore {
	return &PresenceStore{
		rooms: make(map[string]*RoomPresence),
		now:   func() time.Time { return time.Now().UTC() },
	}
}

// ApplyWebhook updates presence state for room_started, room_finished,
// participant_joined, and participant_left webhook events.
func (p *PresenceStore) ApplyWebhook(event, roomName, participantIdentity, participantName string) {
	if p == nil {
		return
	}
	event = strings.TrimSpace(event)
	roomName = strings.TrimSpace(roomName)
	participantIdentity = strings.TrimSpace(participantIdentity)
	participantName = strings.TrimSpace(participantName)
	if roomName == "" {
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
	case "room_finished":
		delete(p.rooms, roomName)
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
	case "participant_left":
		if participantIdentity == "" {
			return
		}
		if room, ok := p.rooms[roomName]; ok {
			delete(room.Participants, participantIdentity)
		}
	}
}

// Snapshot returns a deep copy of all active rooms sorted by room name.
func (p *PresenceStore) Snapshot() []RoomPresence {
	if p == nil {
		return []RoomPresence{}
	}
	p.mu.RLock()
	defer p.mu.RUnlock()

	out := make([]RoomPresence, 0, len(p.rooms))
	for _, room := range p.rooms {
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
	roomName = strings.TrimSpace(roomName)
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
	p.mu.RLock()
	defer p.mu.RUnlock()
	return len(p.rooms)
}

// ParticipantCount returns the total number of active participants across all rooms.
func (p *PresenceStore) ParticipantCount() int {
	if p == nil {
		return 0
	}
	p.mu.RLock()
	defer p.mu.RUnlock()
	total := 0
	for _, room := range p.rooms {
		total += len(room.Participants)
	}
	return total
}

// Reset clears all tracked rooms and participants.
func (p *PresenceStore) Reset() {
	if p == nil {
		return
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	clear(p.rooms)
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
