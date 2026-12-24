package presence

import (
	"encoding/json"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/HOTXIANG/mumbo/server/internal/livekit"
)

// Participant represents an active participant tracked in live room presence.
// JSON tags match protocol/openapi.yaml and client contracts byte-for-byte.
type Participant struct {
	Identity    string    `json:"identity"`
	DisplayName string    `json:"display_name"`
	ChannelID   string    `json:"channel_id"`
	RoomName    string    `json:"room_name"`
	IsMuted     bool      `json:"is_muted"`
	JoinedAt    time.Time `json:"joined_at"`
}

// WebhookRoom carries room metadata extracted from a LiveKit webhook payload.
type WebhookRoom struct {
	Name string
}

// WebhookParticipant carries participant metadata extracted from a LiveKit webhook payload.
type WebhookParticipant struct {
	Identity string
	Name     string
	JoinedAt time.Time
}

// WebhookTrack carries track metadata extracted from a LiveKit webhook payload.
type WebhookTrack struct {
	Type   string
	Source string
	Muted  bool
}

// WebhookEvent is the normalized LiveKit webhook event consumed by Tracker.
type WebhookEvent struct {
	Event       string
	Room        WebhookRoom
	Participant WebhookParticipant
	Track       WebhookTrack
}

// ParseWebhookEvent decodes a raw LiveKit webhook JSON payload, accepting both
// protojson camelCase (e.g. joinedAt) and snake_case (e.g. joined_at) field names.
func ParseWebhookEvent(body []byte) (WebhookEvent, error) {
	var raw struct {
		Event string `json:"event"`
		Room  *struct {
			Name string `json:"name"`
		} `json:"room"`
		Participant *struct {
			Identity   string          `json:"identity"`
			Name       string          `json:"name"`
			JoinedAt   json.RawMessage `json:"joined_at"`
			JoinedAtCC json.RawMessage `json:"joinedAt"`
			JoinedAtMs json.RawMessage `json:"joined_at_ms"`
			JoinedMsCC json.RawMessage `json:"joinedAtMs"`
		} `json:"participant"`
		Track *struct {
			Type   json.RawMessage `json:"type"`
			Source json.RawMessage `json:"source"`
			Muted  bool            `json:"muted"`
		} `json:"track"`
	}
	if err := json.Unmarshal(body, &raw); err != nil {
		return WebhookEvent{}, err
	}

	ev := WebhookEvent{
		Event: strings.TrimSpace(raw.Event),
	}
	if raw.Room != nil {
		ev.Room.Name = strings.TrimSpace(raw.Room.Name)
	}
	if raw.Participant != nil {
		ev.Participant.Identity = strings.TrimSpace(raw.Participant.Identity)
		ev.Participant.Name = strings.TrimSpace(raw.Participant.Name)
		ev.Participant.JoinedAt = parseJoinedAt(
			raw.Participant.JoinedAtMs,
			raw.Participant.JoinedMsCC,
			raw.Participant.JoinedAt,
			raw.Participant.JoinedAtCC,
		)
	}
	if raw.Track != nil {
		ev.Track.Type = parseEnumToken(raw.Track.Type)
		ev.Track.Source = parseEnumToken(raw.Track.Source)
		ev.Track.Muted = raw.Track.Muted
	}
	return ev, nil
}

// Tracker maintains thread-safe live participant presence keyed by room name
// and participant identity.
type Tracker struct {
	mu    sync.RWMutex
	rooms map[string]map[string]Participant
	now   func() time.Time
}

// NewTracker creates an empty presence Tracker.
func NewTracker() *Tracker {
	return &Tracker{
		rooms: make(map[string]map[string]Participant),
		now:   func() time.Time { return time.Now().UTC() },
	}
}

// HandleWebhookEvent applies a LiveKit webhook event to the tracker state.
func (t *Tracker) HandleWebhookEvent(ev WebhookEvent, resolveChannel func(roomName string) string) {
	roomName := strings.TrimSpace(ev.Room.Name)
	if roomName == "" {
		return
	}
	channelID := resolveChannelID(resolveChannel, roomName)
	identity := strings.TrimSpace(ev.Participant.Identity)

	t.mu.Lock()
	defer t.mu.Unlock()

	switch strings.TrimSpace(ev.Event) {
	case "room_started":
		if _, ok := t.rooms[roomName]; !ok {
			t.rooms[roomName] = make(map[string]Participant)
		}
	case "room_finished":
		delete(t.rooms, roomName)
	case "participant_joined":
		if identity == "" {
			return
		}
		room := t.ensureRoomLocked(roomName)
		existing, existed := room[identity]
		displayName := strings.TrimSpace(ev.Participant.Name)
		if displayName == "" {
			if existed && existing.DisplayName != "" {
				displayName = existing.DisplayName
			} else {
				displayName = identity
			}
		}
		joinedAt := ev.Participant.JoinedAt.UTC()
		if ev.Participant.JoinedAt.IsZero() {
			if existed && !existing.JoinedAt.IsZero() {
				joinedAt = existing.JoinedAt
			} else {
				joinedAt = t.now().UTC()
			}
		}
		room[identity] = Participant{
			Identity:    identity,
			DisplayName: displayName,
			ChannelID:   channelID,
			RoomName:    roomName,
			IsMuted:     existing.IsMuted,
			JoinedAt:    joinedAt,
		}
	case "participant_left", "participant_connection_aborted":
		if identity == "" {
			return
		}
		if room, ok := t.rooms[roomName]; ok {
			delete(room, identity)
			if len(room) == 0 {
				delete(t.rooms, roomName)
			}
		}
	case "track_published":
		if identity == "" || !isAudioTrack(ev.Track) {
			return
		}
		room := t.ensureRoomLocked(roomName)
		p, existed := room[identity]
		if !existed {
			displayName := strings.TrimSpace(ev.Participant.Name)
			if displayName == "" {
				displayName = identity
			}
			joinedAt := ev.Participant.JoinedAt.UTC()
			if ev.Participant.JoinedAt.IsZero() {
				joinedAt = t.now().UTC()
			}
			p = Participant{
				Identity:    identity,
				DisplayName: displayName,
				ChannelID:   channelID,
				RoomName:    roomName,
				JoinedAt:    joinedAt,
			}
		} else {
			if p.ChannelID == "" {
				p.ChannelID = channelID
			}
			if name := strings.TrimSpace(ev.Participant.Name); name != "" {
				p.DisplayName = name
			}
		}
		p.IsMuted = ev.Track.Muted
		room[identity] = p
	case "track_unpublished":
		if identity == "" || !isAudioTrack(ev.Track) {
			return
		}
		room, ok := t.rooms[roomName]
		if !ok {
			return
		}
		p, ok := room[identity]
		if !ok {
			return
		}
		p.IsMuted = true
		room[identity] = p
	}
}

// Reconcile replaces tracker state with a fresh snapshot from LiveKit.
func (t *Tracker) Reconcile(
	rooms []livekit.RoomSnapshot,
	participantsByRoom map[string][]livekit.ParticipantSnapshot,
	resolveChannel func(roomName string) string,
) {
	next := make(map[string]map[string]Participant, len(rooms))
	for _, r := range rooms {
		roomName := strings.TrimSpace(r.Name)
		if roomName == "" {
			continue
		}
		if _, ok := next[roomName]; !ok {
			next[roomName] = make(map[string]Participant)
		}
	}

	for roomName, participants := range participantsByRoom {
		trimmedRoom := strings.TrimSpace(roomName)
		if trimmedRoom == "" {
			continue
		}
		roomMap, ok := next[trimmedRoom]
		if !ok {
			roomMap = make(map[string]Participant, len(participants))
			next[trimmedRoom] = roomMap
		}
		channelID := resolveChannelID(resolveChannel, trimmedRoom)
		for _, p := range participants {
			identity := strings.TrimSpace(p.Identity)
			if identity == "" {
				continue
			}
			displayName := strings.TrimSpace(p.Name)
			if displayName == "" {
				displayName = identity
			}
			joinedAt := p.JoinedAt.UTC()
			if p.JoinedAt.IsZero() {
				joinedAt = t.now().UTC()
			}
			roomMap[identity] = Participant{
				Identity:    identity,
				DisplayName: displayName,
				ChannelID:   channelID,
				RoomName:    trimmedRoom,
				IsMuted:     p.IsMuted,
				JoinedAt:    joinedAt,
			}
		}
		if len(roomMap) == 0 {
			delete(next, trimmedRoom)
		}
	}

	t.mu.Lock()
	t.rooms = next
	t.mu.Unlock()
}

// RemoveRoom removes all tracked participants for the given LiveKit room.
func (t *Tracker) RemoveRoom(roomName string) {
	roomName = strings.TrimSpace(roomName)
	if roomName == "" {
		return
	}
	t.mu.Lock()
	delete(t.rooms, roomName)
	t.mu.Unlock()
}

// RoomParticipantCount returns the number of active participants in the given room.
func (t *Tracker) RoomParticipantCount(roomName string) int {
	roomName = strings.TrimSpace(roomName)
	if roomName == "" {
		return 0
	}
	t.mu.RLock()
	defer t.mu.RUnlock()
	return len(t.rooms[roomName])
}

// HasParticipant reports whether identity is currently tracked in roomName.
func (t *Tracker) HasParticipant(roomName, identity string) bool {
	roomName = strings.TrimSpace(roomName)
	identity = strings.TrimSpace(identity)
	if roomName == "" || identity == "" {
		return false
	}
	t.mu.RLock()
	defer t.mu.RUnlock()
	_, ok := t.rooms[roomName][identity]
	return ok
}

// ListParticipants returns all active participants sorted deterministically by
// (channel_id, strings.ToLower(display_name), identity). The returned slice is
// always non-nil so JSON encoding emits [] rather than null.
func (t *Tracker) ListParticipants() []Participant {
	t.mu.RLock()
	total := 0
	for _, room := range t.rooms {
		total += len(room)
	}
	out := make([]Participant, 0, total)
	for _, room := range t.rooms {
		for _, p := range room {
			p.JoinedAt = p.JoinedAt.UTC()
			out = append(out, p)
		}
	}
	t.mu.RUnlock()

	sort.Slice(out, func(i, j int) bool {
		if out[i].ChannelID != out[j].ChannelID {
			return out[i].ChannelID < out[j].ChannelID
		}
		li := strings.ToLower(out[i].DisplayName)
		lj := strings.ToLower(out[j].DisplayName)
		if li != lj {
			return li < lj
		}
		return out[i].Identity < out[j].Identity
	})
	return out
}

func (t *Tracker) ensureRoomLocked(roomName string) map[string]Participant {
	room, ok := t.rooms[roomName]
	if !ok {
		room = make(map[string]Participant)
		t.rooms[roomName] = room
	}
	return room
}

func resolveChannelID(fn func(roomName string) string, roomName string) string {
	if fn == nil {
		return ""
	}
	return fn(roomName)
}

func isAudioTrack(tr WebhookTrack) bool {
	kind := strings.ToUpper(strings.TrimSpace(tr.Type))
	if kind == "AUDIO" || kind == "0" {
		return true
	}
	source := strings.ToUpper(strings.TrimSpace(tr.Source))
	if kind == "" && source == "MICROPHONE" {
		return true
	}
	return false
}

func parseEnumToken(raw json.RawMessage) string {
	trimmed := strings.TrimSpace(string(raw))
	if trimmed == "" || trimmed == "null" {
		return ""
	}
	var s string
	if err := json.Unmarshal(raw, &s); err == nil {
		return strings.TrimSpace(s)
	}
	var n int64
	if err := json.Unmarshal(raw, &n); err == nil {
		return strconv.FormatInt(n, 10)
	}
	return ""
}

func parseJoinedAt(msSnake, msCamel, secSnake, secCamel json.RawMessage) time.Time {
	for _, raw := range []json.RawMessage{msSnake, msCamel} {
		if ts, ok := parseUnixTimestamp(raw, true); ok {
			return ts
		}
	}
	for _, raw := range []json.RawMessage{secSnake, secCamel} {
		if ts, ok := parseUnixTimestamp(raw, false); ok {
			return ts
		}
	}
	return time.Time{}
}

func parseUnixTimestamp(raw json.RawMessage, isMillis bool) (time.Time, bool) {
	trimmed := strings.TrimSpace(string(raw))
	if trimmed == "" || trimmed == "null" {
		return time.Time{}, false
	}
	var n int64
	if err := json.Unmarshal(raw, &n); err == nil {
		if n <= 0 {
			return time.Time{}, false
		}
		if isMillis {
			return time.UnixMilli(n).UTC(), true
		}
		return time.Unix(n, 0).UTC(), true
	}
	var s string
	if err := json.Unmarshal(raw, &s); err == nil {
		s = strings.TrimSpace(s)
		if s == "" {
			return time.Time{}, false
		}
		if parsed, err := strconv.ParseInt(s, 10, 64); err == nil {
			if parsed <= 0 {
				return time.Time{}, false
			}
			if isMillis {
				return time.UnixMilli(parsed).UTC(), true
			}
			return time.Unix(parsed, 0).UTC(), true
		}
		if ts, err := time.Parse(time.RFC3339Nano, s); err == nil {
			return ts.UTC(), true
		}
	}
	return time.Time{}, false
}
