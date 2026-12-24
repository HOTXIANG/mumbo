package presence

import (
	"encoding/json"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/HOTXIANG/mumbo/server/internal/events"
	"github.com/HOTXIANG/mumbo/server/internal/livekit"
)

// ModerationState tracks server-side mute/deafen moderation intent for a participant.
// Deafen invariant: Deafened == true always implies Muted == true, while
// WasMutedBeforeDeafen preserves prior mute intent for restoration on undeafen.
type ModerationState struct {
	Muted                bool `json:"muted"`
	Deafened             bool `json:"deafened"`
	WasMutedBeforeDeafen bool `json:"was_muted_before_deafen"`
}

// Participant represents an active participant tracked in live room presence.
// JSON tags match protocol/openapi.yaml and client contracts byte-for-byte.
type Participant struct {
	Identity       string    `json:"identity"`
	DisplayName    string    `json:"display_name"`
	ChannelID      string    `json:"channel_id"`
	RoomName       string    `json:"room_name"`
	IsMuted        bool      `json:"is_muted"`
	ServerMuted    bool      `json:"server_muted"`
	ServerDeafened bool      `json:"server_deafened"`
	JoinedAt       time.Time `json:"joined_at"`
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

// WebhookEgressInfo carries non-secret metadata extracted from an egress_* webhook payload.
type WebhookEgressInfo struct {
	EgressID string
	RoomName string
	Status   string
	Error    string
}

// WebhookIngressInfo carries non-secret metadata extracted from an ingress_* webhook payload.
// Stream keys are intentionally not parsed or retained.
type WebhookIngressInfo struct {
	IngressID           string
	Name                string
	RoomName            string
	InputType           string
	ParticipantIdentity string
	Status              string
	Error               string
}

// WebhookEvent is the normalized LiveKit webhook event consumed by Tracker.
type WebhookEvent struct {
	Event       string
	Room        WebhookRoom
	Participant WebhookParticipant
	Track       WebhookTrack
	Egress      *WebhookEgressInfo
	Ingress     *WebhookIngressInfo
}

// ParseWebhookEvent decodes a raw LiveKit webhook JSON payload, accepting both
// protojson camelCase (e.g. joinedAt) and snake_case (e.g. joined_at) field names.
func ParseWebhookEvent(body []byte) (WebhookEvent, error) {
	type rawEgressInfo struct {
		EgressID   string          `json:"egress_id"`
		EgressIDCC string          `json:"egressId"`
		RoomName   string          `json:"room_name"`
		RoomNameCC string          `json:"roomName"`
		Status     json.RawMessage `json:"status"`
		Error      string          `json:"error"`
	}
	type rawIngressState struct {
		Status json.RawMessage `json:"status"`
		Error  string          `json:"error"`
	}
	type rawIngressInfo struct {
		IngressID             string           `json:"ingress_id"`
		IngressIDCC           string           `json:"ingressId"`
		Name                  string           `json:"name"`
		RoomName              string           `json:"room_name"`
		RoomNameCC            string           `json:"roomName"`
		InputType             json.RawMessage  `json:"input_type"`
		InputTypeCC           json.RawMessage  `json:"inputType"`
		ParticipantIdentity   string           `json:"participant_identity"`
		ParticipantIdentityCC string           `json:"participantIdentity"`
		State                 *rawIngressState `json:"state"`
	}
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
		EgressInfo    *rawEgressInfo  `json:"egress_info"`
		EgressInfoCC  *rawEgressInfo  `json:"egressInfo"`
		IngressInfo   *rawIngressInfo `json:"ingress_info"`
		IngressInfoCC *rawIngressInfo `json:"ingressInfo"`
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
	if eg := firstNonNil(raw.EgressInfo, raw.EgressInfoCC); eg != nil {
		roomName := firstNonEmpty(eg.RoomName, eg.RoomNameCC)
		if ev.Room.Name == "" && roomName != "" {
			ev.Room.Name = roomName
		}
		ev.Egress = &WebhookEgressInfo{
			EgressID: firstNonEmpty(eg.EgressID, eg.EgressIDCC),
			RoomName: roomName,
			Status:   parseEnumToken(eg.Status),
			Error:    strings.TrimSpace(eg.Error),
		}
	}
	if ig := firstNonNil(raw.IngressInfo, raw.IngressInfoCC); ig != nil {
		roomName := firstNonEmpty(ig.RoomName, ig.RoomNameCC)
		if ev.Room.Name == "" && roomName != "" {
			ev.Room.Name = roomName
		}
		inputType := parseEnumToken(ig.InputType)
		if inputType == "" {
			inputType = parseEnumToken(ig.InputTypeCC)
		}
		info := &WebhookIngressInfo{
			IngressID:           firstNonEmpty(ig.IngressID, ig.IngressIDCC),
			Name:                strings.TrimSpace(ig.Name),
			RoomName:            roomName,
			InputType:           inputType,
			ParticipantIdentity: firstNonEmpty(ig.ParticipantIdentity, ig.ParticipantIdentityCC),
		}
		if ig.State != nil {
			info.Status = parseEnumToken(ig.State.Status)
			info.Error = strings.TrimSpace(ig.State.Error)
		}
		ev.Ingress = info
	}
	return ev, nil
}

// ChangeEvent describes a committed participant presence mutation emitted by Tracker.
type ChangeEvent struct {
	Action       string
	RoomName     string
	ChannelID    string
	Identity     string
	Participants []Participant
}

type changeListener struct {
	id uint64
	fn func(ChangeEvent)
}

// Tracker maintains thread-safe live participant presence keyed by room name
// and participant identity. It also satisfies events.PresenceBackend so MCP and
// HTTP/admin APIs share a single canonical source of truth.
type Tracker struct {
	mu             sync.RWMutex
	rooms          map[string]map[string]Participant
	roomStartedAt  map[string]time.Time
	moderation     map[string]map[string]ModerationState
	lastSource     string
	lastUpdatedAt  time.Time
	staleAfter     time.Duration
	now            func() time.Time
	nextListenerID uint64
	listeners      []changeListener
}

// AddChangeListener registers a callback invoked after participant presence
// state changes. Callbacks run with Tracker's internal lock released and must
// not block callers. The returned function unregisters the listener.
func (t *Tracker) AddChangeListener(fn func(ChangeEvent)) func() {
	if t == nil || fn == nil {
		return func() {}
	}
	t.mu.Lock()
	t.nextListenerID++
	id := t.nextListenerID
	t.listeners = append(t.listeners, changeListener{id: id, fn: fn})
	t.mu.Unlock()

	return func() {
		t.mu.Lock()
		defer t.mu.Unlock()
		for i, l := range t.listeners {
			if l.id == id {
				t.listeners = append(t.listeners[:i], t.listeners[i+1:]...)
				return
			}
		}
	}
}

func (t *Tracker) prepareChangeLocked(action, roomName, channelID, identity string) ([]func(ChangeEvent), ChangeEvent) {
	if len(t.listeners) == 0 {
		return nil, ChangeEvent{}
	}
	fns := make([]func(ChangeEvent), len(t.listeners))
	for i, l := range t.listeners {
		fns[i] = l.fn
	}
	return fns, ChangeEvent{
		Action:       action,
		RoomName:     roomName,
		ChannelID:    channelID,
		Identity:     identity,
		Participants: t.listParticipantsLocked(),
	}
}

func emitPresenceChange(fns []func(ChangeEvent), ev ChangeEvent) {
	if len(fns) == 0 {
		return
	}
	for _, fn := range fns {
		copied := ev
		copied.Participants = make([]Participant, len(ev.Participants))
		copy(copied.Participants, ev.Participants)
		fn(copied)
	}
}

func participantsEqualLocked(a, b map[string]map[string]Participant) bool {
	totalA := 0
	for _, room := range a {
		totalA += len(room)
	}
	totalB := 0
	for _, room := range b {
		totalB += len(room)
	}
	if totalA != totalB {
		return false
	}
	for roomName, roomA := range a {
		if len(roomA) == 0 {
			continue
		}
		roomB := b[roomName]
		for identity, pA := range roomA {
			pB, ok := roomB[identity]
			if !ok || pA != pB {
				return false
			}
		}
	}
	return true
}

var _ events.PresenceBackend = (*Tracker)(nil)

// NewTracker creates an empty presence Tracker.
func NewTracker() *Tracker {
	return &Tracker{
		rooms:         make(map[string]map[string]Participant),
		roomStartedAt: make(map[string]time.Time),
		moderation:    make(map[string]map[string]ModerationState),
		lastSource:    events.PresenceSourceNone,
		staleAfter:    events.DefaultPresenceStaleAfter,
		now:           func() time.Time { return time.Now().UTC() },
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

	var (
		listeners []func(ChangeEvent)
		changeEv  ChangeEvent
	)
	t.mu.Lock()
	now := t.now().UTC()
	switch strings.TrimSpace(ev.Event) {
	case "room_started":
		t.ensureRoomLocked(roomName, now)
		t.recordSourceLocked(events.PresenceSourceWebhook, now)
	case "room_finished":
		hadParticipants := len(t.rooms[roomName]) > 0
		delete(t.rooms, roomName)
		delete(t.roomStartedAt, roomName)
		t.pruneInactiveModerationLocked(roomName)
		t.recordSourceLocked(events.PresenceSourceWebhook, now)
		if hadParticipants {
			listeners, changeEv = t.prepareChangeLocked("room_finished", roomName, channelID, "")
		}
	case "participant_joined":
		if identity == "" {
			t.mu.Unlock()
			return
		}
		room := t.ensureRoomLocked(roomName, now)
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
				joinedAt = now
			}
		}
		mod, _ := t.getModerationLocked(roomName, identity)
		updated := Participant{
			Identity:       identity,
			DisplayName:    displayName,
			ChannelID:      channelID,
			RoomName:       roomName,
			IsMuted:        existing.IsMuted || mod.Muted,
			ServerMuted:    mod.Muted,
			ServerDeafened: mod.Deafened,
			JoinedAt:       joinedAt,
		}
		room[identity] = updated
		t.recordSourceLocked(events.PresenceSourceWebhook, now)
		if !existed || existing != updated {
			listeners, changeEv = t.prepareChangeLocked("participant_joined", roomName, channelID, identity)
		}
	case "participant_left", "participant_connection_aborted":
		if identity == "" {
			t.mu.Unlock()
			return
		}
		removed := false
		if room, ok := t.rooms[roomName]; ok {
			if _, existed := room[identity]; existed {
				delete(room, identity)
				removed = true
			}
			if len(room) == 0 {
				delete(t.rooms, roomName)
				delete(t.roomStartedAt, roomName)
			}
		}
		t.deleteModerationIfInactiveLocked(roomName, identity)
		t.recordSourceLocked(events.PresenceSourceWebhook, now)
		if removed {
			listeners, changeEv = t.prepareChangeLocked(strings.TrimSpace(ev.Event), roomName, channelID, identity)
		}
	case "track_published":
		if identity == "" || !isAudioTrack(ev.Track) {
			t.mu.Unlock()
			return
		}
		room := t.ensureRoomLocked(roomName, now)
		p, existed := room[identity]
		prev := p
		if !existed {
			displayName := strings.TrimSpace(ev.Participant.Name)
			if displayName == "" {
				displayName = identity
			}
			joinedAt := ev.Participant.JoinedAt.UTC()
			if ev.Participant.JoinedAt.IsZero() {
				joinedAt = now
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
		mod, _ := t.getModerationLocked(roomName, identity)
		p.ServerMuted = mod.Muted
		p.ServerDeafened = mod.Deafened
		p.IsMuted = ev.Track.Muted || mod.Muted
		room[identity] = p
		t.recordSourceLocked(events.PresenceSourceWebhook, now)
		if !existed || prev != p {
			listeners, changeEv = t.prepareChangeLocked("track_published", roomName, p.ChannelID, identity)
		}
	case "track_unpublished":
		if identity == "" || !isAudioTrack(ev.Track) {
			t.mu.Unlock()
			return
		}
		room, ok := t.rooms[roomName]
		if !ok {
			t.mu.Unlock()
			return
		}
		p, ok := room[identity]
		if !ok {
			t.mu.Unlock()
			return
		}
		changed := !p.IsMuted
		p.IsMuted = true
		room[identity] = p
		t.recordSourceLocked(events.PresenceSourceWebhook, now)
		if changed {
			listeners, changeEv = t.prepareChangeLocked("track_unpublished", roomName, p.ChannelID, identity)
		}
	case "egress_started", "egress_updated", "egress_ended",
		"ingress_started", "ingress_ended", "ingress_state_changed":
		// Recognized media-extension lifecycle events do not mutate participant presence.
		t.mu.Unlock()
		return
	}
	t.mu.Unlock()
	emitPresenceChange(listeners, changeEv)
}

// ApplyWebhookEvent satisfies events.PresenceBackend by applying a simplified
// webhook event (used by MCP debug tools and bridged callers).
func (t *Tracker) ApplyWebhookEvent(event, roomName, participantIdentity, participantName string) {
	t.HandleWebhookEvent(WebhookEvent{
		Event: event,
		Room:  WebhookRoom{Name: roomName},
		Participant: WebhookParticipant{
			Identity: participantIdentity,
			Name:     participantName,
		},
	}, nil)
}

// Reconcile replaces tracker state with a fresh snapshot from LiveKit.
func (t *Tracker) Reconcile(
	rooms []livekit.RoomSnapshot,
	participantsByRoom map[string][]livekit.ParticipantSnapshot,
	resolveChannel func(roomName string) string,
) {
	now := t.now().UTC()
	next := make(map[string]map[string]Participant, len(rooms))
	nextStartedAt := make(map[string]time.Time, len(rooms))
	for _, r := range rooms {
		roomName := strings.TrimSpace(r.Name)
		if roomName == "" {
			continue
		}
		if _, ok := next[roomName]; !ok {
			next[roomName] = make(map[string]Participant)
			nextStartedAt[roomName] = now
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
			nextStartedAt[trimmedRoom] = now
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
				joinedAt = now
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
			delete(nextStartedAt, trimmedRoom)
		}
	}

	t.mu.Lock()
	// Preserve previously known room start timestamps and active moderation state
	// (including muted/deafened users temporarily absent during reconnect).
	for roomName := range nextStartedAt {
		if prev, ok := t.roomStartedAt[roomName]; ok && !prev.IsZero() {
			nextStartedAt[roomName] = prev
		}
	}
	nextMod := make(map[string]map[string]ModerationState)
	for roomName, prevMod := range t.moderation {
		roomMap := next[roomName]
		for identity, st := range prevMod {
			if st.Deafened {
				st.Muted = true
			}
			_, present := roomMap[identity]
			if present || st.Muted || st.Deafened {
				if nextMod[roomName] == nil {
					nextMod[roomName] = make(map[string]ModerationState)
				}
				nextMod[roomName][identity] = st
			}
		}
	}
	for roomName, roomMap := range next {
		roomMod := nextMod[roomName]
		for identity, p := range roomMap {
			if st, exists := roomMod[identity]; exists {
				p.ServerMuted = st.Muted
				p.ServerDeafened = st.Deafened
				p.IsMuted = p.IsMuted || st.Muted
				roomMap[identity] = p
			}
		}
	}
	changed := !participantsEqualLocked(t.rooms, next)
	t.rooms = next
	t.roomStartedAt = nextStartedAt
	t.moderation = nextMod
	t.recordSourceLocked(events.PresenceSourceLiveKitPoll, now)
	var (
		listeners []func(ChangeEvent)
		changeEv  ChangeEvent
	)
	if changed {
		listeners, changeEv = t.prepareChangeLocked("reconciled", "", "", "")
	}
	t.mu.Unlock()
	emitPresenceChange(listeners, changeEv)
}

// RecordPollRefresh marks the tracker as refreshed by a live LiveKit poll.
func (t *Tracker) RecordPollRefresh() {
	t.mu.Lock()
	t.recordSourceLocked(events.PresenceSourceLiveKitPoll, t.now().UTC())
	t.mu.Unlock()
}

// RemoveRoom removes all tracked participants for the given LiveKit room.
func (t *Tracker) RemoveRoom(roomName string) {
	roomName = strings.TrimSpace(roomName)
	if roomName == "" {
		return
	}
	t.mu.Lock()
	hadParticipants := len(t.rooms[roomName]) > 0
	delete(t.rooms, roomName)
	delete(t.roomStartedAt, roomName)
	delete(t.moderation, roomName)
	var (
		listeners []func(ChangeEvent)
		changeEv  ChangeEvent
	)
	if hadParticipants {
		listeners, changeEv = t.prepareChangeLocked("room_removed", roomName, "", "")
	}
	t.mu.Unlock()
	emitPresenceChange(listeners, changeEv)
}

// RemoveParticipant removes a single tracked participant. Active server mute/deafen
// moderation state is retained so reconnecting cannot bypass moderation.
func (t *Tracker) RemoveParticipant(roomName, identity string) {
	roomName = strings.TrimSpace(roomName)
	identity = strings.TrimSpace(identity)
	if roomName == "" || identity == "" {
		return
	}
	t.mu.Lock()
	var (
		removed   bool
		channelID string
		listeners []func(ChangeEvent)
		changeEv  ChangeEvent
	)
	if room, ok := t.rooms[roomName]; ok {
		if p, existed := room[identity]; existed {
			removed = true
			channelID = p.ChannelID
			delete(room, identity)
		}
		if len(room) == 0 {
			delete(t.rooms, roomName)
			delete(t.roomStartedAt, roomName)
		}
	}
	t.deleteModerationIfInactiveLocked(roomName, identity)
	if removed {
		listeners, changeEv = t.prepareChangeLocked("participant_removed", roomName, channelID, identity)
	}
	t.mu.Unlock()
	emitPresenceChange(listeners, changeEv)
}

// MoveParticipant moves a tracked participant and its moderation state between rooms.
func (t *Tracker) MoveParticipant(fromRoom, identity, toRoom, toChannelID string) {
	fromRoom = strings.TrimSpace(fromRoom)
	identity = strings.TrimSpace(identity)
	toRoom = strings.TrimSpace(toRoom)
	if fromRoom == "" || identity == "" || toRoom == "" {
		return
	}
	t.mu.Lock()
	now := t.now().UTC()
	var moved Participant
	var found bool
	if room, ok := t.rooms[fromRoom]; ok {
		if p, exists := room[identity]; exists {
			moved = p
			found = true
			delete(room, identity)
			if len(room) == 0 {
				delete(t.rooms, fromRoom)
				delete(t.roomStartedAt, fromRoom)
			}
		}
	}
	if !found {
		moved = Participant{
			Identity:    identity,
			DisplayName: identity,
			JoinedAt:    now,
		}
	}
	moved.RoomName = toRoom
	moved.ChannelID = strings.TrimSpace(toChannelID)
	dest := t.ensureRoomLocked(toRoom, now)
	dest[identity] = moved

	if modRoom, ok := t.moderation[fromRoom]; ok {
		if st, exists := modRoom[identity]; exists {
			if t.moderation[toRoom] == nil {
				t.moderation[toRoom] = make(map[string]ModerationState)
			}
			t.moderation[toRoom][identity] = st
			t.deleteModerationLocked(fromRoom, identity)
		}
	}
	listeners, changeEv := t.prepareChangeLocked("participant_moved", toRoom, moved.ChannelID, identity)
	t.mu.Unlock()
	emitPresenceChange(listeners, changeEv)
}

// GetModerationState returns the stored moderation state for (roomName, identity).
func (t *Tracker) GetModerationState(roomName, identity string) (ModerationState, bool) {
	roomName = strings.TrimSpace(roomName)
	identity = strings.TrimSpace(identity)
	if roomName == "" || identity == "" {
		return ModerationState{}, false
	}
	t.mu.RLock()
	defer t.mu.RUnlock()
	roomMod, ok := t.moderation[roomName]
	if !ok {
		return ModerationState{}, false
	}
	st, ok := roomMod[identity]
	return st, ok
}

// SetModerationState updates stored moderation state and mirrors Muted/Deafened
// onto the tracked participant when present, broadcasting presence_updated when
// any effective mute/deafen flag changes.
func (t *Tracker) SetModerationState(roomName, identity string, st ModerationState) {
	roomName = strings.TrimSpace(roomName)
	identity = strings.TrimSpace(identity)
	if roomName == "" || identity == "" {
		return
	}
	if st.Deafened {
		st.Muted = true
	}
	t.mu.Lock()
	if !st.Muted && !st.Deafened && !st.WasMutedBeforeDeafen {
		t.deleteModerationLocked(roomName, identity)
	} else {
		if t.moderation[roomName] == nil {
			t.moderation[roomName] = make(map[string]ModerationState)
		}
		t.moderation[roomName][identity] = st
	}
	var (
		listeners []func(ChangeEvent)
		changeEv  ChangeEvent
	)
	if room, ok := t.rooms[roomName]; ok {
		if p, exists := room[identity]; exists {
			prevMuted := p.IsMuted
			prevServerMuted := p.ServerMuted
			prevServerDeafened := p.ServerDeafened
			if prevMuted != st.Muted || prevServerMuted != st.Muted || prevServerDeafened != st.Deafened {
				p.IsMuted = st.Muted
				p.ServerMuted = st.Muted
				p.ServerDeafened = st.Deafened
				room[identity] = p
				var action string
				switch {
				case prevServerDeafened != st.Deafened && st.Deafened:
					action = "participant_deafened"
				case prevServerDeafened != st.Deafened && !st.Deafened:
					action = "participant_undeafened"
				case st.Muted:
					action = "participant_muted"
				default:
					action = "participant_unmuted"
				}
				listeners, changeEv = t.prepareChangeLocked(action, roomName, p.ChannelID, identity)
			}
		}
	}
	t.mu.Unlock()
	emitPresenceChange(listeners, changeEv)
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

// ActiveRoomCount satisfies events.PresenceBackend.
func (t *Tracker) ActiveRoomCount() int {
	t.mu.RLock()
	defer t.mu.RUnlock()
	return len(t.rooms)
}

// Freshness reports the origin and staleness of the current presence state.
func (t *Tracker) Freshness() events.PresenceFreshness {
	t.mu.RLock()
	defer t.mu.RUnlock()
	return events.ComputePresenceFreshness(t.lastSource, t.lastUpdatedAt, t.staleAfter, t.now())
}

// RoomSnapshots satisfies events.PresenceBackend by returning a sorted deep copy
// of all active rooms and their participants.
func (t *Tracker) RoomSnapshots() []events.RoomPresence {
	t.mu.RLock()
	defer t.mu.RUnlock()

	out := make([]events.RoomPresence, 0, len(t.rooms))
	for roomName, room := range t.rooms {
		out = append(out, t.buildRoomPresenceLocked(roomName, room))
	}
	sort.Slice(out, func(i, j int) bool {
		return out[i].RoomName < out[j].RoomName
	})
	return out
}

// RoomSnapshot satisfies events.PresenceBackend for a single room lookup.
func (t *Tracker) RoomSnapshot(roomName string) (events.RoomPresence, bool) {
	roomName = strings.TrimSpace(roomName)
	if roomName == "" {
		return events.RoomPresence{}, false
	}
	t.mu.RLock()
	defer t.mu.RUnlock()
	room, ok := t.rooms[roomName]
	if !ok {
		return events.RoomPresence{}, false
	}
	return t.buildRoomPresenceLocked(roomName, room), true
}

// Reset satisfies events.PresenceBackend by clearing all tracked presence state.
func (t *Tracker) Reset() {
	t.mu.Lock()
	hadParticipants := false
	for _, room := range t.rooms {
		if len(room) > 0 {
			hadParticipants = true
			break
		}
	}
	clear(t.rooms)
	clear(t.roomStartedAt)
	clear(t.moderation)
	t.lastSource = events.PresenceSourceNone
	t.lastUpdatedAt = time.Time{}
	var (
		listeners []func(ChangeEvent)
		changeEv  ChangeEvent
	)
	if hadParticipants {
		listeners, changeEv = t.prepareChangeLocked("reset", "", "", "")
	}
	t.mu.Unlock()
	emitPresenceChange(listeners, changeEv)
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
	defer t.mu.RUnlock()
	return t.listParticipantsLocked()
}

func (t *Tracker) listParticipantsLocked() []Participant {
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

func (t *Tracker) ensureRoomLocked(roomName string, now time.Time) map[string]Participant {
	room, ok := t.rooms[roomName]
	if !ok {
		room = make(map[string]Participant)
		t.rooms[roomName] = room
		if _, hasStart := t.roomStartedAt[roomName]; !hasStart {
			t.roomStartedAt[roomName] = now
		}
	}
	return room
}

func (t *Tracker) getModerationLocked(roomName, identity string) (ModerationState, bool) {
	roomMod, ok := t.moderation[roomName]
	if !ok {
		return ModerationState{}, false
	}
	st, ok := roomMod[identity]
	if !ok {
		return ModerationState{}, false
	}
	if st.Deafened {
		st.Muted = true
	}
	return st, true
}

func (t *Tracker) deleteModerationLocked(roomName, identity string) {
	roomMod, ok := t.moderation[roomName]
	if !ok {
		return
	}
	delete(roomMod, identity)
	if len(roomMod) == 0 {
		delete(t.moderation, roomName)
	}
}

func (t *Tracker) deleteModerationIfInactiveLocked(roomName, identity string) {
	st, ok := t.getModerationLocked(roomName, identity)
	if !ok || st.Muted || st.Deafened {
		return
	}
	t.deleteModerationLocked(roomName, identity)
}

func (t *Tracker) pruneInactiveModerationLocked(roomName string) {
	roomMod, ok := t.moderation[roomName]
	if !ok {
		return
	}
	for identity, st := range roomMod {
		if !st.Muted && !st.Deafened {
			delete(roomMod, identity)
		}
	}
	if len(roomMod) == 0 {
		delete(t.moderation, roomName)
	}
}

func (t *Tracker) recordSourceLocked(source string, now time.Time) {
	t.lastSource = source
	t.lastUpdatedAt = now
}

func (t *Tracker) buildRoomPresenceLocked(roomName string, room map[string]Participant) events.RoomPresence {
	participants := make(map[string]events.ParticipantPresence, len(room))
	for id, p := range room {
		participants[id] = events.ParticipantPresence{
			Identity:    p.Identity,
			DisplayName: p.DisplayName,
			JoinedAt:    p.JoinedAt.UTC(),
		}
	}
	return events.RoomPresence{
		RoomName:     roomName,
		StartedAt:    t.roomStartedAt[roomName].UTC(),
		Participants: participants,
	}
}

func resolveChannelID(fn func(roomName string) string, roomName string) string {
	if fn == nil {
		return ""
	}
	return fn(roomName)
}

func firstNonNil[T any](a, b *T) *T {
	if a != nil {
		return a
	}
	return b
}

func firstNonEmpty(a, b string) string {
	if trimmed := strings.TrimSpace(a); trimmed != "" {
		return trimmed
	}
	return strings.TrimSpace(b)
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
