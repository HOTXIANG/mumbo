// Package audiomix implements the pure-Go control-plane state for ADR-0009
// default server-side mixed downlink audio: an ADR-0008 node-aware mixer
// worker heartbeat registry, per-listener mix preferences with a monotonic
// revision / applied_revision handshake, and change-driven long-poll wakeups.
//
// The package holds no LiveKit credentials, shared secrets, or raw JWTs.
package audiomix

import (
	"context"
	"errors"
	"fmt"
	"hash/fnv"
	"math"
	"slices"
	"sort"
	"strings"
	"sync"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/mumbo-org/mumbo/server/internal/livekit"
)

// Downlink audio modes.
const (
	ModeMixed  = "mixed"
	ModeDirect = "direct"
)

// Effective-mode reasons.
const (
	ReasonDefault          = "default"
	ReasonE2EE             = "e2ee"
	ReasonMixerUnavailable = "mixer_unavailable"
	ReasonClientOverride   = "client_override"
)

// Preference sync states.
const (
	SyncApplied     = "applied"
	SyncPending     = "pending"
	SyncUnavailable = "unavailable"
)

// Validation bounds.
const (
	MinVolume               = 0.0
	MaxVolume               = 3.0
	DefaultVolume           = 1.0
	MaxSpeakers             = 128
	MaxIdentityBytes        = 128
	MaxWorkerIDLength       = 128
	MaxNodeIDsPerWorker     = 64
	MaxActiveRoomsReported  = 4096
	MaxWorkerVersionLength  = 64
	DefaultMaxPreferences   = 100_000
	DefaultMaxWorkers       = 1024
	workerRetentionMultiple = 10
	// DefaultEvictAfter is the minimum idle age before a preference record may
	// be evicted (least-recently-updated first) when the store is full.
	DefaultEvictAfter = 10 * time.Minute
)

var (
	// ErrStoreFull indicates the preference store reached its configured capacity.
	ErrStoreFull = errors.New("audio mix preference store is full")
	// ErrTooManyWorkers indicates the worker registry reached its configured capacity.
	ErrTooManyWorkers = errors.New("too many mixer workers registered")
	// ErrRevisionAhead indicates an ack for a revision that was never issued.
	ErrRevisionAhead = errors.New("applied_revision exceeds current revision")
	// ErrInvalidInput indicates malformed preference or worker input.
	ErrInvalidInput = errors.New("invalid audio mix input")
)

// IsValidMode reports whether mode is a recognized downlink mode.
func IsValidMode(mode string) bool {
	return mode == ModeMixed || mode == ModeDirect
}

// SpeakerPreference holds a listener's per-speaker mixing preference.
type SpeakerPreference struct {
	Volume float64 `json:"volume"`
	Muted  bool    `json:"muted"`
	Split  bool    `json:"split"`
}

// Validate checks that the volume is finite and within [MinVolume, MaxVolume].
func (p SpeakerPreference) Validate() error {
	if math.IsNaN(p.Volume) || math.IsInf(p.Volume, 0) || p.Volume < MinVolume || p.Volume > MaxVolume {
		return fmt.Errorf("%w: volume must be a finite number between 0.0 and 3.0", ErrInvalidInput)
	}
	return nil
}

// ValidateSpeakerIdentity checks a speaker map key.
func ValidateSpeakerIdentity(identity string) error {
	if identity == "" || len(identity) > MaxIdentityBytes {
		return fmt.Errorf("%w: speaker identity must be 1..128 bytes", ErrInvalidInput)
	}
	if strings.TrimSpace(identity) != identity || !utf8.ValidString(identity) {
		return fmt.Errorf("%w: speaker identity must be valid UTF-8 without surrounding whitespace", ErrInvalidInput)
	}
	for _, r := range identity {
		if unicode.IsControl(r) {
			return fmt.Errorf("%w: speaker identity must not contain control characters", ErrInvalidInput)
		}
	}
	if livekit.IsMixerIdentity(identity) {
		return fmt.Errorf("%w: speaker identity is reserved", ErrInvalidInput)
	}
	return nil
}

// ValidateSpeakers validates a complete speaker preference map.
func ValidateSpeakers(speakers map[string]SpeakerPreference) error {
	if len(speakers) > MaxSpeakers {
		return fmt.Errorf("%w: speakers map exceeds 128 entries", ErrInvalidInput)
	}
	for id, pref := range speakers {
		if err := ValidateSpeakerIdentity(id); err != nil {
			return err
		}
		if err := pref.Validate(); err != nil {
			return err
		}
	}
	return nil
}

// Preference is a snapshot of one listener's mix preferences in one room.
type Preference struct {
	RoomName         string
	ListenerIdentity string
	// Mode is the listener's explicitly requested mode ("" when unset).
	Mode            string
	Speakers        map[string]SpeakerPreference
	Revision        uint64
	AppliedRevision uint64
	UpdatedAt       time.Time
}

// EffectiveRequestedMode returns the listener's requested mode, defaulting to mixed.
func (p Preference) EffectiveRequestedMode() string {
	if p.Mode == ModeDirect {
		return ModeDirect
	}
	return ModeMixed
}

// Worker is a mixer worker heartbeat record. It never contains secrets or addresses.
type Worker struct {
	WorkerID      string
	NodeIDs       []string
	ActiveRooms   int
	Version       string
	CapacityRooms int
	LastSeenAt    time.Time
}

// Covers reports whether the worker declared nodeID.
func (w Worker) Covers(nodeID string) bool {
	return slices.Contains(w.NodeIDs, nodeID)
}

// Options configures a Manager.
type Options struct {
	HeartbeatTTL   time.Duration
	MaxPreferences int
	MaxWorkers     int
	// EvictAfter overrides DefaultEvictAfter (tests only when positive).
	EvictAfter time.Duration
	Now        func() time.Time
}

type prefKey struct {
	room     string
	identity string
}

// Manager is the thread-safe mixer registry and preference store.
type Manager struct {
	mu         sync.Mutex
	ttl        time.Duration
	maxPrefs   int
	maxWorkers int
	evictAfter time.Duration
	now        func() time.Time
	isLive     func(room, identity string) bool
	workers    map[string]Worker
	prefs      map[prefKey]*Preference
	// revSeq allocates revisions from a single manager-wide monotonic counter so
	// a listener's revision stays strictly increasing even if its record is
	// evicted and later recreated.
	revSeq     uint64
	generation uint64
	changed    chan struct{}
}

// NewManager constructs a Manager.
func NewManager(opts Options) *Manager {
	ttl := opts.HeartbeatTTL
	if ttl <= 0 {
		ttl = 15 * time.Second
	}
	maxPrefs := opts.MaxPreferences
	if maxPrefs <= 0 {
		maxPrefs = DefaultMaxPreferences
	}
	maxWorkers := opts.MaxWorkers
	if maxWorkers <= 0 {
		maxWorkers = DefaultMaxWorkers
	}
	now := opts.Now
	if now == nil {
		now = func() time.Time { return time.Now().UTC() }
	}
	evictAfter := opts.EvictAfter
	if evictAfter <= 0 {
		evictAfter = DefaultEvictAfter
	}
	return &Manager{
		ttl:        ttl,
		maxPrefs:   maxPrefs,
		maxWorkers: maxWorkers,
		evictAfter: evictAfter,
		now:        now,
		workers:    make(map[string]Worker),
		prefs:      make(map[prefKey]*Preference),
		generation: 1,
		changed:    make(chan struct{}),
	}
}

// SetClock overrides the clock (tests only).
func (m *Manager) SetClock(now func() time.Time) {
	if m == nil || now == nil {
		return
	}
	m.mu.Lock()
	m.now = now
	m.mu.Unlock()
}

// SetLivenessCheck wires a presence probe; listeners reported live are never
// evicted from a full store. The probe is called with the manager lock held and
// must not call back into the Manager.
func (m *Manager) SetLivenessCheck(isLive func(room, identity string) bool) {
	if m == nil {
		return
	}
	m.mu.Lock()
	m.isLive = isLive
	m.mu.Unlock()
}

// HeartbeatTTL returns the configured heartbeat liveness window.
func (m *Manager) HeartbeatTTL() time.Duration {
	if m == nil {
		return 0
	}
	return m.ttl
}

// Now returns the manager clock's current time.
func (m *Manager) Now() time.Time {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.now().UTC()
}

func (m *Manager) bumpLocked() {
	m.generation++
	close(m.changed)
	m.changed = make(chan struct{})
}

// Bump increments the assignment generation and wakes all long-poll waiters.
func (m *Manager) Bump() {
	if m == nil {
		return
	}
	m.mu.Lock()
	m.bumpLocked()
	m.mu.Unlock()
}

// Generation returns the current assignment generation.
func (m *Manager) Generation() uint64 {
	if m == nil {
		return 0
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.generation
}

// Wait blocks until the generation differs from since, ctx is done, or
// timeout elapses. It returns the generation observed on return.
func (m *Manager) Wait(ctx context.Context, since uint64, timeout time.Duration) uint64 {
	if m == nil {
		return 0
	}
	m.mu.Lock()
	if m.generation != since || timeout <= 0 {
		g := m.generation
		m.mu.Unlock()
		return g
	}
	ch := m.changed
	m.mu.Unlock()

	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case <-ch:
	case <-timer.C:
	case <-ctx.Done():
	}
	return m.Generation()
}

func (m *Manager) healthyLocked(w Worker, now time.Time) bool {
	return !w.LastSeenAt.IsZero() && now.Sub(w.LastSeenAt) <= m.ttl
}

// Heartbeat registers or refreshes a worker. NodeIDs must already be validated.
func (m *Manager) Heartbeat(w Worker) (Worker, error) {
	if m == nil {
		return Worker{}, ErrInvalidInput
	}
	w.WorkerID = strings.TrimSpace(w.WorkerID)
	if w.WorkerID == "" {
		return Worker{}, ErrInvalidInput
	}
	nodeIDs := slices.Clone(w.NodeIDs)
	sort.Strings(nodeIDs)
	w.NodeIDs = slices.Compact(nodeIDs)

	m.mu.Lock()
	defer m.mu.Unlock()
	now := m.now().UTC()
	// Prune long-dead workers to bound memory.
	for id, existing := range m.workers {
		if now.Sub(existing.LastSeenAt) > m.ttl*workerRetentionMultiple {
			delete(m.workers, id)
		}
	}
	prev, existed := m.workers[w.WorkerID]
	if !existed && len(m.workers) >= m.maxWorkers {
		return Worker{}, ErrTooManyWorkers
	}
	wasHealthy := existed && m.healthyLocked(prev, now)
	w.LastSeenAt = now
	m.workers[w.WorkerID] = w
	if !wasHealthy || !slices.Equal(prev.NodeIDs, w.NodeIDs) {
		m.bumpLocked()
	}
	return cloneWorker(w), nil
}

// HealthyWorker returns the worker record when it has a live heartbeat.
func (m *Manager) HealthyWorker(workerID string) (Worker, bool) {
	if m == nil {
		return Worker{}, false
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	w, ok := m.workers[strings.TrimSpace(workerID)]
	if !ok || !m.healthyLocked(w, m.now().UTC()) {
		return Worker{}, false
	}
	return cloneWorker(w), true
}

// HealthyWorkerCount returns the number of workers with a live heartbeat.
func (m *Manager) HealthyWorkerCount() int {
	if m == nil {
		return 0
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	now := m.now().UTC()
	count := 0
	for _, w := range m.workers {
		if m.healthyLocked(w, now) {
			count++
		}
	}
	return count
}

// HealthyForNode reports whether at least one healthy worker covers nodeID.
func (m *Manager) HealthyForNode(nodeID string) bool {
	if m == nil {
		return false
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	now := m.now().UTC()
	for _, w := range m.workers {
		if m.healthyLocked(w, now) && w.Covers(nodeID) {
			return true
		}
	}
	return false
}

// OwnerForRoom deterministically selects the single healthy worker covering
// nodeID that owns roomName (rendezvous / highest-random-weight hashing).
// It returns "" when no healthy worker covers nodeID.
func (m *Manager) OwnerForRoom(nodeID, roomName string) string {
	if m == nil {
		return ""
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	now := m.now().UTC()
	best := ""
	var bestScore uint64
	for id, w := range m.workers {
		if !m.healthyLocked(w, now) || !w.Covers(nodeID) {
			continue
		}
		score := rendezvousScore(id, roomName)
		if best == "" || score > bestScore || (score == bestScore && id < best) {
			best = id
			bestScore = score
		}
	}
	return best
}

func rendezvousScore(workerID, roomName string) uint64 {
	h := fnv.New64a()
	_, _ = h.Write([]byte(workerID))
	_, _ = h.Write([]byte{0})
	_, _ = h.Write([]byte(roomName))
	// splitmix64 finalizer: FNV-1a alone avalanches poorly for short, similar
	// worker IDs, which would skew rendezvous ownership.
	x := h.Sum64()
	x ^= x >> 30
	x *= 0xbf58476d1ce4e5b9
	x ^= x >> 27
	x *= 0x94d049bb133111eb
	x ^= x >> 31
	return x
}

func cloneWorker(w Worker) Worker {
	w.NodeIDs = slices.Clone(w.NodeIDs)
	return w
}

func clonePreference(p *Preference) Preference {
	out := *p
	out.Speakers = make(map[string]SpeakerPreference, len(p.Speakers))
	for k, v := range p.Speakers {
		out.Speakers[k] = v
	}
	return out
}

func normalizeKey(room, identity string) prefKey {
	return prefKey{room: strings.TrimSpace(room), identity: strings.TrimSpace(identity)}
}

// Get returns the listener's preferences (zero-revision defaults when unset).
func (m *Manager) Get(room, identity string) Preference {
	key := normalizeKey(room, identity)
	if m == nil {
		return Preference{RoomName: key.room, ListenerIdentity: key.identity, Speakers: map[string]SpeakerPreference{}}
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if p, ok := m.prefs[key]; ok {
		return clonePreference(p)
	}
	return Preference{RoomName: key.room, ListenerIdentity: key.identity, Speakers: map[string]SpeakerPreference{}}
}

func (m *Manager) recordLocked(key prefKey) (*Preference, error) {
	if p, ok := m.prefs[key]; ok {
		return p, nil
	}
	if len(m.prefs) >= m.maxPrefs && !m.evictIdleLocked() {
		return nil, ErrStoreFull
	}
	p := &Preference{RoomName: key.room, ListenerIdentity: key.identity, Speakers: map[string]SpeakerPreference{}}
	m.prefs[key] = p
	return p, nil
}

// evictIdleLocked drops the least-recently-updated record whose listener is not
// currently live in the room (per the liveness probe) and that has been idle for
// at least evictAfter, so a flood of new listeners cannot permanently lock
// everyone else out of the store. Live listeners are never evicted, revisions
// stay monotonic via revSeq, and the generation is bumped so the owning mixer
// refetches assignments. It reports whether a record was evicted.
//
// Known limitation: the scan is O(n) under the manager lock and only runs when
// the store is at capacity (DefaultMaxPreferences); an indexed LRU can replace
// it if that path ever becomes hot.
func (m *Manager) evictIdleLocked() bool {
	cutoff := m.now().UTC().Add(-m.evictAfter)
	var (
		victim prefKey
		oldest time.Time
		found  bool
	)
	for key, p := range m.prefs {
		if p.UpdatedAt.After(cutoff) {
			continue
		}
		if found && !p.UpdatedAt.Before(oldest) {
			continue
		}
		if m.isLive != nil && m.isLive(key.room, key.identity) {
			continue
		}
		victim, oldest, found = key, p.UpdatedAt, true
	}
	if found {
		delete(m.prefs, victim)
		m.bumpLocked()
	}
	return found
}

func (m *Manager) nextRevisionLocked() uint64 {
	m.revSeq++
	return m.revSeq
}

// Update applies a preference mutation and atomically increments revision.
// A nil mode leaves the stored mode unchanged; a nil speakers map leaves the
// stored map unchanged, while a non-nil map replaces it entirely.
func (m *Manager) Update(room, identity string, mode *string, speakers map[string]SpeakerPreference) (Preference, error) {
	if m == nil {
		return Preference{}, ErrInvalidInput
	}
	key := normalizeKey(room, identity)
	if key.room == "" || key.identity == "" {
		return Preference{}, ErrInvalidInput
	}
	if mode != nil && !IsValidMode(*mode) {
		return Preference{}, ErrInvalidInput
	}
	if speakers != nil {
		if err := ValidateSpeakers(speakers); err != nil {
			return Preference{}, err
		}
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	p, err := m.recordLocked(key)
	if err != nil {
		return Preference{}, err
	}
	if mode != nil {
		p.Mode = *mode
	}
	if speakers != nil {
		next := make(map[string]SpeakerPreference, len(speakers))
		for k, v := range speakers {
			next[k] = v
		}
		p.Speakers = next
	}
	p.Revision = m.nextRevisionLocked()
	p.UpdatedAt = m.now().UTC()
	m.bumpLocked()
	return clonePreference(p), nil
}

// SetPreferredMode records a listener's requested mode (e.g. from a token
// request), incrementing revision only when it actually changes.
func (m *Manager) SetPreferredMode(room, identity, mode string) (Preference, bool, error) {
	if m == nil {
		return Preference{}, false, ErrInvalidInput
	}
	key := normalizeKey(room, identity)
	if key.room == "" || key.identity == "" || !IsValidMode(mode) {
		return Preference{}, false, ErrInvalidInput
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if p, ok := m.prefs[key]; ok && p.EffectiveRequestedMode() == mode {
		return clonePreference(p), false, nil
	}
	if _, ok := m.prefs[key]; !ok && mode == ModeMixed {
		// Default mode already; nothing to record.
		return Preference{RoomName: key.room, ListenerIdentity: key.identity, Speakers: map[string]SpeakerPreference{}}, false, nil
	}
	p, err := m.recordLocked(key)
	if err != nil {
		return Preference{}, false, err
	}
	p.Mode = mode
	p.Revision = m.nextRevisionLocked()
	p.UpdatedAt = m.now().UTC()
	m.bumpLocked()
	return clonePreference(p), true, nil
}

// Reset clears a listener's mode and speaker preferences back to defaults while
// still incrementing revision so split-out speakers re-fold deterministically.
// When no preferences are stored it is a no-op that never allocates a record
// (so DELETE cannot be used to exhaust the store) and returns the defaults.
func (m *Manager) Reset(room, identity string) (Preference, error) {
	if m == nil {
		return Preference{}, ErrInvalidInput
	}
	key := normalizeKey(room, identity)
	if key.room == "" || key.identity == "" {
		return Preference{}, ErrInvalidInput
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	p, ok := m.prefs[key]
	if !ok {
		return Preference{RoomName: key.room, ListenerIdentity: key.identity, Speakers: map[string]SpeakerPreference{}}, nil
	}
	p.Mode = ""
	p.Speakers = map[string]SpeakerPreference{}
	p.Revision = m.nextRevisionLocked()
	p.UpdatedAt = m.now().UTC()
	m.bumpLocked()
	return clonePreference(p), nil
}

// Ack monotonically advances applied_revision. Stale acks are ignored
// (idempotent); acks ahead of the issued revision return ErrRevisionAhead.
func (m *Manager) Ack(room, identity string, applied uint64) (Preference, error) {
	if m == nil {
		return Preference{}, ErrInvalidInput
	}
	key := normalizeKey(room, identity)
	if key.room == "" || key.identity == "" {
		return Preference{}, ErrInvalidInput
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	p, ok := m.prefs[key]
	if !ok {
		if applied > 0 {
			return Preference{}, ErrRevisionAhead
		}
		return Preference{RoomName: key.room, ListenerIdentity: key.identity, Speakers: map[string]SpeakerPreference{}}, nil
	}
	if applied > p.Revision {
		return Preference{}, ErrRevisionAhead
	}
	if applied > p.AppliedRevision {
		p.AppliedRevision = applied
	}
	return clonePreference(p), nil
}

// ListRoom returns all stored listener preferences for room sorted by identity.
func (m *Manager) ListRoom(room string) []Preference {
	if m == nil {
		return nil
	}
	room = strings.TrimSpace(room)
	m.mu.Lock()
	defer m.mu.Unlock()
	out := make([]Preference, 0)
	for key, p := range m.prefs {
		if key.room == room {
			out = append(out, clonePreference(p))
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i].ListenerIdentity < out[j].ListenerIdentity })
	return out
}

// RoomsWithPreferences returns the distinct room names holding stored preferences.
func (m *Manager) RoomsWithPreferences() map[string]struct{} {
	out := make(map[string]struct{})
	if m == nil {
		return out
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	for key := range m.prefs {
		out[key.room] = struct{}{}
	}
	return out
}

// DeleteRoom drops all stored preferences for room (e.g. on channel deletion).
func (m *Manager) DeleteRoom(room string) {
	if m == nil {
		return
	}
	room = strings.TrimSpace(room)
	m.mu.Lock()
	defer m.mu.Unlock()
	removed := false
	for key := range m.prefs {
		if key.room == room {
			delete(m.prefs, key)
			removed = true
		}
	}
	if removed {
		m.bumpLocked()
	}
}

// SyncState derives the preference sync state for an effective mode/reason.
// Listeners in client-override direct mode apply routing locally and do not
// wait for a mixer ack (including when the room has zero mixed listeners and
// no mixer is assigned), so ReasonClientOverride immediately returns
// SyncApplied.
func SyncState(reason string, p Preference) string {
	switch reason {
	case ReasonE2EE, ReasonMixerUnavailable:
		return SyncUnavailable
	case ReasonClientOverride:
		return SyncApplied
	default:
		if p.AppliedRevision >= p.Revision {
			return SyncApplied
		}
		return SyncPending
	}
}
