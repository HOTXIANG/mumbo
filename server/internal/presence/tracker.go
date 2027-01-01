package presence

import (
	"context"
	"encoding/json"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
)

// DefaultReconcileGraceWindow protects recently joined participants (within
// this window of their participant_joined webhook) from being swept by a
// lagging LiveKit room snapshot.
const DefaultReconcileGraceWindow = 5 * time.Second

// ReconcileSummary reports structured outcome counts for a reconciliation pass.
type ReconcileSummary struct {
	Added        int
	Removed      int
	Updated      int
	RoomsChecked int
	Errors       int
}

// Changed reports whether reconciliation mutated any tracked participant state.
func (s ReconcileSummary) Changed() bool {
	return s.Added > 0 || s.Removed > 0 || s.Updated > 0
}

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
	SID    string
	Type   string
	Source string
	Muted  bool
}

// LiveStream represents an active or pending live stream tracked in a room.
// JSON tags match GET /api/v1/channels/{id}/live streams[] byte-for-byte.
// Stream keys and WHIP URLs are intentionally never stored or serialized.
type LiveStream struct {
	StreamID            string     `json:"stream_id"`
	ChannelID           string     `json:"channel_id"`
	RoomName            string     `json:"room_name"`
	Source              string     `json:"source"`
	IngressID           string     `json:"ingress_id,omitempty"`
	ParticipantIdentity string     `json:"participant_identity"`
	OwnerIdentity       string     `json:"owner_identity,omitempty"`
	Title               string     `json:"title,omitempty"`
	Preset              string     `json:"preset,omitempty"`
	EnableTranscoding   *bool      `json:"enable_transcoding,omitempty"`
	Status              string     `json:"status"`
	HasStreamKey        *bool      `json:"has_stream_key,omitempty"`
	TrackSID            string     `json:"track_sid,omitempty"`
	HasAudio            bool       `json:"has_audio"`
	HasVideo            bool       `json:"has_video"`
	StartedAt           *time.Time `json:"started_at,omitempty"`
	UpdatedAt           *time.Time `json:"updated_at,omitempty"`
}

// Canonical live stream actions, sources, and statuses.
const (
	LiveStreamActionStarted = "live_stream_started"
	LiveStreamActionUpdated = "live_stream_updated"
	LiveStreamActionEnded   = "live_stream_ended"

	LiveStreamSourceScreenShare = "screen_share"
	LiveStreamSourceWHIP        = "whip"

	LiveStreamStatusPending   = "pending"
	LiveStreamStatusBuffering = "buffering"
	LiveStreamStatusLive      = "live"
	LiveStreamStatusError     = "error"
)

// LiveStreamChangeEvent describes a committed live stream state transition emitted by Tracker.
type LiveStreamChangeEvent struct {
	Action    string
	ChannelID string
	RoomName  string
	Stream    LiveStream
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
			SID    string          `json:"sid"`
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
		ev.Track.SID = strings.TrimSpace(raw.Track.SID)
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

// TempChannelHook receives room-level participant presence transitions with the
// room's updated participant count. It runs with Tracker's internal lock
// released and must not block callers.
type TempChannelHook func(roomName, channelID string, participantCount int)

type tempChannelNotification struct {
	roomName         string
	channelID        string
	participantCount int
}

type changeListener struct {
	id uint64
	fn func(ChangeEvent)
}

type liveStreamListener struct {
	id uint64
	fn func(LiveStreamChangeEvent)
}

// Tracker maintains thread-safe live participant presence and live stream state
// keyed by room name. It also satisfies events.PresenceBackend so MCP and
// HTTP/admin APIs share a single canonical source of truth.
type Tracker struct {
	mu                  sync.RWMutex
	rooms               map[string]map[string]Participant
	roomStartedAt       map[string]time.Time
	liveStreams         map[string]map[string]LiveStream
	moderation          map[string]map[string]ModerationState
	webhookJoinedAt     map[string]map[string]time.Time
	graceWindow         time.Duration
	lastSource          string
	lastUpdatedAt       time.Time
	staleAfter          time.Duration
	now                 func() time.Time
	nextListenerID      uint64
	listeners           []changeListener
	nextLiveListenerID  uint64
	liveStreamListeners []liveStreamListener
	tempChannelHook     TempChannelHook
}

// SetTempChannelHook registers a callback notified on participant join/leave
// transitions with the room's updated participant count. Passing nil clears it.
func (t *Tracker) SetTempChannelHook(fn TempChannelHook) {
	if t == nil {
		return
	}
	t.mu.Lock()
	defer t.mu.Unlock()
	t.tempChannelHook = fn
}

func (t *Tracker) emitTempChannelNotifications(hook TempChannelHook, notes ...tempChannelNotification) {
	if hook == nil || len(notes) == 0 {
		return
	}
	for _, n := range notes {
		if n.roomName == "" || livekit.IsLoopbackRoom(n.roomName) {
			continue
		}
		hook(n.roomName, n.channelID, n.participantCount)
	}
}

// SetClock overrides the clock used by Tracker for timestamps, freshness, and
// reconciliation grace windows. Passing nil restores time.Now().UTC().
func (t *Tracker) SetClock(now func() time.Time) {
	if t == nil {
		return
	}
	t.mu.Lock()
	defer t.mu.Unlock()
	if now == nil {
		t.now = func() time.Time { return time.Now().UTC() }
		return
	}
	t.now = now
}

// SetGraceWindow overrides the reconciliation grace window for newly joined
// participants. Negative values are clamped to 0 (disabling the grace window).
func (t *Tracker) SetGraceWindow(d time.Duration) {
	if t == nil {
		return
	}
	if d < 0 {
		d = 0
	}
	t.mu.Lock()
	defer t.mu.Unlock()
	t.graceWindow = d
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

// AddLiveStreamListener registers a callback invoked after live stream state
// transitions. Callbacks run with Tracker's internal lock released and must
// not block callers. The returned function unregisters the listener.
func (t *Tracker) AddLiveStreamListener(fn func(LiveStreamChangeEvent)) func() {
	if t == nil || fn == nil {
		return func() {}
	}
	t.mu.Lock()
	t.nextLiveListenerID++
	id := t.nextLiveListenerID
	t.liveStreamListeners = append(t.liveStreamListeners, liveStreamListener{id: id, fn: fn})
	t.mu.Unlock()

	return func() {
		t.mu.Lock()
		defer t.mu.Unlock()
		for i, l := range t.liveStreamListeners {
			if l.id == id {
				t.liveStreamListeners = append(t.liveStreamListeners[:i], t.liveStreamListeners[i+1:]...)
				return
			}
		}
	}
}

func (t *Tracker) snapshotLiveStreamListenersLocked() []func(LiveStreamChangeEvent) {
	if len(t.liveStreamListeners) == 0 {
		return nil
	}
	fns := make([]func(LiveStreamChangeEvent), len(t.liveStreamListeners))
	for i, l := range t.liveStreamListeners {
		fns[i] = l.fn
	}
	return fns
}

func emitLiveStreamChanges(fns []func(LiveStreamChangeEvent), events ...LiveStreamChangeEvent) {
	if len(fns) == 0 || len(events) == 0 {
		return
	}
	for _, ev := range events {
		for _, fn := range fns {
			copied := ev
			copied.Stream = cloneLiveStream(ev.Stream)
			fn(copied)
		}
	}
}

func cloneLiveStream(s LiveStream) LiveStream {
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

var _ events.PresenceBackend = (*Tracker)(nil)

// NewTracker creates an empty presence Tracker.
func NewTracker() *Tracker {
	return &Tracker{
		rooms:           make(map[string]map[string]Participant),
		roomStartedAt:   make(map[string]time.Time),
		liveStreams:     make(map[string]map[string]LiveStream),
		moderation:      make(map[string]map[string]ModerationState),
		webhookJoinedAt: make(map[string]map[string]time.Time),
		graceWindow:     DefaultReconcileGraceWindow,
		lastSource:      events.PresenceSourceNone,
		staleAfter:      events.DefaultPresenceStaleAfter,
		now:             func() time.Time { return time.Now().UTC() },
	}
}

// HandleWebhookEvent applies a LiveKit webhook event to the tracker state.
func (t *Tracker) HandleWebhookEvent(ev WebhookEvent, resolveChannel func(roomName string) string) {
	roomName := strings.TrimSpace(ev.Room.Name)
	if roomName == "" || livekit.IsLoopbackRoom(roomName) {
		return
	}
	channelID := resolveChannelID(resolveChannel, roomName)
	identity := strings.TrimSpace(ev.Participant.Identity)
	// The hidden server-side mixer (ADR-0009) never mutates presence, live
	// streams, change listeners, or the temp-channel hook.
	if livekit.IsMixerIdentity(identity) {
		switch strings.TrimSpace(ev.Event) {
		case "room_started", "room_finished":
		default:
			return
		}
	}

	var (
		listeners     []func(ChangeEvent)
		changeEv      ChangeEvent
		liveListeners []func(LiveStreamChangeEvent)
		liveEvents    []LiveStreamChangeEvent
		tempHook      TempChannelHook
		tempNotes     []tempChannelNotification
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
		if roomStreams := t.liveStreams[roomName]; len(roomStreams) > 0 {
			liveListeners = t.snapshotLiveStreamListenersLocked()
			ended := make([]LiveStream, 0, len(roomStreams))
			for _, st := range roomStreams {
				ended = append(ended, cloneLiveStream(st))
			}
			sortLiveStreams(ended)
			for _, st := range ended {
				liveEvents = append(liveEvents, LiveStreamChangeEvent{
					Action:    LiveStreamActionEnded,
					ChannelID: firstNonEmpty(st.ChannelID, channelID),
					RoomName:  roomName,
					Stream:    st,
				})
			}
		}
		delete(t.liveStreams, roomName)
		t.pruneInactiveModerationLocked(roomName)
		delete(t.webhookJoinedAt, roomName)
		t.recordSourceLocked(events.PresenceSourceWebhook, now)
		if hadParticipants {
			listeners, changeEv = t.prepareChangeLocked("room_finished", roomName, channelID, "")
			tempHook = t.tempChannelHook
			tempNotes = append(tempNotes, tempChannelNotification{roomName: roomName, channelID: channelID, participantCount: 0})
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
		t.setWebhookJoinedAtLocked(roomName, identity, now)
		t.recordSourceLocked(events.PresenceSourceWebhook, now)
		if !existed || existing != updated {
			listeners, changeEv = t.prepareChangeLocked("participant_joined", roomName, channelID, identity)
			tempHook = t.tempChannelHook
			tempNotes = append(tempNotes, tempChannelNotification{roomName: roomName, channelID: channelID, participantCount: len(room)})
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
		if st, ok := t.deleteLiveStreamLocked(roomName, screenShareStreamID(identity)); ok {
			liveListeners = t.snapshotLiveStreamListenersLocked()
			liveEvents = append(liveEvents, LiveStreamChangeEvent{
				Action:    LiveStreamActionEnded,
				ChannelID: firstNonEmpty(st.ChannelID, channelID),
				RoomName:  roomName,
				Stream:    cloneLiveStream(st),
			})
		}
		t.deleteModerationIfInactiveLocked(roomName, identity)
		t.deleteWebhookJoinedAtLocked(roomName, identity)
		t.recordSourceLocked(events.PresenceSourceWebhook, now)
		if removed {
			listeners, changeEv = t.prepareChangeLocked(strings.TrimSpace(ev.Event), roomName, channelID, identity)
			tempHook = t.tempChannelHook
			tempNotes = append(tempNotes, tempChannelNotification{roomName: roomName, channelID: channelID, participantCount: len(t.rooms[roomName])})
		}
	case "track_published":
		if identity == "" {
			t.mu.Unlock()
			return
		}
		if isScreenShareVideoTrack(ev.Track) || isScreenShareAudioTrack(ev.Track) {
			streamID := screenShareStreamID(identity)
			roomStreams := t.ensureLiveStreamRoomLocked(roomName)
			st, existed := roomStreams[streamID]
			if !existed {
				startedAt := now
				st = LiveStream{
					StreamID:            streamID,
					ChannelID:           channelID,
					RoomName:            roomName,
					Source:              LiveStreamSourceScreenShare,
					ParticipantIdentity: identity,
					Status:              LiveStreamStatusLive,
					StartedAt:           &startedAt,
				}
			} else if st.ChannelID == "" && channelID != "" {
				st.ChannelID = channelID
			}
			if isScreenShareVideoTrack(ev.Track) {
				st.HasVideo = true
				st.TrackSID = firstNonEmpty(ev.Track.SID, st.TrackSID)
			}
			if isScreenShareAudioTrack(ev.Track) {
				st.HasAudio = true
				if st.TrackSID == "" {
					st.TrackSID = strings.TrimSpace(ev.Track.SID)
				}
			}
			updatedAt := now
			st.UpdatedAt = &updatedAt
			st.Status = LiveStreamStatusLive
			roomStreams[streamID] = st
			t.recordSourceLocked(events.PresenceSourceWebhook, now)
			action := LiveStreamActionStarted
			if existed {
				action = LiveStreamActionUpdated
			}
			liveListeners = t.snapshotLiveStreamListenersLocked()
			liveEvents = append(liveEvents, LiveStreamChangeEvent{
				Action:    action,
				ChannelID: st.ChannelID,
				RoomName:  roomName,
				Stream:    cloneLiveStream(st),
			})
			t.mu.Unlock()
			emitLiveStreamChanges(liveListeners, liveEvents...)
			return
		}
		if !isAudioTrack(ev.Track) {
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
			if !existed {
				tempHook = t.tempChannelHook
				tempNotes = append(tempNotes, tempChannelNotification{roomName: roomName, channelID: p.ChannelID, participantCount: len(room)})
			}
		}
	case "track_unpublished":
		if identity == "" {
			t.mu.Unlock()
			return
		}
		if isScreenShareVideoTrack(ev.Track) || isScreenShareAudioTrack(ev.Track) {
			streamID := screenShareStreamID(identity)
			roomStreams, ok := t.liveStreams[roomName]
			if !ok {
				t.mu.Unlock()
				return
			}
			st, exists := roomStreams[streamID]
			if !exists {
				t.mu.Unlock()
				return
			}
			if isScreenShareVideoTrack(ev.Track) {
				st.HasVideo = false
				if ev.Track.SID != "" && st.TrackSID == ev.Track.SID {
					st.TrackSID = ""
				}
			}
			if isScreenShareAudioTrack(ev.Track) {
				st.HasAudio = false
				if ev.Track.SID != "" && st.TrackSID == ev.Track.SID {
					st.TrackSID = ""
				}
			}
			t.recordSourceLocked(events.PresenceSourceWebhook, now)
			liveListeners = t.snapshotLiveStreamListenersLocked()
			if !st.HasAudio && !st.HasVideo {
				t.deleteLiveStreamLocked(roomName, streamID)
				liveEvents = append(liveEvents, LiveStreamChangeEvent{
					Action:    LiveStreamActionEnded,
					ChannelID: firstNonEmpty(st.ChannelID, channelID),
					RoomName:  roomName,
					Stream:    cloneLiveStream(st),
				})
			} else {
				updatedAt := now
				st.UpdatedAt = &updatedAt
				roomStreams[streamID] = st
				liveEvents = append(liveEvents, LiveStreamChangeEvent{
					Action:    LiveStreamActionUpdated,
					ChannelID: firstNonEmpty(st.ChannelID, channelID),
					RoomName:  roomName,
					Stream:    cloneLiveStream(st),
				})
			}
			t.mu.Unlock()
			emitLiveStreamChanges(liveListeners, liveEvents...)
			return
		}
		if !isAudioTrack(ev.Track) {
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
	case "ingress_started":
		if ev.Ingress == nil || strings.TrimSpace(ev.Ingress.IngressID) == "" {
			t.mu.Unlock()
			return
		}
		ingressID := strings.TrimSpace(ev.Ingress.IngressID)
		roomStreams := t.ensureLiveStreamRoomLocked(roomName)
		st, existed := roomStreams[ingressID]
		startedAt := now
		if existed && st.StartedAt != nil && !st.StartedAt.IsZero() {
			startedAt = st.StartedAt.UTC()
		}
		updatedAt := now
		st = LiveStream{
			StreamID:            ingressID,
			ChannelID:           firstNonEmpty(channelID, st.ChannelID),
			RoomName:            roomName,
			Source:              LiveStreamSourceWHIP,
			IngressID:           ingressID,
			ParticipantIdentity: firstNonEmpty(ev.Ingress.ParticipantIdentity, st.ParticipantIdentity),
			OwnerIdentity:       st.OwnerIdentity,
			Title:               firstNonEmpty(st.Title, ev.Ingress.Name),
			Preset:              st.Preset,
			EnableTranscoding:   st.EnableTranscoding,
			Status:              LiveStreamStatusLive,
			HasStreamKey:        st.HasStreamKey,
			TrackSID:            st.TrackSID,
			HasAudio:            true,
			HasVideo:            true,
			StartedAt:           &startedAt,
			UpdatedAt:           &updatedAt,
		}
		roomStreams[ingressID] = st
		t.recordSourceLocked(events.PresenceSourceWebhook, now)
		action := LiveStreamActionStarted
		if existed {
			action = LiveStreamActionUpdated
		}
		liveListeners = t.snapshotLiveStreamListenersLocked()
		liveEvents = append(liveEvents, LiveStreamChangeEvent{
			Action:    action,
			ChannelID: st.ChannelID,
			RoomName:  roomName,
			Stream:    cloneLiveStream(st),
		})
	case "ingress_state_changed":
		if ev.Ingress == nil || strings.TrimSpace(ev.Ingress.IngressID) == "" {
			t.mu.Unlock()
			return
		}
		ingressID := strings.TrimSpace(ev.Ingress.IngressID)
		roomStreams := t.ensureLiveStreamRoomLocked(roomName)
		st, existed := roomStreams[ingressID]
		startedAt := now
		if existed && st.StartedAt != nil && !st.StartedAt.IsZero() {
			startedAt = st.StartedAt.UTC()
		}
		mappedStatus := mapIngressWebhookStatus(ev.Ingress.Status, st.Status)
		updatedAt := now
		st = LiveStream{
			StreamID:            ingressID,
			ChannelID:           firstNonEmpty(channelID, st.ChannelID),
			RoomName:            roomName,
			Source:              LiveStreamSourceWHIP,
			IngressID:           ingressID,
			ParticipantIdentity: firstNonEmpty(ev.Ingress.ParticipantIdentity, st.ParticipantIdentity),
			OwnerIdentity:       st.OwnerIdentity,
			Title:               firstNonEmpty(st.Title, ev.Ingress.Name),
			Preset:              st.Preset,
			EnableTranscoding:   st.EnableTranscoding,
			Status:              mappedStatus,
			HasStreamKey:        st.HasStreamKey,
			TrackSID:            st.TrackSID,
			HasAudio:            st.HasAudio || mappedStatus == LiveStreamStatusLive,
			HasVideo:            st.HasVideo || mappedStatus == LiveStreamStatusLive,
			StartedAt:           &startedAt,
			UpdatedAt:           &updatedAt,
		}
		roomStreams[ingressID] = st
		t.recordSourceLocked(events.PresenceSourceWebhook, now)
		liveListeners = t.snapshotLiveStreamListenersLocked()
		liveEvents = append(liveEvents, LiveStreamChangeEvent{
			Action:    LiveStreamActionUpdated,
			ChannelID: st.ChannelID,
			RoomName:  roomName,
			Stream:    cloneLiveStream(st),
		})
	case "ingress_ended":
		if ev.Ingress == nil || strings.TrimSpace(ev.Ingress.IngressID) == "" {
			t.mu.Unlock()
			return
		}
		ingressID := strings.TrimSpace(ev.Ingress.IngressID)
		st, existed := t.deleteLiveStreamLocked(roomName, ingressID)
		t.recordSourceLocked(events.PresenceSourceWebhook, now)
		if existed {
			liveListeners = t.snapshotLiveStreamListenersLocked()
			liveEvents = append(liveEvents, LiveStreamChangeEvent{
				Action:    LiveStreamActionEnded,
				ChannelID: firstNonEmpty(st.ChannelID, channelID),
				RoomName:  roomName,
				Stream:    cloneLiveStream(st),
			})
		}
	case "egress_started", "egress_updated", "egress_ended":
		// Recognized media-extension lifecycle events do not mutate participant presence.
		t.mu.Unlock()
		return
	}
	t.mu.Unlock()
	emitPresenceChange(listeners, changeEv)
	emitLiveStreamChanges(liveListeners, liveEvents...)
	t.emitTempChannelNotifications(tempHook, tempNotes...)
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

// Reconcile replaces tracker state immediately with a fresh snapshot from LiveKit
// (without applying the webhook grace window). Existing ModerationState entries
// for retained or re-added participants are preserved, and change listeners are
// notified strictly for rooms whose participant list actually changed.
func (t *Tracker) Reconcile(
	rooms []livekit.RoomSnapshot,
	participantsByRoom map[string][]livekit.ParticipantSnapshot,
	resolveChannel func(roomName string) string,
) {
	t.reconcileSnapshotWithGrace(rooms, participantsByRoom, nil, resolveChannel, 0)
}

// ReconcileSnapshot reconciles tracker state against a LiveKit snapshot using
// the configured grace window. Any room present in failedRooms is left
// untouched. Rooms tracked in memory but absent from both rooms and
// participantsByRoom are treated as empty and swept once past the grace window.
func (t *Tracker) ReconcileSnapshot(
	rooms []livekit.RoomSnapshot,
	participantsByRoom map[string][]livekit.ParticipantSnapshot,
	failedRooms map[string]struct{},
	resolveChannel func(roomName string) string,
) ReconcileSummary {
	t.mu.RLock()
	grace := t.graceWindow
	t.mu.RUnlock()
	return t.reconcileSnapshotWithGrace(rooms, participantsByRoom, failedRooms, resolveChannel, grace)
}

// ReconcileRoom reconciles a single room against its LiveKit participant
// snapshot using the configured grace window. ModerationState is preserved for
// participants present in the snapshot (including Deafen => Mute invariant).
func (t *Tracker) ReconcileRoom(
	roomName string,
	participants []livekit.ParticipantSnapshot,
	resolveChannel func(roomName string) string,
) ReconcileSummary {
	roomName = strings.TrimSpace(roomName)
	if roomName == "" || livekit.IsLoopbackRoom(roomName) {
		return ReconcileSummary{}
	}
	t.mu.Lock()
	now := t.now().UTC()
	added, removed, updated, channelID, changed := t.reconcileRoomLocked(roomName, participants, resolveChannel, now, t.graceWindow)
	t.recordSourceLocked(events.PresenceSourceLiveKitPoll, now)
	var (
		listeners []func(ChangeEvent)
		changeEv  ChangeEvent
		tempHook  TempChannelHook
		tempNotes []tempChannelNotification
	)
	if changed {
		listeners, changeEv = t.prepareChangeLocked("reconciled", roomName, channelID, "")
		tempHook = t.tempChannelHook
		tempNotes = append(tempNotes, tempChannelNotification{roomName: roomName, channelID: channelID, participantCount: len(t.rooms[roomName])})
	}
	t.mu.Unlock()
	emitPresenceChange(listeners, changeEv)
	t.emitTempChannelNotifications(tempHook, tempNotes...)
	return ReconcileSummary{
		Added:        added,
		Removed:      removed,
		Updated:      updated,
		RoomsChecked: 1,
	}
}

// ReconcileAll fetches active rooms and participants from roomMgr and
// reconciles tracker state using the configured grace window. When roomMgr is
// nil, reconciliation is safely skipped. Non-channel rooms (where resolveChannel
// returns "") are skipped, and LiveKit uncreated-room errors are treated as 0
// participants without incrementing Errors.
func (t *Tracker) ReconcileAll(
	ctx context.Context,
	roomMgr livekit.RoomManager,
	resolveChannel func(roomName string) string,
) ReconcileSummary {
	if t == nil || roomMgr == nil {
		return ReconcileSummary{}
	}
	if ctx == nil {
		ctx = context.Background()
	}
	if err := ctx.Err(); err != nil {
		return ReconcileSummary{Errors: 1}
	}

	liveRooms, err := roomMgr.ListRooms(ctx)
	if err != nil {
		return ReconcileSummary{Errors: 1}
	}

	seen := make(map[string]struct{}, len(liveRooms))
	filteredRooms := make([]livekit.RoomSnapshot, 0, len(liveRooms))
	participantsByRoom := make(map[string][]livekit.ParticipantSnapshot, len(liveRooms))
	failedRooms := make(map[string]struct{})
	errCount := 0

	for _, r := range liveRooms {
		roomName := strings.TrimSpace(r.Name)
		if roomName == "" || livekit.IsLoopbackRoom(roomName) {
			continue
		}
		if _, dup := seen[roomName]; dup {
			continue
		}
		if resolveChannel != nil && resolveChannel(roomName) == "" {
			continue
		}
		seen[roomName] = struct{}{}
		filteredRooms = append(filteredRooms, r)
	}

	for _, r := range filteredRooms {
		roomName := strings.TrimSpace(r.Name)
		if ctx.Err() != nil {
			failedRooms[roomName] = struct{}{}
			errCount++
			continue
		}
		participants, listErr := roomMgr.ListParticipants(ctx, roomName)
		if listErr != nil {
			if livekit.IsUncreatedRoomError(listErr) {
				participantsByRoom[roomName] = nil
				continue
			}
			failedRooms[roomName] = struct{}{}
			errCount++
			continue
		}
		participantsByRoom[roomName] = participants
	}

	// If context was canceled mid-pass, do not sweep rooms absent from ListRooms.
	if ctx.Err() != nil {
		t.mu.RLock()
		for roomName := range t.rooms {
			if _, ok := seen[roomName]; !ok {
				failedRooms[roomName] = struct{}{}
			}
		}
		t.mu.RUnlock()
	}

	summary := t.ReconcileSnapshot(filteredRooms, participantsByRoom, failedRooms, resolveChannel)
	summary.Errors = errCount
	return summary
}

func (t *Tracker) reconcileSnapshotWithGrace(
	rooms []livekit.RoomSnapshot,
	participantsByRoom map[string][]livekit.ParticipantSnapshot,
	failedRooms map[string]struct{},
	resolveChannel func(roomName string) string,
	grace time.Duration,
) ReconcileSummary {
	roomSet := make(map[string]struct{}, len(rooms)+len(participantsByRoom))
	trimmedSnapshots := make(map[string][]livekit.ParticipantSnapshot, len(participantsByRoom))
	for _, r := range rooms {
		roomName := strings.TrimSpace(r.Name)
		if roomName == "" || livekit.IsLoopbackRoom(roomName) {
			continue
		}
		if _, skip := failedRooms[roomName]; skip {
			continue
		}
		roomSet[roomName] = struct{}{}
	}
	for roomName, participants := range participantsByRoom {
		trimmed := strings.TrimSpace(roomName)
		if trimmed == "" || livekit.IsLoopbackRoom(trimmed) {
			continue
		}
		if _, skip := failedRooms[trimmed]; skip {
			continue
		}
		roomSet[trimmed] = struct{}{}
		trimmedSnapshots[trimmed] = participants
	}

	t.mu.Lock()
	now := t.now().UTC()
	for roomName := range t.rooms {
		if livekit.IsLoopbackRoom(roomName) {
			continue
		}
		if _, skip := failedRooms[roomName]; skip {
			continue
		}
		roomSet[roomName] = struct{}{}
	}

	roomNames := make([]string, 0, len(roomSet))
	for roomName := range roomSet {
		roomNames = append(roomNames, roomName)
	}
	sort.Strings(roomNames)

	type pendingEvent struct {
		fns []func(ChangeEvent)
		ev  ChangeEvent
	}
	var (
		summary       ReconcileSummary
		pendingEvents []pendingEvent
		tempHook      TempChannelHook
		tempNotes     []tempChannelNotification
	)
	for _, roomName := range roomNames {
		added, removed, updated, channelID, changed := t.reconcileRoomLocked(
			roomName,
			trimmedSnapshots[roomName],
			resolveChannel,
			now,
			grace,
		)
		summary.Added += added
		summary.Removed += removed
		summary.Updated += updated
		summary.RoomsChecked++
		if changed {
			fns, ev := t.prepareChangeLocked("reconciled", roomName, channelID, "")
			if len(fns) > 0 {
				pendingEvents = append(pendingEvents, pendingEvent{fns: fns, ev: ev})
			}
			if t.tempChannelHook != nil {
				tempHook = t.tempChannelHook
				tempNotes = append(tempNotes, tempChannelNotification{roomName: roomName, channelID: channelID, participantCount: len(t.rooms[roomName])})
			}
		}
	}
	if summary.RoomsChecked > 0 || len(failedRooms) == 0 {
		t.recordSourceLocked(events.PresenceSourceLiveKitPoll, now)
	}
	t.mu.Unlock()

	for _, pe := range pendingEvents {
		emitPresenceChange(pe.fns, pe.ev)
	}
	t.emitTempChannelNotifications(tempHook, tempNotes...)
	return summary
}

func (t *Tracker) reconcileRoomLocked(
	roomName string,
	snapshots []livekit.ParticipantSnapshot,
	resolveChannel func(roomName string) string,
	now time.Time,
	grace time.Duration,
) (added, removed, updated int, channelID string, changed bool) {
	existingRoom := t.rooms[roomName]
	channelID = resolveChannelID(resolveChannel, roomName)
	if channelID == "" {
		for _, p := range existingRoom {
			if p.ChannelID != "" {
				channelID = p.ChannelID
				break
			}
		}
	}

	liveSet := make(map[string]Participant, len(snapshots))
	for _, snap := range snapshots {
		identity := strings.TrimSpace(snap.Identity)
		if identity == "" || livekit.IsMixerIdentity(identity) {
			continue
		}
		existing, existed := existingRoom[identity]
		displayName := strings.TrimSpace(snap.Name)
		if displayName == "" {
			if existed && existing.DisplayName != "" {
				displayName = existing.DisplayName
			} else {
				displayName = identity
			}
		}
		joinedAt := snap.JoinedAt.UTC()
		if snap.JoinedAt.IsZero() {
			if existed && !existing.JoinedAt.IsZero() {
				joinedAt = existing.JoinedAt
			} else {
				joinedAt = now
			}
		}
		pChannelID := channelID
		if pChannelID == "" && existed {
			pChannelID = existing.ChannelID
		}
		mod, _ := t.getModerationLocked(roomName, identity)
		liveSet[identity] = Participant{
			Identity:       identity,
			DisplayName:    displayName,
			ChannelID:      pChannelID,
			RoomName:       roomName,
			IsMuted:        snap.IsMuted || mod.Muted,
			ServerMuted:    mod.Muted,
			ServerDeafened: mod.Deafened,
			JoinedAt:       joinedAt,
		}
	}

	nextRoom := make(map[string]Participant, len(liveSet))
	for identity, nextP := range liveSet {
		nextRoom[identity] = nextP
		prevP, existed := existingRoom[identity]
		if !existed {
			added++
		} else if prevP != nextP {
			updated++
		}
		if !t.inGraceWindowLocked(roomName, identity, now, grace) {
			t.deleteWebhookJoinedAtLocked(roomName, identity)
		}
	}

	for identity, prevP := range existingRoom {
		if _, stillLive := liveSet[identity]; stillLive {
			continue
		}
		if t.inGraceWindowLocked(roomName, identity, now, grace) {
			nextRoom[identity] = prevP
			continue
		}
		removed++
		t.deleteModerationIfInactiveLocked(roomName, identity)
		t.deleteWebhookJoinedAtLocked(roomName, identity)
		if channelID == "" && prevP.ChannelID != "" {
			channelID = prevP.ChannelID
		}
	}

	if len(nextRoom) == 0 {
		delete(t.rooms, roomName)
		delete(t.roomStartedAt, roomName)
	} else {
		t.rooms[roomName] = nextRoom
		if _, hasStart := t.roomStartedAt[roomName]; !hasStart {
			t.roomStartedAt[roomName] = now
		}
	}

	return added, removed, updated, channelID, added > 0 || removed > 0 || updated > 0
}

// RecordPollRefresh marks the tracker as refreshed by a live LiveKit poll.
func (t *Tracker) RecordPollRefresh() {
	t.mu.Lock()
	t.recordSourceLocked(events.PresenceSourceLiveKitPoll, t.now().UTC())
	t.mu.Unlock()
}

// RemoveRoom removes all tracked participants and live streams for the given LiveKit room.
func (t *Tracker) RemoveRoom(roomName string) {
	roomName = strings.TrimSpace(roomName)
	if roomName == "" {
		return
	}
	t.mu.Lock()
	hadParticipants := len(t.rooms[roomName]) > 0
	delete(t.rooms, roomName)
	delete(t.roomStartedAt, roomName)
	var (
		listeners     []func(ChangeEvent)
		changeEv      ChangeEvent
		liveListeners []func(LiveStreamChangeEvent)
		liveEvents    []LiveStreamChangeEvent
		tempHook      TempChannelHook
		tempNotes     []tempChannelNotification
	)
	if roomStreams := t.liveStreams[roomName]; len(roomStreams) > 0 && !livekit.IsLoopbackRoom(roomName) {
		liveListeners = t.snapshotLiveStreamListenersLocked()
		ended := make([]LiveStream, 0, len(roomStreams))
		for _, st := range roomStreams {
			ended = append(ended, cloneLiveStream(st))
		}
		sortLiveStreams(ended)
		for _, st := range ended {
			liveEvents = append(liveEvents, LiveStreamChangeEvent{
				Action:    LiveStreamActionEnded,
				ChannelID: st.ChannelID,
				RoomName:  roomName,
				Stream:    st,
			})
		}
	}
	delete(t.liveStreams, roomName)
	delete(t.moderation, roomName)
	delete(t.webhookJoinedAt, roomName)
	if hadParticipants {
		listeners, changeEv = t.prepareChangeLocked("room_removed", roomName, "", "")
		tempHook = t.tempChannelHook
		tempNotes = append(tempNotes, tempChannelNotification{roomName: roomName, participantCount: 0})
	}
	t.mu.Unlock()
	emitPresenceChange(listeners, changeEv)
	emitLiveStreamChanges(liveListeners, liveEvents...)
	t.emitTempChannelNotifications(tempHook, tempNotes...)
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
		tempHook  TempChannelHook
		tempNotes []tempChannelNotification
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
	t.deleteWebhookJoinedAtLocked(roomName, identity)
	if removed {
		listeners, changeEv = t.prepareChangeLocked("participant_removed", roomName, channelID, identity)
		tempHook = t.tempChannelHook
		tempNotes = append(tempNotes, tempChannelNotification{roomName: roomName, channelID: channelID, participantCount: len(t.rooms[roomName])})
	}
	t.mu.Unlock()
	emitPresenceChange(listeners, changeEv)
	t.emitTempChannelNotifications(tempHook, tempNotes...)
}

// MoveParticipant moves a tracked participant and its moderation state between rooms.
func (t *Tracker) MoveParticipant(fromRoom, identity, toRoom, toChannelID string) {
	fromRoom = strings.TrimSpace(fromRoom)
	identity = strings.TrimSpace(identity)
	toRoom = strings.TrimSpace(toRoom)
	if fromRoom == "" || identity == "" || toRoom == "" || livekit.IsLoopbackRoom(fromRoom) || livekit.IsLoopbackRoom(toRoom) || livekit.IsMixerIdentity(identity) {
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
	if joinedRoom, ok := t.webhookJoinedAt[fromRoom]; ok {
		if ts, exists := joinedRoom[identity]; exists {
			t.setWebhookJoinedAtLocked(toRoom, identity, ts)
			t.deleteWebhookJoinedAtLocked(fromRoom, identity)
		}
	}
	listeners, changeEv := t.prepareChangeLocked("participant_moved", toRoom, moved.ChannelID, identity)
	tempHook := t.tempChannelHook
	var tempNotes []tempChannelNotification
	if tempHook != nil {
		if found && fromRoom != toRoom {
			tempNotes = append(tempNotes, tempChannelNotification{
				roomName:         fromRoom,
				participantCount: len(t.rooms[fromRoom]),
			})
		}
		tempNotes = append(tempNotes, tempChannelNotification{
			roomName:         toRoom,
			channelID:        moved.ChannelID,
			participantCount: len(dest),
		})
	}
	t.mu.Unlock()
	emitPresenceChange(listeners, changeEv)
	t.emitTempChannelNotifications(tempHook, tempNotes...)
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
	if roomName == "" || livekit.IsLoopbackRoom(roomName) {
		return 0
	}
	t.mu.RLock()
	defer t.mu.RUnlock()
	return countNonMixerParticipants(t.rooms[roomName])
}

// countNonMixerParticipants counts room participants excluding the hidden
// server mixer (defense in depth; the mixer is never inserted).
func countNonMixerParticipants(room map[string]Participant) int {
	count := 0
	for id := range room {
		if !livekit.IsMixerIdentity(id) {
			count++
		}
	}
	return count
}

// ActiveRoomCount satisfies events.PresenceBackend.
func (t *Tracker) ActiveRoomCount() int {
	t.mu.RLock()
	defer t.mu.RUnlock()
	count := 0
	for roomName := range t.rooms {
		if livekit.IsLoopbackRoom(roomName) {
			continue
		}
		count++
	}
	return count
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
		if livekit.IsLoopbackRoom(roomName) {
			continue
		}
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
	if roomName == "" || livekit.IsLoopbackRoom(roomName) {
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
	clear(t.liveStreams)
	clear(t.moderation)
	clear(t.webhookJoinedAt)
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
	if roomName == "" || identity == "" || livekit.IsLoopbackRoom(roomName) || livekit.IsMixerIdentity(identity) {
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
	for roomName, room := range t.rooms {
		if livekit.IsLoopbackRoom(roomName) {
			continue
		}
		total += len(room)
	}
	out := make([]Participant, 0, total)
	for roomName, room := range t.rooms {
		if livekit.IsLoopbackRoom(roomName) {
			continue
		}
		for _, p := range room {
			if livekit.IsMixerIdentity(p.Identity) {
				continue
			}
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

func (t *Tracker) ensureLiveStreamRoomLocked(roomName string) map[string]LiveStream {
	if t.liveStreams == nil {
		t.liveStreams = make(map[string]map[string]LiveStream)
	}
	roomStreams, ok := t.liveStreams[roomName]
	if !ok {
		roomStreams = make(map[string]LiveStream)
		t.liveStreams[roomName] = roomStreams
	}
	return roomStreams
}

func (t *Tracker) deleteLiveStreamLocked(roomName, streamID string) (LiveStream, bool) {
	roomStreams, ok := t.liveStreams[roomName]
	if !ok {
		return LiveStream{}, false
	}
	st, existed := roomStreams[streamID]
	if existed {
		delete(roomStreams, streamID)
		if len(roomStreams) == 0 {
			delete(t.liveStreams, roomName)
		}
	}
	return st, existed
}

// ListLiveStreams returns tracked live streams for roomName, or across all
// non-loopback rooms when roomName is empty. Results are sorted
// deterministically by (channel_id, started_at, stream_id) and the returned
// slice is always non-nil.
func (t *Tracker) ListLiveStreams(roomName string) []LiveStream {
	if t == nil {
		return []LiveStream{}
	}
	roomName = strings.TrimSpace(roomName)
	if roomName != "" && livekit.IsLoopbackRoom(roomName) {
		return []LiveStream{}
	}
	t.mu.RLock()
	defer t.mu.RUnlock()

	out := make([]LiveStream, 0)
	if roomName != "" {
		for _, st := range t.liveStreams[roomName] {
			out = append(out, cloneLiveStream(st))
		}
	} else {
		for rn, roomStreams := range t.liveStreams {
			if livekit.IsLoopbackRoom(rn) {
				continue
			}
			for _, st := range roomStreams {
				out = append(out, cloneLiveStream(st))
			}
		}
	}
	sortLiveStreams(out)
	return out
}

// RemoveLiveStream removes a tracked live stream from roomName and emits
// live_stream_ended if it existed.
func (t *Tracker) RemoveLiveStream(roomName, streamID string) (LiveStream, bool) {
	if t == nil {
		return LiveStream{}, false
	}
	roomName = strings.TrimSpace(roomName)
	streamID = strings.TrimSpace(streamID)
	if roomName == "" || streamID == "" || livekit.IsLoopbackRoom(roomName) {
		return LiveStream{}, false
	}
	t.mu.Lock()
	st, existed := t.deleteLiveStreamLocked(roomName, streamID)
	var listeners []func(LiveStreamChangeEvent)
	if existed {
		listeners = t.snapshotLiveStreamListenersLocked()
	}
	t.mu.Unlock()
	if existed {
		emitLiveStreamChanges(listeners, LiveStreamChangeEvent{
			Action:    LiveStreamActionEnded,
			ChannelID: st.ChannelID,
			RoomName:  roomName,
			Stream:    cloneLiveStream(st),
		})
	}
	return st, existed
}

func sortLiveStreams(streams []LiveStream) {
	sort.Slice(streams, func(i, j int) bool {
		if streams[i].ChannelID != streams[j].ChannelID {
			return streams[i].ChannelID < streams[j].ChannelID
		}
		var ti, tj time.Time
		if streams[i].StartedAt != nil {
			ti = streams[i].StartedAt.UTC()
		}
		if streams[j].StartedAt != nil {
			tj = streams[j].StartedAt.UTC()
		}
		if !ti.Equal(tj) {
			return ti.Before(tj)
		}
		return streams[i].StreamID < streams[j].StreamID
	})
}

func screenShareStreamID(identity string) string {
	return "screen:" + strings.TrimSpace(identity)
}

func mapIngressWebhookStatus(rawStatus, fallback string) string {
	switch strings.ToUpper(strings.TrimSpace(rawStatus)) {
	case "ENDPOINT_INACTIVE", "0":
		return LiveStreamStatusPending
	case "ENDPOINT_BUFFERING", "1":
		return LiveStreamStatusBuffering
	case "ENDPOINT_PUBLISHING", "2":
		return LiveStreamStatusLive
	case "ENDPOINT_ERROR", "3":
		return LiveStreamStatusError
	default:
		if fallback != "" {
			return fallback
		}
		return LiveStreamStatusPending
	}
}

func isScreenShareVideoTrack(tr WebhookTrack) bool {
	source := strings.ToUpper(strings.TrimSpace(tr.Source))
	return source == "SCREEN_SHARE" || source == "3"
}

func isScreenShareAudioTrack(tr WebhookTrack) bool {
	source := strings.ToUpper(strings.TrimSpace(tr.Source))
	return source == "SCREEN_SHARE_AUDIO" || source == "4"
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

func (t *Tracker) setWebhookJoinedAtLocked(roomName, identity string, ts time.Time) {
	if t.webhookJoinedAt[roomName] == nil {
		t.webhookJoinedAt[roomName] = make(map[string]time.Time)
	}
	t.webhookJoinedAt[roomName][identity] = ts
}

func (t *Tracker) deleteWebhookJoinedAtLocked(roomName, identity string) {
	roomJoined, ok := t.webhookJoinedAt[roomName]
	if !ok {
		return
	}
	delete(roomJoined, identity)
	if len(roomJoined) == 0 {
		delete(t.webhookJoinedAt, roomName)
	}
}

func (t *Tracker) inGraceWindowLocked(roomName, identity string, now time.Time, grace time.Duration) bool {
	if grace <= 0 {
		return false
	}
	roomJoined, ok := t.webhookJoinedAt[roomName]
	if !ok {
		return false
	}
	ts, ok := roomJoined[identity]
	if !ok || ts.IsZero() {
		return false
	}
	return now.Sub(ts) < grace
}
func (t *Tracker) recordSourceLocked(source string, now time.Time) {
	t.lastSource = source
	t.lastUpdatedAt = now
}

func (t *Tracker) buildRoomPresenceLocked(roomName string, room map[string]Participant) events.RoomPresence {
	participants := make(map[string]events.ParticipantPresence, len(room))
	for id, p := range room {
		if livekit.IsMixerIdentity(id) {
			continue
		}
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
	if isScreenShareAudioTrack(tr) || isScreenShareVideoTrack(tr) {
		return false
	}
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
