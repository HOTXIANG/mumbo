package policy

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/netip"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
	"unicode/utf8"
)

const (
	// MaxIdentityLength is the maximum rune length allowed for identities.
	MaxIdentityLength = 128
	// MaxReasonLength is the maximum rune length allowed for ban reasons.
	MaxReasonLength = 512
	// MaxNoteLength is the maximum rune length allowed for allowlist notes.
	MaxNoteLength = 512

	snapshotSchemaVersion = 1
	banIDBytes            = 12
)

// AllowlistMode controls whether the identity allowlist is enforced at token-mint time.
type AllowlistMode string

const (
	// AllowlistModeOff disables allowlist enforcement (only bans apply).
	AllowlistModeOff AllowlistMode = "off"
	// AllowlistModeEnforce restricts token minting to identities present in the allowlist.
	AllowlistModeEnforce AllowlistMode = "enforce"
)

// Valid reports whether m is a supported allowlist mode.
func (m AllowlistMode) Valid() bool {
	return m == AllowlistModeOff || m == AllowlistModeEnforce
}

// Token-mint denial codes aligned with protocol/openapi.yaml and issue #19.
const (
	DenyCodeBanned         = "banned"
	DenyCodeNotAllowlisted = "not_allowlisted"
)

// Sentinel errors returned by Store operations.
var (
	ErrNotFound     = errors.New("policy entry not found")
	ErrConflict     = errors.New("policy version conflict")
	ErrInvalidInput = errors.New("invalid policy input")
)

// Ban represents an identity and/or IP/CIDR ban rule.
type Ban struct {
	ID        string     `json:"id"`
	Identity  string     `json:"identity,omitempty"`
	IPCIDR    string     `json:"ip_cidr,omitempty"`
	Reason    string     `json:"reason"`
	ExpiresAt *time.Time `json:"expires_at"`
	Version   int64      `json:"version"`
	CreatedBy string     `json:"created_by,omitempty"`
	CreatedAt time.Time  `json:"created_at"`
	UpdatedAt time.Time  `json:"updated_at"`
}

// AllowlistEntry represents a single allowlisted identity.
type AllowlistEntry struct {
	Identity  string    `json:"identity"`
	Note      string    `json:"note,omitempty"`
	Version   int64     `json:"version"`
	CreatedBy string    `json:"created_by,omitempty"`
	CreatedAt time.Time `json:"created_at"`
	UpdatedAt time.Time `json:"updated_at"`
}

// AllowlistState represents the current allowlist mode and all entries.
type AllowlistState struct {
	Mode      AllowlistMode    `json:"mode"`
	Version   int64            `json:"version"`
	UpdatedAt time.Time        `json:"updated_at"`
	Entries   []AllowlistEntry `json:"entries"`
}

// CreateBanInput describes parameters for creating a new ban.
type CreateBanInput struct {
	Identity  string
	IPCIDR    string
	Reason    string
	ExpiresAt *time.Time
	CreatedBy string
}

// UpdateBanInput describes partial updates to an existing ban.
// ExpectedVersion > 0 enforces optimistic concurrency control.
type UpdateBanInput struct {
	Identity        *string
	IPCIDR          *string
	Reason          *string
	ExpiresAt       *time.Time
	ClearExpiresAt  bool
	ExpectedVersion int64
}

// SetAllowlistModeInput describes a change to the allowlist enforcement mode.
// ExpectedVersion > 0 enforces optimistic concurrency control against AllowlistState.Version.
type SetAllowlistModeInput struct {
	Mode            AllowlistMode
	ExpectedVersion int64
}

// UpsertAllowlistInput creates or updates an allowlist entry.
// ExpectedVersion > 0 enforces optimistic concurrency control against the entry's version.
type UpsertAllowlistInput struct {
	Identity        string
	Note            string
	CreatedBy       string
	ExpectedVersion int64
}

// AccessDecision reports whether token minting is permitted for an identity/IP pair.
type AccessDecision struct {
	Allowed bool
	Code    string
	Reason  string
	BanID   string
}

// Store defines the atomic policy backend for bans and allowlists.
// The default implementation is pure-Go atomic JSON/in-memory, designed to be
// swappable for a future SQLite or PostgreSQL backend (issue #19).
type Store interface {
	ListBans(ctx context.Context, includeExpired bool) ([]Ban, error)
	GetBan(ctx context.Context, id string) (Ban, error)
	CreateBan(ctx context.Context, input CreateBanInput) (Ban, error)
	UpdateBan(ctx context.Context, id string, input UpdateBanInput) (Ban, error)
	DeleteBan(ctx context.Context, id string, expectedVersion int64) (Ban, error)

	GetAllowlist(ctx context.Context) (AllowlistState, error)
	SetAllowlistMode(ctx context.Context, input SetAllowlistModeInput) (AllowlistState, error)
	UpsertAllowlistEntry(ctx context.Context, input UpsertAllowlistInput) (entry AllowlistEntry, created bool, stateVersion int64, err error)
	DeleteAllowlistEntry(ctx context.Context, identity string, expectedVersion int64) (stateVersion int64, err error)

	CheckAccess(ctx context.Context, identity string, clientIP netip.Addr) (AccessDecision, error)
}

// StoreOption configures a LocalStore.
type StoreOption func(*LocalStore)

// WithClock overrides the clock used for timestamps and ban expiry evaluation.
func WithClock(now func() time.Time) StoreOption {
	return func(s *LocalStore) {
		if now != nil {
			s.now = func() time.Time { return now().UTC() }
		}
	}
}

type persistedAllowlist struct {
	Mode      AllowlistMode    `json:"mode"`
	Version   int64            `json:"version"`
	UpdatedAt time.Time        `json:"updated_at"`
	Entries   []AllowlistEntry `json:"entries"`
}

type persistedSnapshot struct {
	SchemaVersion int                `json:"schema_version"`
	Bans          []Ban              `json:"bans"`
	Allowlist     persistedAllowlist `json:"allowlist"`
}

type banRecord struct {
	ban    Ban
	prefix netip.Prefix
	hasIP  bool
}

// LocalStore is a thread-safe pure-Go Store supporting in-memory mode and
// atomic JSON file persistence (temp file + fsync + close + rename, CGO_ENABLED=0 safe).
type LocalStore struct {
	mu               sync.RWMutex
	path             string
	now              func() time.Time
	bans             map[string]banRecord
	allowlistMode    AllowlistMode
	allowlistVersion int64
	allowlistUpdated time.Time
	allowlistEntries map[string]AllowlistEntry // keyed by lowercase identity
}

// NewMemoryStore creates an in-memory LocalStore with no disk persistence.
func NewMemoryStore(opts ...StoreOption) *LocalStore {
	nowFn := func() time.Time { return time.Now().UTC() }
	s := &LocalStore{
		now:              nowFn,
		bans:             make(map[string]banRecord),
		allowlistMode:    AllowlistModeOff,
		allowlistVersion: 1,
		allowlistUpdated: nowFn(),
		allowlistEntries: make(map[string]AllowlistEntry),
	}
	for _, opt := range opts {
		if opt != nil {
			opt(s)
		}
	}
	if s.allowlistUpdated.IsZero() {
		s.allowlistUpdated = s.now()
	}
	return s
}

// NewFileStore creates a LocalStore backed by an atomic JSON file at path.
// Existing state is loaded and strictly validated on startup (malformed IPv4/IPv6
// CIDRs fail fast instead of being silently zeroed).
func NewFileStore(path string, opts ...StoreOption) (*LocalStore, error) {
	cleaned := strings.TrimSpace(path)
	if cleaned == "" {
		return nil, errors.New("policy file path must not be empty")
	}
	s := NewMemoryStore(opts...)
	s.path = cleaned
	if err := s.loadFromDisk(); err != nil {
		return nil, err
	}
	return s, nil
}

// Path returns the configured persistence file path, or empty for in-memory mode.
func (s *LocalStore) Path() string {
	return s.path
}

// ParseIPCIDR strictly parses an IPv4/IPv6 address or CIDR prefix using net/netip.
// Bare addresses are normalized to /32 (IPv4) or /128 (IPv6). IPv6 zones and
// malformed addresses/prefix lengths are rejected with ErrInvalidInput — never
// falling back to a zero address or wildcard match.
func ParseIPCIDR(raw string) (netip.Prefix, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return netip.Prefix{}, fmt.Errorf("%w: ip_cidr must not be empty", ErrInvalidInput)
	}
	if strings.Contains(trimmed, "%") {
		return netip.Prefix{}, fmt.Errorf("%w: IPv6 zone identifiers are not allowed in ip_cidr", ErrInvalidInput)
	}

	if strings.Contains(trimmed, "/") {
		prefix, err := netip.ParsePrefix(trimmed)
		if err != nil || !prefix.IsValid() {
			return netip.Prefix{}, fmt.Errorf("%w: invalid ip_cidr %q", ErrInvalidInput, trimmed)
		}
		if prefix.Addr().Zone() != "" {
			return netip.Prefix{}, fmt.Errorf("%w: IPv6 zone identifiers are not allowed in ip_cidr", ErrInvalidInput)
		}
		if prefix.Addr().Is4In6() {
			if prefix.Bits() < 96 {
				return netip.Prefix{}, fmt.Errorf("%w: invalid ip_cidr %q: IPv4-mapped IPv6 prefix must have prefix length >= 96", ErrInvalidInput, trimmed)
			}
			prefix = netip.PrefixFrom(prefix.Addr().Unmap(), prefix.Bits()-96)
		}
		prefix = prefix.Masked()
		if prefix.Bits() == 0 {
			return netip.Prefix{}, fmt.Errorf("%w: invalid ip_cidr %q: wildcard /0 prefix is not allowed", ErrInvalidInput, trimmed)
		}
		return prefix, nil
	}

	addr, err := netip.ParseAddr(trimmed)
	if err != nil || !addr.IsValid() {
		return netip.Prefix{}, fmt.Errorf("%w: invalid ip_cidr %q", ErrInvalidInput, trimmed)
	}
	if addr.Zone() != "" {
		return netip.Prefix{}, fmt.Errorf("%w: IPv6 zone identifiers are not allowed in ip_cidr", ErrInvalidInput)
	}
	addr = addr.Unmap()
	return netip.PrefixFrom(addr, addr.BitLen()), nil
}

// ParseClientAddr strictly parses a client IP string for access checks.
// Returns an invalid zero netip.Addr when empty or malformed so callers never
// match against a fabricated zero address.
func ParseClientAddr(raw string) (netip.Addr, bool) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" || strings.Contains(trimmed, "%") {
		return netip.Addr{}, false
	}
	addr, err := netip.ParseAddr(trimmed)
	if err != nil || !addr.IsValid() || addr.Zone() != "" {
		return netip.Addr{}, false
	}
	return addr.Unmap(), true
}

// MaskIPCIDR returns a redacted representation of an IP/CIDR string suitable
// for non-admin roles (viewer/moderator).
func MaskIPCIDR(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return ""
	}
	prefix, err := ParseIPCIDR(trimmed)
	if err != nil {
		return "***"
	}
	addr := prefix.Addr()
	bits := prefix.Bits()
	if addr.Is4() {
		b := addr.As4()
		return fmt.Sprintf("%d.%d.*.*/%d", b[0], b[1], bits)
	}
	b := addr.As16()
	h0 := uint16(b[0])<<8 | uint16(b[1])
	h1 := uint16(b[2])<<8 | uint16(b[3])
	return fmt.Sprintf("%x:%x::*/%d", h0, h1, bits)
}

// ListBans returns bans in deterministic order (created_at asc, id asc).
func (s *LocalStore) ListBans(_ context.Context, includeExpired bool) ([]Ban, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()

	now := s.now()
	out := make([]Ban, 0, len(s.bans))
	for _, rec := range s.bans {
		if !includeExpired && isExpired(rec.ban.ExpiresAt, now) {
			continue
		}
		out = append(out, cloneBan(rec.ban))
	}
	sort.Slice(out, func(i, j int) bool {
		if !out[i].CreatedAt.Equal(out[j].CreatedAt) {
			return out[i].CreatedAt.Before(out[j].CreatedAt)
		}
		return out[i].ID < out[j].ID
	})
	return out, nil
}

// GetBan returns a single ban by ID.
func (s *LocalStore) GetBan(_ context.Context, id string) (Ban, error) {
	id = strings.TrimSpace(id)
	if id == "" {
		return Ban{}, ErrNotFound
	}
	s.mu.RLock()
	defer s.mu.RUnlock()

	rec, ok := s.bans[id]
	if !ok {
		return Ban{}, ErrNotFound
	}
	return cloneBan(rec.ban), nil
}

// CreateBan validates and atomically persists a new ban rule.
func (s *LocalStore) CreateBan(_ context.Context, input CreateBanInput) (Ban, error) {
	identity := strings.TrimSpace(input.Identity)
	reason := strings.TrimSpace(input.Reason)
	createdBy := strings.TrimSpace(input.CreatedBy)
	if err := validateIdentityOptional(identity); err != nil {
		return Ban{}, err
	}
	if utf8.RuneCountInString(reason) > MaxReasonLength {
		return Ban{}, fmt.Errorf("%w: reason exceeds maximum length", ErrInvalidInput)
	}

	var prefix netip.Prefix
	var hasIP bool
	var canonicalCIDR string
	if rawCIDR := strings.TrimSpace(input.IPCIDR); rawCIDR != "" {
		p, err := ParseIPCIDR(rawCIDR)
		if err != nil {
			return Ban{}, err
		}
		prefix = p
		hasIP = true
		canonicalCIDR = p.String()
	}

	if identity == "" && !hasIP {
		return Ban{}, fmt.Errorf("%w: at least one of identity or ip_cidr is required", ErrInvalidInput)
	}

	id, err := generateBanID()
	if err != nil {
		return Ban{}, fmt.Errorf("generate ban id: %w", err)
	}

	var expiresAt *time.Time
	if input.ExpiresAt != nil {
		t := input.ExpiresAt.UTC()
		expiresAt = &t
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	now := s.now()
	ban := Ban{
		ID:        id,
		Identity:  identity,
		IPCIDR:    canonicalCIDR,
		Reason:    reason,
		ExpiresAt: expiresAt,
		Version:   1,
		CreatedBy: createdBy,
		CreatedAt: now,
		UpdatedAt: now,
	}

	nextBans := cloneBanMap(s.bans)
	nextBans[id] = banRecord{ban: cloneBan(ban), prefix: prefix, hasIP: hasIP}

	if err := s.persistLocked(nextBans, s.allowlistMode, s.allowlistVersion, s.allowlistUpdated, s.allowlistEntries); err != nil {
		return Ban{}, err
	}
	s.bans = nextBans
	return cloneBan(ban), nil
}

// UpdateBan applies a partial update to an existing ban with optional optimistic locking.
func (s *LocalStore) UpdateBan(_ context.Context, id string, input UpdateBanInput) (Ban, error) {
	id = strings.TrimSpace(id)
	if id == "" {
		return Ban{}, ErrNotFound
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	existing, ok := s.bans[id]
	if !ok {
		return Ban{}, ErrNotFound
	}
	if input.ExpectedVersion > 0 && existing.ban.Version != input.ExpectedVersion {
		return Ban{}, fmt.Errorf("%w: expected version %d, current version %d", ErrConflict, input.ExpectedVersion, existing.ban.Version)
	}

	updated := cloneBan(existing.ban)
	prefix := existing.prefix
	hasIP := existing.hasIP

	if input.Identity != nil {
		identity := strings.TrimSpace(*input.Identity)
		if err := validateIdentityOptional(identity); err != nil {
			return Ban{}, err
		}
		updated.Identity = identity
	}

	if input.IPCIDR != nil {
		rawCIDR := strings.TrimSpace(*input.IPCIDR)
		if rawCIDR == "" {
			updated.IPCIDR = ""
			prefix = netip.Prefix{}
			hasIP = false
		} else {
			p, err := ParseIPCIDR(rawCIDR)
			if err != nil {
				return Ban{}, err
			}
			updated.IPCIDR = p.String()
			prefix = p
			hasIP = true
		}
	}

	if input.Reason != nil {
		reason := strings.TrimSpace(*input.Reason)
		if utf8.RuneCountInString(reason) > MaxReasonLength {
			return Ban{}, fmt.Errorf("%w: reason exceeds maximum length", ErrInvalidInput)
		}
		updated.Reason = reason
	}

	if input.ClearExpiresAt {
		updated.ExpiresAt = nil
	} else if input.ExpiresAt != nil {
		t := input.ExpiresAt.UTC()
		updated.ExpiresAt = &t
	}

	if updated.Identity == "" && !hasIP {
		return Ban{}, fmt.Errorf("%w: at least one of identity or ip_cidr is required", ErrInvalidInput)
	}

	updated.Version = existing.ban.Version + 1
	updated.UpdatedAt = s.now()

	nextBans := cloneBanMap(s.bans)
	nextBans[id] = banRecord{ban: cloneBan(updated), prefix: prefix, hasIP: hasIP}

	if err := s.persistLocked(nextBans, s.allowlistMode, s.allowlistVersion, s.allowlistUpdated, s.allowlistEntries); err != nil {
		return Ban{}, err
	}
	s.bans = nextBans
	return cloneBan(updated), nil
}

// DeleteBan removes a ban by ID with optional optimistic version verification.
func (s *LocalStore) DeleteBan(_ context.Context, id string, expectedVersion int64) (Ban, error) {
	id = strings.TrimSpace(id)
	if id == "" {
		return Ban{}, ErrNotFound
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	existing, ok := s.bans[id]
	if !ok {
		return Ban{}, ErrNotFound
	}
	if expectedVersion > 0 && existing.ban.Version != expectedVersion {
		return Ban{}, fmt.Errorf("%w: expected version %d, current version %d", ErrConflict, expectedVersion, existing.ban.Version)
	}

	nextBans := cloneBanMap(s.bans)
	delete(nextBans, id)

	if err := s.persistLocked(nextBans, s.allowlistMode, s.allowlistVersion, s.allowlistUpdated, s.allowlistEntries); err != nil {
		return Ban{}, err
	}
	s.bans = nextBans
	return cloneBan(existing.ban), nil
}

// GetAllowlist returns the current allowlist mode, version, and sorted entries.
func (s *LocalStore) GetAllowlist(_ context.Context) (AllowlistState, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.allowlistStateLocked(), nil
}

// SetAllowlistMode toggles allowlist mode between "off" and "enforce".
func (s *LocalStore) SetAllowlistMode(_ context.Context, input SetAllowlistModeInput) (AllowlistState, error) {
	mode := AllowlistMode(strings.TrimSpace(string(input.Mode)))
	if !mode.Valid() {
		return AllowlistState{}, fmt.Errorf("%w: allowlist mode must be %q or %q", ErrInvalidInput, AllowlistModeOff, AllowlistModeEnforce)
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	if input.ExpectedVersion > 0 && s.allowlistVersion != input.ExpectedVersion {
		return AllowlistState{}, fmt.Errorf("%w: expected version %d, current version %d", ErrConflict, input.ExpectedVersion, s.allowlistVersion)
	}

	nextVersion := s.allowlistVersion + 1
	now := s.now()
	if err := s.persistLocked(s.bans, mode, nextVersion, now, s.allowlistEntries); err != nil {
		return AllowlistState{}, err
	}
	s.allowlistMode = mode
	s.allowlistVersion = nextVersion
	s.allowlistUpdated = now
	return s.allowlistStateLocked(), nil
}

// UpsertAllowlistEntry atomically creates or updates a single allowlist entry.
func (s *LocalStore) UpsertAllowlistEntry(_ context.Context, input UpsertAllowlistInput) (AllowlistEntry, bool, int64, error) {
	identity := strings.TrimSpace(input.Identity)
	if identity == "" {
		return AllowlistEntry{}, false, 0, fmt.Errorf("%w: identity is required", ErrInvalidInput)
	}
	if utf8.RuneCountInString(identity) > MaxIdentityLength {
		return AllowlistEntry{}, false, 0, fmt.Errorf("%w: identity exceeds maximum length", ErrInvalidInput)
	}
	note := strings.TrimSpace(input.Note)
	if utf8.RuneCountInString(note) > MaxNoteLength {
		return AllowlistEntry{}, false, 0, fmt.Errorf("%w: note exceeds maximum length", ErrInvalidInput)
	}
	createdBy := strings.TrimSpace(input.CreatedBy)
	key := strings.ToLower(identity)

	s.mu.Lock()
	defer s.mu.Unlock()

	now := s.now()
	existing, exists := s.allowlistEntries[key]
	if input.ExpectedVersion > 0 {
		if !exists || existing.Version != input.ExpectedVersion {
			return AllowlistEntry{}, false, 0, fmt.Errorf("%w: allowlist entry version conflict", ErrConflict)
		}
	}

	var entry AllowlistEntry
	created := !exists
	if exists {
		entry = AllowlistEntry{
			Identity:  identity,
			Note:      note,
			Version:   existing.Version + 1,
			CreatedBy: existing.CreatedBy,
			CreatedAt: existing.CreatedAt,
			UpdatedAt: now,
		}
	} else {
		entry = AllowlistEntry{
			Identity:  identity,
			Note:      note,
			Version:   1,
			CreatedBy: createdBy,
			CreatedAt: now,
			UpdatedAt: now,
		}
	}

	nextEntries := cloneAllowlistMap(s.allowlistEntries)
	nextEntries[key] = entry
	nextStateVersion := s.allowlistVersion + 1

	if err := s.persistLocked(s.bans, s.allowlistMode, nextStateVersion, now, nextEntries); err != nil {
		return AllowlistEntry{}, false, 0, err
	}
	s.allowlistEntries = nextEntries
	s.allowlistVersion = nextStateVersion
	s.allowlistUpdated = now
	return entry, created, nextStateVersion, nil
}

// DeleteAllowlistEntry atomically deletes a single allowlist entry by identity.
func (s *LocalStore) DeleteAllowlistEntry(_ context.Context, identity string, expectedVersion int64) (int64, error) {
	identity = strings.TrimSpace(identity)
	if identity == "" {
		return 0, ErrNotFound
	}
	key := strings.ToLower(identity)

	s.mu.Lock()
	defer s.mu.Unlock()

	existing, exists := s.allowlistEntries[key]
	if !exists {
		return 0, ErrNotFound
	}
	if expectedVersion > 0 && existing.Version != expectedVersion {
		return 0, fmt.Errorf("%w: expected version %d, current version %d", ErrConflict, expectedVersion, existing.Version)
	}

	nextEntries := cloneAllowlistMap(s.allowlistEntries)
	delete(nextEntries, key)
	nextStateVersion := s.allowlistVersion + 1
	now := s.now()

	if err := s.persistLocked(s.bans, s.allowlistMode, nextStateVersion, now, nextEntries); err != nil {
		return 0, err
	}
	s.allowlistEntries = nextEntries
	s.allowlistVersion = nextStateVersion
	s.allowlistUpdated = now
	return nextStateVersion, nil
}

// CheckAccess evaluates active bans first (bans always override allowlist membership),
// then allowlist enforcement when mode is "enforce".
// A ban containing both identity and ip_cidr matches if either condition matches
// (fail-safe Mumble-style semantics). Invalid clientIP values never match IP rules.
func (s *LocalStore) CheckAccess(_ context.Context, identity string, clientIP netip.Addr) (AccessDecision, error) {
	identity = strings.TrimSpace(identity)
	hasClientIP := clientIP.IsValid() && clientIP.Zone() == ""
	if hasClientIP {
		clientIP = clientIP.Unmap()
	}

	s.mu.RLock()
	defer s.mu.RUnlock()

	now := s.now()
	// Check active bans in deterministic order.
	var matchedBan *Ban
	for _, rec := range s.bans {
		if isExpired(rec.ban.ExpiresAt, now) {
			continue
		}
		identityMatch := rec.ban.Identity != "" && identity != "" && strings.EqualFold(rec.ban.Identity, identity)
		ipMatch := rec.hasIP && hasClientIP && rec.prefix.Contains(clientIP)
		if identityMatch || ipMatch {
			if matchedBan == nil || rec.ban.CreatedAt.Before(matchedBan.CreatedAt) ||
				(rec.ban.CreatedAt.Equal(matchedBan.CreatedAt) && rec.ban.ID < matchedBan.ID) {
				b := cloneBan(rec.ban)
				matchedBan = &b
			}
		}
	}
	if matchedBan != nil {
		reason := matchedBan.Reason
		if reason == "" {
			reason = "access denied by active ban"
		}
		return AccessDecision{
			Allowed: false,
			Code:    DenyCodeBanned,
			Reason:  reason,
			BanID:   matchedBan.ID,
		}, nil
	}

	if s.allowlistMode == AllowlistModeEnforce {
		if identity == "" {
			return AccessDecision{
				Allowed: false,
				Code:    DenyCodeNotAllowlisted,
				Reason:  "identity is not on the allowlist",
			}, nil
		}
		if _, ok := s.allowlistEntries[strings.ToLower(identity)]; !ok {
			return AccessDecision{
				Allowed: false,
				Code:    DenyCodeNotAllowlisted,
				Reason:  "identity is not on the allowlist",
			}, nil
		}
	}

	return AccessDecision{Allowed: true}, nil
}

func (s *LocalStore) allowlistStateLocked() AllowlistState {
	entries := sortedAllowlistEntries(s.allowlistEntries)
	return AllowlistState{
		Mode:      s.allowlistMode,
		Version:   s.allowlistVersion,
		UpdatedAt: s.allowlistUpdated,
		Entries:   entries,
	}
}

func (s *LocalStore) loadFromDisk() error {
	data, err := os.ReadFile(s.path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return fmt.Errorf("read policy file %q: %w", s.path, err)
	}

	var snap persistedSnapshot
	if err := json.Unmarshal(data, &snap); err != nil {
		return fmt.Errorf("decode policy file %q: %w", s.path, err)
	}
	if snap.SchemaVersion != 0 && snap.SchemaVersion != snapshotSchemaVersion {
		return fmt.Errorf("unsupported policy schema_version %d in %q", snap.SchemaVersion, s.path)
	}

	mode := snap.Allowlist.Mode
	if mode == "" {
		mode = AllowlistModeOff
	}
	if !mode.Valid() {
		return fmt.Errorf("invalid persisted allowlist mode %q in %q", mode, s.path)
	}

	bans := make(map[string]banRecord, len(snap.Bans))
	for _, b := range snap.Bans {
		id := strings.TrimSpace(b.ID)
		if id == "" {
			return fmt.Errorf("persisted ban has empty id in %q", s.path)
		}
		if _, dup := bans[id]; dup {
			return fmt.Errorf("duplicate persisted ban id %q in %q", id, s.path)
		}
		b.ID = id
		b.Identity = strings.TrimSpace(b.Identity)
		b.Reason = strings.TrimSpace(b.Reason)
		b.CreatedBy = strings.TrimSpace(b.CreatedBy)
		if b.Version <= 0 {
			b.Version = 1
		}
		var prefix netip.Prefix
		var hasIP bool
		if rawCIDR := strings.TrimSpace(b.IPCIDR); rawCIDR != "" {
			p, err := ParseIPCIDR(rawCIDR)
			if err != nil {
				return fmt.Errorf("persisted ban %q has invalid ip_cidr in %q: %w", id, s.path, err)
			}
			b.IPCIDR = p.String()
			prefix = p
			hasIP = true
		}
		if b.Identity == "" && !hasIP {
			return fmt.Errorf("persisted ban %q has neither identity nor ip_cidr in %q", id, s.path)
		}
		if b.ExpiresAt != nil {
			t := b.ExpiresAt.UTC()
			b.ExpiresAt = &t
		}
		bans[id] = banRecord{ban: b, prefix: prefix, hasIP: hasIP}
	}

	entries := make(map[string]AllowlistEntry, len(snap.Allowlist.Entries))
	for _, e := range snap.Allowlist.Entries {
		identity := strings.TrimSpace(e.Identity)
		if identity == "" {
			return fmt.Errorf("persisted allowlist entry has empty identity in %q", s.path)
		}
		e.Identity = identity
		e.Note = strings.TrimSpace(e.Note)
		e.CreatedBy = strings.TrimSpace(e.CreatedBy)
		if e.Version <= 0 {
			e.Version = 1
		}
		key := strings.ToLower(identity)
		if _, dup := entries[key]; dup {
			return fmt.Errorf("duplicate persisted allowlist identity %q in %q", identity, s.path)
		}
		entries[key] = e
	}

	version := snap.Allowlist.Version
	if version <= 0 {
		version = 1
	}
	updatedAt := snap.Allowlist.UpdatedAt
	if updatedAt.IsZero() {
		updatedAt = s.now()
	}

	s.bans = bans
	s.allowlistMode = mode
	s.allowlistVersion = version
	s.allowlistUpdated = updatedAt.UTC()
	s.allowlistEntries = entries
	return nil
}

func (s *LocalStore) persistLocked(
	bans map[string]banRecord,
	mode AllowlistMode,
	allowlistVersion int64,
	allowlistUpdated time.Time,
	entries map[string]AllowlistEntry,
) error {
	if s.path == "" {
		return nil
	}

	banList := make([]Ban, 0, len(bans))
	for _, rec := range bans {
		banList = append(banList, cloneBan(rec.ban))
	}
	sort.Slice(banList, func(i, j int) bool {
		if !banList[i].CreatedAt.Equal(banList[j].CreatedAt) {
			return banList[i].CreatedAt.Before(banList[j].CreatedAt)
		}
		return banList[i].ID < banList[j].ID
	})

	snap := persistedSnapshot{
		SchemaVersion: snapshotSchemaVersion,
		Bans:          banList,
		Allowlist: persistedAllowlist{
			Mode:      mode,
			Version:   allowlistVersion,
			UpdatedAt: allowlistUpdated.UTC(),
			Entries:   sortedAllowlistEntries(entries),
		},
	}

	payload, err := json.MarshalIndent(snap, "", "  ")
	if err != nil {
		return fmt.Errorf("encode policy snapshot: %w", err)
	}
	payload = append(payload, '\n')

	dir := filepath.Dir(s.path)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return fmt.Errorf("create policy directory %q: %w", dir, err)
	}

	tmp, err := os.CreateTemp(dir, ".policy-*.tmp")
	if err != nil {
		return fmt.Errorf("create temp policy file: %w", err)
	}
	tmpName := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpName)
		}
	}()

	if _, err := tmp.Write(payload); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("write temp policy file: %w", err)
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("sync temp policy file: %w", err)
	}
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("close temp policy file: %w", err)
	}
	if err := os.Rename(tmpName, s.path); err != nil {
		return fmt.Errorf("rename temp policy file to %q: %w", s.path, err)
	}
	cleanup = false
	return nil
}

func validateIdentityOptional(identity string) error {
	if utf8.RuneCountInString(identity) > MaxIdentityLength {
		return fmt.Errorf("%w: identity exceeds maximum length", ErrInvalidInput)
	}
	return nil
}

func isExpired(expiresAt *time.Time, now time.Time) bool {
	if expiresAt == nil {
		return false
	}
	return !now.Before(*expiresAt)
}

func generateBanID() (string, error) {
	buf := make([]byte, banIDBytes)
	if _, err := rand.Read(buf); err != nil {
		return "", err
	}
	return "ban_" + hex.EncodeToString(buf), nil
}

func cloneBan(b Ban) Ban {
	out := b
	if b.ExpiresAt != nil {
		t := b.ExpiresAt.UTC()
		out.ExpiresAt = &t
	}
	return out
}

func cloneBanMap(src map[string]banRecord) map[string]banRecord {
	dst := make(map[string]banRecord, len(src))
	for k, v := range src {
		dst[k] = banRecord{
			ban:    cloneBan(v.ban),
			prefix: v.prefix,
			hasIP:  v.hasIP,
		}
	}
	return dst
}

func cloneAllowlistMap(src map[string]AllowlistEntry) map[string]AllowlistEntry {
	dst := make(map[string]AllowlistEntry, len(src))
	for k, v := range src {
		dst[k] = v
	}
	return dst
}

func sortedAllowlistEntries(entries map[string]AllowlistEntry) []AllowlistEntry {
	out := make([]AllowlistEntry, 0, len(entries))
	for _, e := range entries {
		out = append(out, e)
	}
	sort.Slice(out, func(i, j int) bool {
		li := strings.ToLower(out[i].Identity)
		lj := strings.ToLower(out[j].Identity)
		if li != lj {
			return li < lj
		}
		return out[i].Identity < out[j].Identity
	})
	return out
}
