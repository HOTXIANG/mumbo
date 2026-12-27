package channel

import (
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"sort"
	"strings"
	"sync"
	"time"
	"unicode/utf8"
)

const (
	// RootChannelID is the permanent identifier for the root channel.
	RootChannelID = "root"
	// DefaultRoomPrefix prefixes LiveKit room names derived from channel IDs.
	DefaultRoomPrefix = "mumbo-"
	// DefaultLiveRoomPrefix prefixes split LiveKit live-stream room names derived from channel IDs.
	DefaultLiveRoomPrefix = "mumbo-live-"
	// MaxNameLength is the maximum rune length of a channel name.
	MaxNameLength = 64
	// MaxDescriptionLength is the maximum rune length of a channel description.
	MaxDescriptionLength = 512
)

var (
	// ErrNotFound indicates the requested channel does not exist.
	ErrNotFound = errors.New("channel not found")
	// ErrParentNotFound indicates the requested parent channel does not exist.
	ErrParentNotFound = errors.New("parent channel not found")
	// ErrRootProtected indicates an attempt to delete the root channel.
	ErrRootProtected = errors.New("root channel cannot be deleted")
	// ErrHasChildren indicates a channel cannot be deleted while it still has child channels.
	ErrHasChildren = errors.New("channel has child channels")
	// ErrDuplicateName indicates a sibling channel with the same name already exists.
	ErrDuplicateName = errors.New("sibling channel with the same name already exists")
	// ErrCycleDetected indicates reparenting a channel would introduce a hierarchy cycle.
	ErrCycleDetected = errors.New("parent_id would create a channel hierarchy cycle")
	// ErrNotTemporary indicates a channel cannot be auto-reaped because it is not temporary.
	ErrNotTemporary = errors.New("channel is not temporary")
	// ErrInvalidInput indicates invalid channel fields.
	ErrInvalidInput = errors.New("invalid channel input")
)

// E2EEMode identifies the application-layer SFrame encryption policy for a channel.
// The control plane only stores this policy flag/mode and never accepts, stores,
// or logs plaintext E2EE room keys.
type E2EEMode string

const (
	// E2EEModeNone disables application-layer E2EE (transport-layer encryption only).
	E2EEModeNone E2EEMode = "none"
	// E2EEModeSFrameSharedKey selects client-managed shared-key SFrame E2EE.
	E2EEModeSFrameSharedKey E2EEMode = "sframe_shared_key"
	// E2EEModeSFrameRatchet is reserved for future per-participant ratcheting / MLS flows.
	E2EEModeSFrameRatchet E2EEMode = "sframe_ratchet"
)

// NormalizeE2EEPolicy validates and normalizes (e2ee_enabled, e2ee_mode) pairs.
func NormalizeE2EEPolicy(enabled bool, mode E2EEMode) (bool, E2EEMode, error) {
	cleaned := E2EEMode(strings.TrimSpace(string(mode)))
	if !enabled {
		if cleaned == "" || cleaned == E2EEModeNone {
			return false, E2EEModeNone, nil
		}
		return false, "", fmt.Errorf("%w: e2ee_mode %q requires e2ee_enabled=true", ErrInvalidInput, cleaned)
	}
	if cleaned == "" {
		return true, E2EEModeSFrameSharedKey, nil
	}
	switch cleaned {
	case E2EEModeSFrameSharedKey, E2EEModeSFrameRatchet:
		return true, cleaned, nil
	case E2EEModeNone:
		return false, "", fmt.Errorf("%w: e2ee_mode cannot be %q when e2ee_enabled=true", ErrInvalidInput, cleaned)
	default:
		return false, "", fmt.Errorf("%w: unsupported e2ee_mode %q", ErrInvalidInput, cleaned)
	}
}

// Channel represents a node in Mumbo's hierarchical channel tree.
type Channel struct {
	ID               string  `json:"id"`
	ParentID         *string `json:"parent_id"`
	Name             string  `json:"name"`
	Description      string  `json:"description"`
	Position         int     `json:"position"`
	MaxUsers         int     `json:"max_users"`
	Temporary        bool    `json:"temporary"`
	HasPassword      bool    `json:"has_password"`
	passwordHash     string
	AudioProfile     AudioProfile `json:"audio_profile,omitempty"`
	AllowScreenShare bool         `json:"allow_screen_share"`
	AllowVideo       bool         `json:"allow_video"`
	Room             string       `json:"room_name"`
	VoiceNodeID      string       `json:"voice_node_id,omitempty"`
	StreamNodeID     string       `json:"stream_node_id,omitempty"`
	E2EEEnabled      bool         `json:"e2ee_enabled"`
	E2EEMode         E2EEMode     `json:"e2ee_mode"`
	CreatedAt        time.Time    `json:"created_at"`
}

// RoomName returns the deterministic LiveKit room name mapped to this channel.
func (c Channel) RoomName() string {
	return c.Room
}

// LiveRoomName returns the deterministic split LiveKit live-stream room name
// for the given channel ID (`mumbo-live-<id>`).
func LiveRoomName(channelID string) string {
	id := strings.TrimSpace(channelID)
	if id == "" {
		return ""
	}
	return DefaultLiveRoomPrefix + id
}

// LiveRoomName returns the deterministic split LiveKit live-stream room name
// mapped to this channel (`mumbo-live-<id>`).
func (c Channel) LiveRoomName() string {
	return LiveRoomName(c.ID)
}

// ParseChannelRoomName parses a Mumbo channel LiveKit room name (`mumbo-<id>`
// or split `mumbo-live-<id>`). Private `mumbo-loopback-*` rooms return ok=false.
func ParseChannelRoomName(roomName string) (channelID string, isLive bool, ok bool) {
	rn := strings.TrimSpace(roomName)
	if rn == "" || strings.HasPrefix(rn, "mumbo-loopback-") {
		return "", false, false
	}
	if strings.HasPrefix(rn, DefaultLiveRoomPrefix) {
		id := strings.TrimSpace(strings.TrimPrefix(rn, DefaultLiveRoomPrefix))
		if id == "" {
			return "", false, false
		}
		return id, true, true
	}
	if strings.HasPrefix(rn, DefaultRoomPrefix) {
		id := strings.TrimSpace(strings.TrimPrefix(rn, DefaultRoomPrefix))
		if id == "" {
			return "", false, false
		}
		return id, false, true
	}
	return "", false, false
}

// CreateRequest describes parameters for creating a new channel.
type CreateRequest struct {
	ParentID         string   `json:"parent_id"`
	Name             string   `json:"name"`
	Description      string   `json:"description"`
	Position         int      `json:"position"`
	MaxUsers         int      `json:"max_users"`
	Temporary        bool     `json:"temporary,omitempty"`
	Password         string   `json:"password,omitempty"`
	AudioProfile     string   `json:"audio_profile,omitempty"`
	AllowScreenShare bool     `json:"allow_screen_share,omitempty"`
	AllowVideo       bool     `json:"allow_video,omitempty"`
	VoiceNodeID      string   `json:"voice_node_id,omitempty"`
	StreamNodeID     string   `json:"stream_node_id,omitempty"`
	E2EEEnabled      bool     `json:"e2ee_enabled"`
	E2EEMode         E2EEMode `json:"e2ee_mode"`
}

// UpdateRequest describes an atomic partial update to an existing channel.
// Nil fields are left unchanged. For password updates: omitted keeps the
// existing password, "" or clear_password=true clears it, and a non-empty
// string replaces it with a new salted hash.
type UpdateRequest struct {
	ParentID         *string `json:"parent_id,omitempty"`
	Name             *string `json:"name,omitempty"`
	Description      *string `json:"description,omitempty"`
	Position         *int    `json:"position,omitempty"`
	MaxUsers         *int    `json:"max_users,omitempty"`
	Temporary        *bool   `json:"temporary,omitempty"`
	Password         *string `json:"password,omitempty"`
	ClearPassword    *bool   `json:"clear_password,omitempty"`
	AudioProfile     *string `json:"audio_profile,omitempty"`
	E2EEEnabled      *bool   `json:"e2ee_enabled,omitempty"`
	AllowScreenShare *bool   `json:"allow_screen_share,omitempty"`
	AllowVideo       *bool   `json:"allow_video,omitempty"`
	VoiceNodeID      *string `json:"voice_node_id,omitempty"`
	StreamNodeID     *string `json:"stream_node_id,omitempty"`
}

// EventType identifies a committed mutation emitted by Store.
type EventType string

const (
	// EventCreated is emitted after a new channel is added.
	EventCreated EventType = "channel_created"
	// EventUpdated is emitted after an existing channel changes.
	EventUpdated EventType = "channel_updated"
	// EventDeleted is emitted after a channel is removed.
	EventDeleted EventType = "channel_deleted"
)

// ChangeEvent describes a committed mutation to the channel store.
// Channel is populated for created/updated events and when available for deleted events.
type ChangeEvent struct {
	Type      EventType
	ChannelID string
	Channel   *Channel
}

type changeListener struct {
	id uint64
	fn func(ChangeEvent)
}

// Store is a thread-safe hierarchical channel tree with optional persistence.
type Store struct {
	mu             sync.RWMutex
	channels       map[string]Channel
	now            func() time.Time
	persistence    Persistence
	nextListenerID uint64
	listeners      []changeListener
}

// AddChangeListener registers a callback invoked after Store mutations commit.
// Callbacks run with Store's internal lock released and must not block callers.
// The returned function unregisters the listener.
func (s *Store) AddChangeListener(fn func(ChangeEvent)) func() {
	if s == nil || fn == nil {
		return func() {}
	}
	s.mu.Lock()
	s.nextListenerID++
	id := s.nextListenerID
	s.listeners = append(s.listeners, changeListener{id: id, fn: fn})
	s.mu.Unlock()

	return func() {
		s.mu.Lock()
		defer s.mu.Unlock()
		for i, l := range s.listeners {
			if l.id == id {
				s.listeners = append(s.listeners[:i], s.listeners[i+1:]...)
				return
			}
		}
	}
}

func (s *Store) snapshotListenersLocked() []func(ChangeEvent) {
	if len(s.listeners) == 0 {
		return nil
	}
	fns := make([]func(ChangeEvent), len(s.listeners))
	for i, l := range s.listeners {
		fns[i] = l.fn
	}
	return fns
}

func emitChangeEvents(fns []func(ChangeEvent), evs ...ChangeEvent) {
	if len(fns) == 0 || len(evs) == 0 {
		return
	}
	for _, ev := range evs {
		for _, fn := range fns {
			copied := ev
			if ev.Channel != nil {
				c := cloneChannel(*ev.Channel)
				copied.Channel = &c
			}
			fn(copied)
		}
	}
}

// NewStore creates a new in-memory Store initialized with the protected root channel.
func NewStore() *Store {
	nowFn := func() time.Time { return time.Now().UTC() }
	return &Store{
		channels: map[string]Channel{
			RootChannelID: defaultRootChannel(nowFn()),
		},
		now: nowFn,
	}
}

// NewPersistentStore creates a Store backed by the provided Persistence layer.
// Persisted channels are loaded on startup and the protected root channel is
// always ensured to exist. Every Create, Update, and Delete persists atomically.
func NewPersistentStore(p Persistence) (*Store, error) {
	if p == nil {
		return nil, errors.New("persistence backend must not be nil")
	}
	loaded, err := p.Load()
	if err != nil {
		return nil, err
	}

	nowFn := func() time.Time { return time.Now().UTC() }
	channels := make(map[string]Channel, len(loaded)+1)
	for _, ch := range loaded {
		id := strings.TrimSpace(ch.ID)
		if id == "" {
			return nil, fmt.Errorf("%w: persisted channel has empty id", ErrInvalidInput)
		}
		cloned := cloneChannel(ch)
		cloned.ID = id
		if strings.TrimSpace(cloned.Room) == "" {
			cloned.Room = DefaultRoomPrefix + id
		}
		profile, err := NormalizeAudioProfile(string(cloned.AudioProfile))
		if err != nil {
			return nil, fmt.Errorf("%w: persisted channel %q has invalid audio_profile", err, id)
		}
		cloned.AudioProfile = profile
		e2eeEnabled, e2eeMode, err := NormalizeE2EEPolicy(cloned.E2EEEnabled, cloned.E2EEMode)
		if err != nil {
			return nil, fmt.Errorf("persisted channel %q: %w", id, err)
		}
		cloned.E2EEEnabled = e2eeEnabled
		cloned.E2EEMode = e2eeMode
		cloned.HasPassword = cloned.passwordHash != ""
		channels[id] = cloned
	}

	if _, ok := channels[RootChannelID]; !ok {
		channels[RootChannelID] = defaultRootChannel(nowFn())
	}

	return &Store{
		channels:    channels,
		now:         nowFn,
		persistence: p,
	}, nil
}

func defaultRootChannel(createdAt time.Time) Channel {
	return Channel{
		ID:           RootChannelID,
		ParentID:     nil,
		Name:         "Root",
		Description:  "Default root channel",
		Position:     0,
		MaxUsers:     0,
		AudioProfile: AudioProfileVoice,
		Room:         DefaultRoomPrefix + RootChannelID,
		E2EEEnabled:  false,
		E2EEMode:     E2EEModeNone,
		CreatedAt:    createdAt,
	}
}

// Count returns the total number of channels in the store.
func (s *Store) Count() int {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return len(s.channels)
}

// Get returns a copy of the channel with the given ID.
func (s *Store) Get(id string) (Channel, error) {
	id = strings.TrimSpace(id)
	if id == "" {
		return Channel{}, ErrNotFound
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	ch, ok := s.channels[id]
	if !ok {
		return Channel{}, ErrNotFound
	}
	return cloneChannel(ch), nil
}

// GetByRoomName returns a copy of the channel mapped to the given LiveKit room name.
// It performs a two-pass lookup: exact primary voice room (`ch.Room`) matches
// take precedence over split live-stream room (`mumbo-live-<id>`) matches so
// legacy channels whose IDs begin with "live-" are never misattributed.
func (s *Store) GetByRoomName(roomName string) (Channel, bool) {
	ch, _, ok := s.ResolveRoom(roomName)
	return ch, ok
}

// ResolveRoom resolves roomName to its owning Channel and reports whether it
// matched the split live-stream room (`isLive=true`) rather than the channel's
// primary voice room (`isLive=false`). Exact primary room matches always win
// over live-room prefix matches.
func (s *Store) ResolveRoom(roomName string) (Channel, bool, bool) {
	roomName = strings.TrimSpace(roomName)
	if roomName == "" {
		return Channel{}, false, false
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	for _, ch := range s.channels {
		if ch.Room == roomName {
			return cloneChannel(ch), false, true
		}
	}
	for _, ch := range s.channels {
		if LiveRoomName(ch.ID) == roomName {
			return cloneChannel(ch), true, true
		}
	}
	return Channel{}, false, false
}

// CountByNodeID returns the number of channels explicitly bound to nodeID for
// voice and for live stream routing.
func (s *Store) CountByNodeID(nodeID string) (voiceCount int, streamCount int) {
	nodeID = strings.TrimSpace(nodeID)
	if nodeID == "" {
		return 0, 0
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	for _, ch := range s.channels {
		if ch.VoiceNodeID == nodeID {
			voiceCount++
		}
		if ch.StreamNodeID == nodeID {
			streamCount++
		}
	}
	return voiceCount, streamCount
}

// ListByNodeID returns sorted channel IDs explicitly bound to nodeID for voice
// and for live stream routing.
func (s *Store) ListByNodeID(nodeID string) (voiceIDs []string, streamIDs []string) {
	nodeID = strings.TrimSpace(nodeID)
	if nodeID == "" {
		return nil, nil
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	for _, ch := range s.channels {
		if ch.VoiceNodeID == nodeID {
			voiceIDs = append(voiceIDs, ch.ID)
		}
		if ch.StreamNodeID == nodeID {
			streamIDs = append(streamIDs, ch.ID)
		}
	}
	sort.Strings(voiceIDs)
	sort.Strings(streamIDs)
	return voiceIDs, streamIDs
}

// ReassignNode atomically rewrites every explicit voice_node_id or
// stream_node_id matching fromNodeID to toNodeID (empty clears the binding back
// to the default node). Returns the number of channels updated.
func (s *Store) ReassignNode(fromNodeID, toNodeID string) (int, error) {
	fromNodeID = strings.TrimSpace(fromNodeID)
	toNodeID = strings.TrimSpace(toNodeID)
	if fromNodeID == "" || fromNodeID == toNodeID {
		return 0, nil
	}

	s.mu.Lock()
	var (
		prevSnapshot map[string]Channel
		changed      []ChangeEvent
	)
	for id, ch := range s.channels {
		updated := false
		if ch.VoiceNodeID == fromNodeID {
			if prevSnapshot == nil {
				prevSnapshot = make(map[string]Channel)
			}
			prevSnapshot[id] = cloneChannel(ch)
			ch.VoiceNodeID = toNodeID
			updated = true
		}
		if ch.StreamNodeID == fromNodeID {
			if prevSnapshot == nil {
				prevSnapshot = make(map[string]Channel)
			}
			if _, ok := prevSnapshot[id]; !ok {
				prevSnapshot[id] = cloneChannel(ch)
			}
			ch.StreamNodeID = toNodeID
			updated = true
		}
		if updated {
			s.channels[id] = ch
			c := cloneChannel(ch)
			changed = append(changed, ChangeEvent{
				Type:      EventUpdated,
				ChannelID: c.ID,
				Channel:   &c,
			})
		}
	}
	if len(changed) == 0 {
		s.mu.Unlock()
		return 0, nil
	}
	if s.persistence != nil {
		if err := s.persistence.Save(s.listLocked()); err != nil {
			for id, prev := range prevSnapshot {
				s.channels[id] = prev
			}
			s.mu.Unlock()
			return 0, fmt.Errorf("persist channel node reassignment: %w", err)
		}
	}
	listeners := s.snapshotListenersLocked()
	s.mu.Unlock()

	sort.Slice(changed, func(i, j int) bool {
		return changed[i].ChannelID < changed[j].ChannelID
	})
	emitChangeEvents(listeners, changed...)
	return len(changed), nil
}

// List returns all channels in deterministic DFS pre-order (siblings ordered by
// position, then case-insensitive name, then ID).
func (s *Store) List() []Channel {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.listLocked()
}

func (s *Store) listLocked() []Channel {
	childrenByParent := make(map[string][]Channel, len(s.channels))
	for _, ch := range s.channels {
		if ch.ParentID != nil {
			childrenByParent[*ch.ParentID] = append(childrenByParent[*ch.ParentID], cloneChannel(ch))
		}
	}
	for parentID := range childrenByParent {
		sortChannels(childrenByParent[parentID])
	}

	result := make([]Channel, 0, len(s.channels))
	var walk func(ch Channel)
	walk = func(ch Channel) {
		result = append(result, ch)
		for _, child := range childrenByParent[ch.ID] {
			walk(child)
		}
	}

	if root, ok := s.channels[RootChannelID]; ok {
		walk(cloneChannel(root))
	}
	return result
}

// Ancestors returns the ordered channel chain from root (or highest reachable
// ancestor) down to id, inclusive. Returns ErrNotFound if id does not exist.
func (s *Store) Ancestors(id string) ([]Channel, error) {
	id = strings.TrimSpace(id)
	if id == "" {
		return nil, ErrNotFound
	}
	s.mu.RLock()
	defer s.mu.RUnlock()

	if _, ok := s.channels[id]; !ok {
		return nil, ErrNotFound
	}

	reversed := make([]Channel, 0, 4)
	visited := make(map[string]struct{}, 4)
	curr := id
	for curr != "" {
		if _, seen := visited[curr]; seen {
			break
		}
		visited[curr] = struct{}{}
		ch, ok := s.channels[curr]
		if !ok {
			break
		}
		reversed = append(reversed, cloneChannel(ch))
		if ch.ParentID == nil {
			break
		}
		curr = *ch.ParentID
	}

	path := make([]Channel, len(reversed))
	for i := range reversed {
		path[i] = reversed[len(reversed)-1-i]
	}
	return path, nil
}

// DescendantIDs returns id followed by all descendant channel IDs in
// deterministic DFS order. Returns ErrNotFound if id does not exist.
func (s *Store) DescendantIDs(id string) ([]string, error) {
	id = strings.TrimSpace(id)
	if id == "" {
		return nil, ErrNotFound
	}
	s.mu.RLock()
	defer s.mu.RUnlock()

	if _, ok := s.channels[id]; !ok {
		return nil, ErrNotFound
	}

	childrenByParent := make(map[string][]Channel, len(s.channels))
	for _, ch := range s.channels {
		if ch.ParentID != nil {
			childrenByParent[*ch.ParentID] = append(childrenByParent[*ch.ParentID], cloneChannel(ch))
		}
	}
	for parentID := range childrenByParent {
		sortChannels(childrenByParent[parentID])
	}

	ids := make([]string, 0, 4)
	visited := make(map[string]struct{}, 4)
	var walk func(currID string)
	walk = func(currID string) {
		if _, seen := visited[currID]; seen {
			return
		}
		visited[currID] = struct{}{}
		ids = append(ids, currID)
		for _, child := range childrenByParent[currID] {
			walk(child.ID)
		}
	}
	walk(id)
	return ids, nil
}

// Create validates and inserts a new channel into the tree.
func (s *Store) Create(req CreateRequest) (Channel, error) {
	name := strings.TrimSpace(req.Name)
	description := strings.TrimSpace(req.Description)
	parentID := strings.TrimSpace(req.ParentID)
	if parentID == "" {
		parentID = RootChannelID
	}

	if name == "" {
		return Channel{}, fmt.Errorf("%w: name is required", ErrInvalidInput)
	}
	if utf8.RuneCountInString(name) > MaxNameLength {
		return Channel{}, fmt.Errorf("%w: name exceeds %d characters", ErrInvalidInput, MaxNameLength)
	}
	if utf8.RuneCountInString(description) > MaxDescriptionLength {
		return Channel{}, fmt.Errorf("%w: description exceeds %d characters", ErrInvalidInput, MaxDescriptionLength)
	}
	if req.Position < 0 {
		return Channel{}, fmt.Errorf("%w: position must be non-negative", ErrInvalidInput)
	}
	if req.MaxUsers < 0 {
		return Channel{}, fmt.Errorf("%w: max_users must be non-negative", ErrInvalidInput)
	}
	audioProfile, err := NormalizeAudioProfile(req.AudioProfile)
	if err != nil {
		return Channel{}, err
	}
	e2eeEnabled, e2eeMode, err := NormalizeE2EEPolicy(req.E2EEEnabled, req.E2EEMode)
	if err != nil {
		return Channel{}, err
	}
	var passwordHash string
	if req.Password != "" {
		passwordHash, err = hashPassword(req.Password)
		if err != nil {
			return Channel{}, err
		}
	}

	s.mu.Lock()
	if _, ok := s.channels[parentID]; !ok {
		s.mu.Unlock()
		return Channel{}, ErrParentNotFound
	}
	for _, existing := range s.channels {
		if existing.ParentID != nil && *existing.ParentID == parentID && strings.EqualFold(existing.Name, name) {
			s.mu.Unlock()
			return Channel{}, ErrDuplicateName
		}
	}

	id, err := newChannelID(name, s.channels)
	if err != nil {
		s.mu.Unlock()
		return Channel{}, err
	}

	parentCopy := parentID
	ch := Channel{
		ID:               id,
		ParentID:         &parentCopy,
		Name:             name,
		Description:      description,
		Position:         req.Position,
		MaxUsers:         req.MaxUsers,
		Temporary:        req.Temporary,
		HasPassword:      passwordHash != "",
		passwordHash:     passwordHash,
		AudioProfile:     audioProfile,
		AllowScreenShare: req.AllowScreenShare,
		AllowVideo:       req.AllowVideo,
		Room:             DefaultRoomPrefix + id,
		VoiceNodeID:      strings.TrimSpace(req.VoiceNodeID),
		StreamNodeID:     strings.TrimSpace(req.StreamNodeID),
		E2EEEnabled:      e2eeEnabled,
		E2EEMode:         e2eeMode,
		CreatedAt:        s.now(),
	}
	s.channels[id] = ch
	if s.persistence != nil {
		if err := s.persistence.Save(s.listLocked()); err != nil {
			delete(s.channels, id)
			s.mu.Unlock()
			return Channel{}, fmt.Errorf("persist channel creation: %w", err)
		}
	}
	created := cloneChannel(ch)
	listeners := s.snapshotListenersLocked()
	s.mu.Unlock()

	emitChangeEvents(listeners, ChangeEvent{
		Type:      EventCreated,
		ChannelID: created.ID,
		Channel:   &created,
	})
	return cloneChannel(created), nil
}

// Update atomically applies a partial update to an existing channel.
// It rejects hierarchy cycles (ErrCycleDetected), root channel rename or
// reparenting (ErrRootProtected), and duplicate sibling names (ErrDuplicateName).
func (s *Store) Update(id string, req UpdateRequest) (Channel, error) {
	id = strings.TrimSpace(id)
	if id == "" {
		return Channel{}, ErrNotFound
	}

	var (
		listeners []func(ChangeEvent)
		updated   Channel
		emitted   bool
	)
	err := func() error {
		s.mu.Lock()
		defer s.mu.Unlock()

		prev, ok := s.channels[id]
		if !ok {
			return ErrNotFound
		}

		next := cloneChannel(prev)
		changed := false

		if req.Name != nil {
			name := strings.TrimSpace(*req.Name)
			if name == "" {
				return fmt.Errorf("%w: name is required", ErrInvalidInput)
			}
			if utf8.RuneCountInString(name) > MaxNameLength {
				return fmt.Errorf("%w: name exceeds %d characters", ErrInvalidInput, MaxNameLength)
			}
			if id == RootChannelID && name != prev.Name {
				return fmt.Errorf("%w: root channel cannot be renamed", ErrRootProtected)
			}
			if name != prev.Name {
				next.Name = name
				changed = true
			}
		}

		if req.Description != nil {
			description := strings.TrimSpace(*req.Description)
			if utf8.RuneCountInString(description) > MaxDescriptionLength {
				return fmt.Errorf("%w: description exceeds %d characters", ErrInvalidInput, MaxDescriptionLength)
			}
			if description != prev.Description {
				next.Description = description
				changed = true
			}
		}

		if req.Position != nil {
			if *req.Position < 0 {
				return fmt.Errorf("%w: position must be non-negative", ErrInvalidInput)
			}
			if *req.Position != prev.Position {
				next.Position = *req.Position
				changed = true
			}
		}

		if req.MaxUsers != nil {
			if *req.MaxUsers < 0 {
				return fmt.Errorf("%w: max_users must be non-negative", ErrInvalidInput)
			}
			if *req.MaxUsers != prev.MaxUsers {
				next.MaxUsers = *req.MaxUsers
				changed = true
			}
		}

		if req.AudioProfile != nil {
			raw := strings.TrimSpace(*req.AudioProfile)
			if raw == "" {
				return fmt.Errorf("%w: audio_profile must not be empty", ErrInvalidInput)
			}
			profile, err := NormalizeAudioProfile(raw)
			if err != nil {
				return err
			}
			if profile != EffectiveAudioProfile(prev.AudioProfile) {
				next.AudioProfile = profile
				changed = true
			}
		}

		if req.E2EEEnabled != nil && *req.E2EEEnabled != prev.E2EEEnabled {
			next.E2EEEnabled = *req.E2EEEnabled
			changed = true
		}

		if req.AllowScreenShare != nil && *req.AllowScreenShare != prev.AllowScreenShare {
			next.AllowScreenShare = *req.AllowScreenShare
			changed = true
		}

		if req.AllowVideo != nil && *req.AllowVideo != prev.AllowVideo {
			next.AllowVideo = *req.AllowVideo
			changed = true
		}

		if req.VoiceNodeID != nil {
			nodeID := strings.TrimSpace(*req.VoiceNodeID)
			if nodeID != prev.VoiceNodeID {
				next.VoiceNodeID = nodeID
				changed = true
			}
		}

		if req.StreamNodeID != nil {
			nodeID := strings.TrimSpace(*req.StreamNodeID)
			if nodeID != prev.StreamNodeID {
				next.StreamNodeID = nodeID
				changed = true
			}
		}

		if req.Temporary != nil && *req.Temporary != prev.Temporary {
			next.Temporary = *req.Temporary
			changed = true
		}

		clearPassword := req.ClearPassword != nil && *req.ClearPassword
		if clearPassword && req.Password != nil && *req.Password != "" {
			return fmt.Errorf("%w: cannot set password and clear_password simultaneously", ErrInvalidInput)
		}
		if clearPassword || (req.Password != nil && *req.Password == "") {
			if prev.passwordHash != "" || prev.HasPassword {
				next.passwordHash = ""
				next.HasPassword = false
				changed = true
			}
		} else if req.Password != nil {
			hashed, err := hashPassword(*req.Password)
			if err != nil {
				return err
			}
			next.passwordHash = hashed
			next.HasPassword = true
			changed = true
		}

		if req.ParentID != nil {
			if id == RootChannelID {
				return fmt.Errorf("%w: root channel parent cannot be changed", ErrRootProtected)
			}
			targetParent := strings.TrimSpace(*req.ParentID)
			if targetParent == "" {
				return fmt.Errorf("%w: parent_id must not be empty", ErrInvalidInput)
			}
			if targetParent == id {
				return ErrCycleDetected
			}
			if _, exists := s.channels[targetParent]; !exists {
				return ErrParentNotFound
			}
			if s.wouldCreateCycleLocked(id, targetParent) {
				return ErrCycleDetected
			}
			if prev.ParentID == nil || *prev.ParentID != targetParent {
				parentCopy := targetParent
				next.ParentID = &parentCopy
				changed = true
			}
		}

		if !changed {
			updated = cloneChannel(prev)
			return nil
		}

		if next.ParentID != nil {
			for _, existing := range s.channels {
				if existing.ID == id {
					continue
				}
				if existing.ParentID != nil && *existing.ParentID == *next.ParentID && strings.EqualFold(existing.Name, next.Name) {
					return ErrDuplicateName
				}
			}
		}

		s.channels[id] = next
		if s.persistence != nil {
			if err := s.persistence.Save(s.listLocked()); err != nil {
				s.channels[id] = prev
				return fmt.Errorf("persist channel update: %w", err)
			}
		}
		updated = cloneChannel(next)
		listeners = s.snapshotListenersLocked()
		emitted = true
		return nil
	}()
	if err != nil {
		return Channel{}, err
	}
	if emitted {
		emitChangeEvents(listeners, ChangeEvent{
			Type:      EventUpdated,
			ChannelID: updated.ID,
			Channel:   &updated,
		})
	}
	return cloneChannel(updated), nil
}

func (s *Store) wouldCreateCycleLocked(channelID, newParentID string) bool {
	visited := make(map[string]struct{}, len(s.channels))
	curr := newParentID
	for curr != "" {
		if curr == channelID {
			return true
		}
		if _, seen := visited[curr]; seen {
			return true
		}
		visited[curr] = struct{}{}
		parent, exists := s.channels[curr]
		if !exists || parent.ParentID == nil {
			return false
		}
		curr = *parent.ParentID
	}
	return false
}

func (s *Store) hasChildrenLocked(id string) bool {
	for _, ch := range s.channels {
		if ch.ParentID != nil && *ch.ParentID == id {
			return true
		}
	}
	return false
}

// IsTemporaryLeaf reports whether id identifies an existing temporary leaf
// channel eligible for automatic reclamation (never root, never permanent,
// and never a channel with child channels).
func (s *Store) IsTemporaryLeaf(id string) bool {
	if s == nil {
		return false
	}
	id = strings.TrimSpace(id)
	if id == "" || id == RootChannelID {
		return false
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	ch, ok := s.channels[id]
	if !ok || !ch.Temporary {
		return false
	}
	return !s.hasChildrenLocked(id)
}

// TemporaryLeafChannels returns all existing temporary leaf channels in
// deterministic order (never root, never permanent, and no child channels).
func (s *Store) TemporaryLeafChannels() []Channel {
	if s == nil {
		return nil
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	parents := make(map[string]struct{}, len(s.channels))
	for _, ch := range s.channels {
		if ch.ParentID != nil {
			parents[*ch.ParentID] = struct{}{}
		}
	}
	var out []Channel
	for _, ch := range s.channels {
		if ch.ID == RootChannelID || !ch.Temporary {
			continue
		}
		if _, hasChild := parents[ch.ID]; hasChild {
			continue
		}
		out = append(out, cloneChannel(ch))
	}
	sortChannels(out)
	return out
}

// DeleteIfTemporaryLeaf atomically verifies that id is an existing temporary
// leaf channel, deletes it, persists the change, and emits EventDeleted.
func (s *Store) DeleteIfTemporaryLeaf(id string) (Channel, error) {
	id = strings.TrimSpace(id)
	if id == "" {
		return Channel{}, ErrNotFound
	}
	if id == RootChannelID {
		return Channel{}, ErrRootProtected
	}

	s.mu.Lock()
	prev, ok := s.channels[id]
	if !ok {
		s.mu.Unlock()
		return Channel{}, ErrNotFound
	}
	if !prev.Temporary {
		s.mu.Unlock()
		return Channel{}, ErrNotTemporary
	}
	if s.hasChildrenLocked(id) {
		s.mu.Unlock()
		return Channel{}, ErrHasChildren
	}
	delete(s.channels, id)
	if s.persistence != nil {
		if err := s.persistence.Save(s.listLocked()); err != nil {
			s.channels[id] = prev
			s.mu.Unlock()
			return Channel{}, fmt.Errorf("persist temporary channel deletion: %w", err)
		}
	}
	deleted := cloneChannel(prev)
	listeners := s.snapshotListenersLocked()
	s.mu.Unlock()

	emitChangeEvents(listeners, ChangeEvent{
		Type:      EventDeleted,
		ChannelID: deleted.ID,
		Channel:   &deleted,
	})
	return cloneChannel(deleted), nil
}

// Delete removes a leaf channel by ID. The root channel and channels with
// existing children cannot be deleted.
func (s *Store) Delete(id string) error {
	id = strings.TrimSpace(id)
	if id == "" {
		return ErrNotFound
	}
	if id == RootChannelID {
		return ErrRootProtected
	}

	s.mu.Lock()
	prev, ok := s.channels[id]
	if !ok {
		s.mu.Unlock()
		return ErrNotFound
	}
	if s.hasChildrenLocked(id) {
		s.mu.Unlock()
		return ErrHasChildren
	}
	delete(s.channels, id)
	if s.persistence != nil {
		if err := s.persistence.Save(s.listLocked()); err != nil {
			s.channels[id] = prev
			s.mu.Unlock()
			return fmt.Errorf("persist channel deletion: %w", err)
		}
	}
	deleted := cloneChannel(prev)
	listeners := s.snapshotListenersLocked()
	s.mu.Unlock()

	emitChangeEvents(listeners, ChangeEvent{
		Type:      EventDeleted,
		ChannelID: deleted.ID,
		Channel:   &deleted,
	})
	return nil
}

// Reset removes all non-root channels and restores the default root channel.
func (s *Store) Reset() error {
	s.mu.Lock()
	prev := s.channels
	s.channels = map[string]Channel{
		RootChannelID: defaultRootChannel(s.now()),
	}
	if s.persistence != nil {
		if err := s.persistence.Save(s.listLocked()); err != nil {
			s.channels = prev
			s.mu.Unlock()
			return fmt.Errorf("persist channel reset: %w", err)
		}
	}
	listeners := s.snapshotListenersLocked()
	var removed []ChangeEvent
	if len(listeners) > 0 {
		for id, ch := range prev {
			if id == RootChannelID {
				continue
			}
			c := cloneChannel(ch)
			removed = append(removed, ChangeEvent{
				Type:      EventDeleted,
				ChannelID: c.ID,
				Channel:   &c,
			})
		}
		sort.Slice(removed, func(i, j int) bool {
			return removed[i].ChannelID < removed[j].ChannelID
		})
	}
	s.mu.Unlock()

	emitChangeEvents(listeners, removed...)
	return nil
}

func cloneChannel(ch Channel) Channel {
	if ch.ParentID != nil {
		p := *ch.ParentID
		ch.ParentID = &p
	}
	return ch
}

func sortChannels(channels []Channel) {
	sort.Slice(channels, func(i, j int) bool {
		if channels[i].Position != channels[j].Position {
			return channels[i].Position < channels[j].Position
		}
		li := strings.ToLower(channels[i].Name)
		lj := strings.ToLower(channels[j].Name)
		if li != lj {
			return li < lj
		}
		return channels[i].ID < channels[j].ID
	})
}

func newChannelID(name string, existing map[string]Channel) (string, error) {
	slug := slugify(name)
	// Prevent new voice room names (`mumbo-<id>`) from colliding with the split
	// live-stream room prefix (`mumbo-live-<id>`).
	if slug == "live" || strings.HasPrefix(slug, "live-") {
		slug = "ch-" + slug
	}
	for range 16 {
		buf := make([]byte, 4)
		if _, err := rand.Read(buf); err != nil {
			return "", fmt.Errorf("generate channel id: %w", err)
		}
		suffix := hex.EncodeToString(buf)
		id := suffix
		if slug != "" {
			id = slug + "-" + suffix
		}
		if _, taken := existing[id]; taken {
			continue
		}
		primaryRoom := DefaultRoomPrefix + id
		liveRoom := LiveRoomName(id)
		collides := false
		for _, ch := range existing {
			if ch.Room == primaryRoom || ch.Room == liveRoom || LiveRoomName(ch.ID) == primaryRoom {
				collides = true
				break
			}
		}
		if !collides {
			return id, nil
		}
	}
	return "", errors.New("failed to allocate unique channel id")
}

func slugify(input string) string {
	var b strings.Builder
	lastDash := false
	for _, r := range strings.ToLower(input) {
		switch {
		case (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9'):
			b.WriteRune(r)
			lastDash = false
		case !lastDash && b.Len() > 0:
			b.WriteByte('-')
			lastDash = true
		}
		if b.Len() >= 24 {
			break
		}
	}
	return strings.Trim(b.String(), "-")
}
