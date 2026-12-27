package users

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/mumbo-org/mumbo/server/internal/rbac"
)

const snapshotSchemaVersion = 1

// StoreOption configures a LocalStore.
type StoreOption func(*LocalStore)

// WithClock overrides the clock used for timestamps.
func WithClock(now func() time.Time) StoreOption {
	return func(s *LocalStore) {
		if now != nil {
			s.now = func() time.Time { return now().UTC() }
		}
	}
}

type persistedSnapshot struct {
	SchemaVersion int    `json:"schema_version"`
	Users         []User `json:"users"`
}

// LocalStore is a thread-safe pure-Go Store supporting in-memory mode and
// atomic JSON file persistence (temp file -> chmod 0600 -> fsync -> rename).
type LocalStore struct {
	mu      sync.RWMutex
	path    string
	now     func() time.Time
	entries map[string]User
	byIdent map[string]string // lower(identity) -> user ID
}

// NewMemoryStore creates an in-memory LocalStore with no disk persistence.
func NewMemoryStore(opts ...StoreOption) *LocalStore {
	s := &LocalStore{
		now:     func() time.Time { return time.Now().UTC() },
		entries: make(map[string]User),
		byIdent: make(map[string]string),
	}
	for _, opt := range opts {
		if opt != nil {
			opt(s)
		}
	}
	return s
}

// NewFileStore creates a LocalStore backed by an atomic JSON file at path.
func NewFileStore(path string, opts ...StoreOption) (*LocalStore, error) {
	cleaned := strings.TrimSpace(path)
	if cleaned == "" {
		return nil, errors.New("users file path must not be empty")
	}
	s := NewMemoryStore(opts...)
	s.path = cleaned
	if err := s.loadFromDisk(); err != nil {
		return nil, err
	}
	return s, nil
}

// Path returns the configured persistence file path, or empty in memory mode.
func (s *LocalStore) Path() string {
	return s.path
}

// Get retrieves a registered user by userID.
func (s *LocalStore) Get(_ context.Context, userID string) (User, error) {
	id := strings.TrimSpace(userID)
	if id == "" {
		return User{}, fmt.Errorf("%w: user id is required", ErrInvalidInput)
	}
	s.mu.RLock()
	defer s.mu.RUnlock()

	u, ok := s.entries[id]
	if !ok {
		return User{}, fmt.Errorf("%w: user %q", ErrNotFound, id)
	}
	return cloneUser(u), nil
}

// GetByIdentity retrieves a registered user by case-insensitive identity.
func (s *LocalStore) GetByIdentity(_ context.Context, identity string) (User, error) {
	norm := strings.ToLower(strings.TrimSpace(identity))
	if norm == "" {
		return User{}, fmt.Errorf("%w: identity is required", ErrInvalidInput)
	}
	s.mu.RLock()
	defer s.mu.RUnlock()

	id, ok := s.byIdent[norm]
	if !ok {
		return User{}, fmt.Errorf("%w: identity %q", ErrNotFound, identity)
	}
	return cloneUser(s.entries[id]), nil
}

// List returns registered users matching q, sorted deterministically by (identity ASC, id ASC).
func (s *LocalStore) List(_ context.Context, q ListQuery) (ListResult, error) {
	if q.Status != "" && !q.Status.Valid() {
		return ListResult{}, fmt.Errorf("%w: invalid status %q", ErrInvalidInput, q.Status)
	}
	if q.Offset < 0 {
		return ListResult{}, fmt.Errorf("%w: offset must be non-negative", ErrInvalidInput)
	}
	limit := q.Limit
	if limit <= 0 {
		limit = DefaultListLimit
	}
	if limit > MaxListLimit {
		limit = MaxListLimit
	}

	search := strings.ToLower(strings.TrimSpace(q.Search))
	roleFilter := rbac.NormalizeRoleID(q.Role)

	s.mu.RLock()
	defer s.mu.RUnlock()

	matched := make([]User, 0, len(s.entries))
	for _, u := range s.entries {
		if q.Status != "" && u.Status != q.Status {
			continue
		}
		if roleFilter != "" {
			hasRole := false
			for _, r := range u.Roles {
				if r == roleFilter {
					hasRole = true
					break
				}
			}
			if !hasRole {
				continue
			}
		}
		if search != "" {
			inID := strings.Contains(strings.ToLower(u.ID), search)
			inIdent := strings.Contains(strings.ToLower(u.Identity), search)
			inName := strings.Contains(strings.ToLower(u.DisplayName), search)
			if !inID && !inIdent && !inName {
				continue
			}
		}
		matched = append(matched, cloneUser(u))
	}

	sort.Slice(matched, func(i, j int) bool {
		li, lj := strings.ToLower(matched[i].Identity), strings.ToLower(matched[j].Identity)
		if li != lj {
			return li < lj
		}
		return matched[i].ID < matched[j].ID
	})

	total := len(matched)
	if q.Offset >= total {
		return ListResult{Users: []User{}, Total: total}, nil
	}
	end := min(q.Offset+limit, total)
	return ListResult{
		Users: matched[q.Offset:end],
		Total: total,
	}, nil
}

// Create registers a new user with a unique identity.
func (s *LocalStore) Create(_ context.Context, input CreateInput) (User, error) {
	identity := strings.TrimSpace(input.Identity)
	if identity == "" {
		return User{}, fmt.Errorf("%w: identity is required", ErrInvalidInput)
	}
	if utf8.RuneCountInString(identity) > MaxIdentityLength {
		return User{}, fmt.Errorf("%w: identity exceeds %d characters", ErrInvalidInput, MaxIdentityLength)
	}
	displayName := strings.TrimSpace(input.DisplayName)
	if displayName == "" {
		displayName = identity
	}
	if utf8.RuneCountInString(displayName) > MaxDisplayNameLength {
		return User{}, fmt.Errorf("%w: display_name exceeds %d characters", ErrInvalidInput, MaxDisplayNameLength)
	}

	var id string
	if strings.TrimSpace(input.ID) != "" {
		validated, err := validateUserID(input.ID)
		if err != nil {
			return User{}, err
		}
		id = validated
	} else {
		gen, err := generateUserID()
		if err != nil {
			return User{}, fmt.Errorf("generate user id: %w", err)
		}
		id = gen
	}

	roles := input.Roles
	if len(roles) == 0 {
		roles = []string{rbac.RoleMember}
	}
	normRoles, err := NormalizeRoles(roles)
	if err != nil {
		return User{}, err
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	if _, exists := s.entries[id]; exists {
		return User{}, fmt.Errorf("%w: user id %q", ErrAlreadyExists, id)
	}
	identKey := strings.ToLower(identity)
	if _, exists := s.byIdent[identKey]; exists {
		return User{}, fmt.Errorf("%w: identity %q", ErrAlreadyExists, identity)
	}

	now := s.now()
	u := User{
		ID:          id,
		Identity:    identity,
		DisplayName: displayName,
		Roles:       normRoles,
		Status:      StatusActive,
		Version:     1,
		CreatedAt:   now,
		UpdatedAt:   now,
	}

	next := cloneUsersMap(s.entries)
	next[id] = cloneUser(u)
	if err := s.persistLocked(next); err != nil {
		return User{}, err
	}
	s.entries = next
	s.byIdent[identKey] = id
	return cloneUser(u), nil
}

// Update modifies an existing registered user with optimistic concurrency control.
func (s *LocalStore) Update(_ context.Context, userID string, input UpdateInput) (User, error) {
	id := strings.TrimSpace(userID)
	if id == "" {
		return User{}, fmt.Errorf("%w: user id is required", ErrInvalidInput)
	}
	if input.ExpectedVersion < 0 {
		return User{}, fmt.Errorf("%w: expected version must be non-negative", ErrInvalidInput)
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	existing, ok := s.entries[id]
	if !ok {
		return User{}, fmt.Errorf("%w: user %q", ErrNotFound, id)
	}
	if input.ExpectedVersion > 0 && existing.Version != input.ExpectedVersion {
		return User{}, fmt.Errorf("%w: expected version %d, current version %d", ErrConflict, input.ExpectedVersion, existing.Version)
	}

	updated := cloneUser(existing)
	if input.DisplayName != nil {
		name := strings.TrimSpace(*input.DisplayName)
		if name == "" {
			return User{}, fmt.Errorf("%w: display_name cannot be empty", ErrInvalidInput)
		}
		if utf8.RuneCountInString(name) > MaxDisplayNameLength {
			return User{}, fmt.Errorf("%w: display_name exceeds %d characters", ErrInvalidInput, MaxDisplayNameLength)
		}
		updated.DisplayName = name
	}
	if input.Roles != nil {
		if len(*input.Roles) == 0 {
			return User{}, fmt.Errorf("%w: at least one role is required", ErrInvalidInput)
		}
		normRoles, err := NormalizeRoles(*input.Roles)
		if err != nil {
			return User{}, err
		}
		updated.Roles = normRoles
	}
	if input.Status != nil {
		if !input.Status.Valid() {
			return User{}, fmt.Errorf("%w: invalid status %q", ErrInvalidInput, *input.Status)
		}
		updated.Status = *input.Status
	}

	updated.Version = existing.Version + 1
	updated.UpdatedAt = s.now()

	next := cloneUsersMap(s.entries)
	next[id] = cloneUser(updated)
	if err := s.persistLocked(next); err != nil {
		return User{}, err
	}
	s.entries = next
	return cloneUser(updated), nil
}

// Delete removes a registered user atomically with optimistic concurrency control
// and returns the deleted user snapshot.
func (s *LocalStore) Delete(_ context.Context, userID string, expectedVersion int64) (User, error) {
	id := strings.TrimSpace(userID)
	if id == "" {
		return User{}, fmt.Errorf("%w: user id is required", ErrInvalidInput)
	}
	if expectedVersion < 0 {
		return User{}, fmt.Errorf("%w: expected version must be non-negative", ErrInvalidInput)
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	existing, ok := s.entries[id]
	if !ok {
		return User{}, fmt.Errorf("%w: user %q", ErrNotFound, id)
	}
	if expectedVersion > 0 && existing.Version != expectedVersion {
		return User{}, fmt.Errorf("%w: expected version %d, current version %d", ErrConflict, expectedVersion, existing.Version)
	}

	next := cloneUsersMap(s.entries)
	delete(next, id)
	if err := s.persistLocked(next); err != nil {
		return User{}, err
	}
	s.entries = next
	delete(s.byIdent, strings.ToLower(existing.Identity))
	return cloneUser(existing), nil
}

func (s *LocalStore) loadFromDisk() error {
	data, err := os.ReadFile(s.path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return fmt.Errorf("read users file %q: %w", s.path, err)
	}

	var snap persistedSnapshot
	if err := json.Unmarshal(data, &snap); err != nil {
		return fmt.Errorf("decode users file %q: %w", s.path, err)
	}
	if snap.SchemaVersion != 0 && snap.SchemaVersion != snapshotSchemaVersion {
		return fmt.Errorf("unsupported users schema_version %d in %q", snap.SchemaVersion, s.path)
	}

	entries := make(map[string]User, len(snap.Users))
	byIdent := make(map[string]string, len(snap.Users))
	for _, u := range snap.Users {
		id, err := validateUserID(u.ID)
		if err != nil {
			return fmt.Errorf("persisted user invalid in %q: %w", s.path, err)
		}
		if _, dup := entries[id]; dup {
			return fmt.Errorf("duplicate persisted user id %q in %q", id, s.path)
		}
		ident := strings.TrimSpace(u.Identity)
		if ident == "" {
			return fmt.Errorf("persisted user %q has empty identity in %q", id, s.path)
		}
		identKey := strings.ToLower(ident)
		if _, dup := byIdent[identKey]; dup {
			return fmt.Errorf("duplicate persisted user identity %q in %q", ident, s.path)
		}
		roles, err := NormalizeRoles(u.Roles)
		if err != nil {
			return fmt.Errorf("persisted user %q roles invalid: %w", id, err)
		}
		if len(roles) == 0 {
			roles = []string{rbac.RoleMember}
		}
		status := u.Status
		if status == "" {
			status = StatusActive
		}
		if !status.Valid() {
			return fmt.Errorf("persisted user %q invalid status %q", id, status)
		}
		version := u.Version
		if version <= 0 {
			version = 1
		}
		createdAt := u.CreatedAt.UTC()
		if createdAt.IsZero() {
			createdAt = s.now()
		}
		updatedAt := u.UpdatedAt.UTC()
		if updatedAt.IsZero() {
			updatedAt = createdAt
		}
		displayName := strings.TrimSpace(u.DisplayName)
		if displayName == "" {
			displayName = ident
		}
		entries[id] = User{
			ID:          id,
			Identity:    ident,
			DisplayName: displayName,
			Roles:       roles,
			Status:      status,
			Version:     version,
			CreatedAt:   createdAt,
			UpdatedAt:   updatedAt,
		}
		byIdent[identKey] = id
	}
	s.entries = entries
	s.byIdent = byIdent
	return nil
}

func (s *LocalStore) persistLocked(entries map[string]User) error {
	if s.path == "" {
		return nil
	}
	list := make([]User, 0, len(entries))
	for _, u := range entries {
		list = append(list, cloneUser(u))
	}
	sort.Slice(list, func(i, j int) bool {
		return list[i].ID < list[j].ID
	})

	snap := persistedSnapshot{
		SchemaVersion: snapshotSchemaVersion,
		Users:         list,
	}
	payload, err := json.MarshalIndent(snap, "", "  ")
	if err != nil {
		return fmt.Errorf("encode users snapshot: %w", err)
	}
	payload = append(payload, '\n')

	dir := filepath.Dir(s.path)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return fmt.Errorf("create users directory %q: %w", dir, err)
	}

	tmp, err := os.CreateTemp(dir, ".users-*.tmp")
	if err != nil {
		return fmt.Errorf("create temp users file: %w", err)
	}
	tmpName := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpName)
		}
	}()

	if err := tmp.Chmod(0o600); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("chmod temp users file: %w", err)
	}
	if _, err := tmp.Write(payload); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("write temp users file: %w", err)
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("sync temp users file: %w", err)
	}
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("close temp users file: %w", err)
	}
	if err := os.Rename(tmpName, s.path); err != nil {
		return fmt.Errorf("rename temp users file to %q: %w", s.path, err)
	}
	cleanup = false
	return nil
}

func generateUserID() (string, error) {
	var raw [8]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return "", err
	}
	return "usr_" + hex.EncodeToString(raw[:]), nil
}

func cloneUsersMap(in map[string]User) map[string]User {
	out := make(map[string]User, len(in))
	for k, v := range in {
		out[k] = cloneUser(v)
	}
	return out
}
