package rbac

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/mumbo-org/mumbo/server/internal/acl"
)

const snapshotSchemaVersion = 1

// defaultPermissionAdditions lists permissions added after the first release, in
// order. A snapshot records how many it has seen, so that existing servers
// receive each new system-role default once and later admin changes persist.
var defaultPermissionAdditions = []acl.Permission{
	acl.PermCreateInvite,
	acl.PermManageMessages,
}

// CreateRoleInput creates a new custom server-level role.
type CreateRoleInput struct {
	ID          string
	Name        string
	Description string
	Rank        int
	Allow       []acl.Permission
	Deny        []acl.Permission
}

// UpdateRoleInput updates an existing server-level role.
// ExpectedVersion > 0 enforces optimistic concurrency control.
type UpdateRoleInput struct {
	Name            *string
	Description     *string
	Rank            *int
	Allow           *[]acl.Permission
	Deny            *[]acl.Permission
	ExpectedVersion int64
}

// PutChannelOverridesInput replaces the per-channel role overrides for one channel.
// ExpectedVersion > 0 enforces optimistic concurrency control.
type PutChannelOverridesInput struct {
	ChannelID       string
	InheritParent   bool
	Overrides       []ChannelRoleOverride
	ExpectedVersion int64
}

// Store defines the pluggable persistence contract for hierarchical RBAC roles
// and per-channel role overrides.
type Store interface {
	ListRoles(ctx context.Context) ([]Role, error)
	RolesMap(ctx context.Context) (map[string]Role, error)
	GetRole(ctx context.Context, roleID string) (Role, error)
	CreateRole(ctx context.Context, input CreateRoleInput) (Role, error)
	UpdateRole(ctx context.Context, roleID string, input UpdateRoleInput) (Role, error)
	DeleteRole(ctx context.Context, roleID string, expectedVersion int64) error

	GetChannelOverrides(ctx context.Context, channelID string) (ChannelRoleOverrides, bool, error)
	ListChannelOverrides(ctx context.Context) (map[string]ChannelRoleOverrides, error)
	PutChannelOverrides(ctx context.Context, input PutChannelOverridesInput) (ChannelRoleOverrides, error)
	DeleteChannelOverrides(ctx context.Context, channelID string) error
}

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
	SchemaVersion    int                    `json:"schema_version"`
	Roles            []Role                 `json:"roles"`
	ChannelOverrides []ChannelRoleOverrides `json:"channel_overrides"`
	// PermissionDefaults counts the applied defaultPermissionAdditions.
	PermissionDefaults int `json:"permission_defaults"`
}

// LocalStore is a thread-safe pure-Go Store supporting in-memory mode and
// atomic JSON file persistence (temp file -> chmod 0600 -> fsync -> rename).
type LocalStore struct {
	mu               sync.RWMutex
	path             string
	now              func() time.Time
	roles            map[string]Role
	channelOverrides map[string]ChannelRoleOverrides
}

// NewMemoryStore creates an in-memory LocalStore pre-seeded with the 5 built-in system roles.
func NewMemoryStore(opts ...StoreOption) *LocalStore {
	s := &LocalStore{
		now:              func() time.Time { return time.Now().UTC() },
		roles:            make(map[string]Role),
		channelOverrides: make(map[string]ChannelRoleOverrides),
	}
	for _, opt := range opts {
		if opt != nil {
			opt(s)
		}
	}
	s.seedSystemRolesLocked()
	return s
}

// NewFileStore creates a LocalStore backed by an atomic JSON file at path.
func NewFileStore(path string, opts ...StoreOption) (*LocalStore, error) {
	cleaned := strings.TrimSpace(path)
	if cleaned == "" {
		return nil, errors.New("rbac file path must not be empty")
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

func (s *LocalStore) seedSystemRolesLocked() {
	for _, role := range DefaultSystemRoles(s.now()) {
		if _, exists := s.roles[role.ID]; !exists {
			s.roles[role.ID] = cloneRole(role)
		}
	}
}

// ListRoles returns all roles sorted by (rank DESC, id ASC).
func (s *LocalStore) ListRoles(_ context.Context) ([]Role, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()

	out := make([]Role, 0, len(s.roles))
	for _, r := range s.roles {
		out = append(out, cloneRole(r))
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Rank != out[j].Rank {
			return out[i].Rank > out[j].Rank
		}
		return out[i].ID < out[j].ID
	})
	return out, nil
}

// RolesMap returns a snapshot map of all roles keyed by role ID.
func (s *LocalStore) RolesMap(_ context.Context) (map[string]Role, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()

	out := make(map[string]Role, len(s.roles))
	for k, v := range s.roles {
		out[k] = cloneRole(v)
	}
	return out, nil
}

// GetRole retrieves a single role by ID.
func (s *LocalStore) GetRole(_ context.Context, roleID string) (Role, error) {
	id, err := ValidateRoleID(roleID)
	if err != nil {
		return Role{}, err
	}
	s.mu.RLock()
	defer s.mu.RUnlock()

	r, ok := s.roles[id]
	if !ok {
		return Role{}, fmt.Errorf("%w: role %q", ErrNotFound, id)
	}
	return cloneRole(r), nil
}

// CreateRole creates a new custom server-level role.
func (s *LocalStore) CreateRole(_ context.Context, input CreateRoleInput) (Role, error) {
	id, err := ValidateRoleID(input.ID)
	if err != nil {
		return Role{}, err
	}
	if IsSystemRoleID(id) {
		return Role{}, fmt.Errorf("%w: role %q is a reserved system role", ErrAlreadyExists, id)
	}
	name := strings.TrimSpace(input.Name)
	if name == "" {
		return Role{}, fmt.Errorf("%w: role name is required", ErrInvalidInput)
	}
	if utf8.RuneCountInString(name) > MaxRoleNameLength {
		return Role{}, fmt.Errorf("%w: role name exceeds %d characters", ErrInvalidInput, MaxRoleNameLength)
	}
	desc := strings.TrimSpace(input.Description)
	if utf8.RuneCountInString(desc) > MaxRoleDescriptionLength {
		return Role{}, fmt.Errorf("%w: role description exceeds %d characters", ErrInvalidInput, MaxRoleDescriptionLength)
	}
	if input.Rank < MinCustomRank || input.Rank > MaxCustomRank {
		return Role{}, fmt.Errorf("%w: custom role rank must be between %d and %d", ErrInvalidInput, MinCustomRank, MaxCustomRank)
	}
	allow, err := NormalizePermissions(input.Allow)
	if err != nil {
		return Role{}, err
	}
	deny, err := NormalizePermissions(input.Deny)
	if err != nil {
		return Role{}, err
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	if _, exists := s.roles[id]; exists {
		return Role{}, fmt.Errorf("%w: role %q", ErrAlreadyExists, id)
	}

	now := s.now()
	role := Role{
		ID:          id,
		Name:        name,
		Description: desc,
		Rank:        input.Rank,
		IsSystem:    false,
		Allow:       allow,
		Deny:        deny,
		Version:     1,
		CreatedAt:   now,
		UpdatedAt:   now,
	}

	nextRoles := cloneRolesMap(s.roles)
	nextRoles[id] = cloneRole(role)
	if err := s.persistLocked(nextRoles, s.channelOverrides); err != nil {
		return Role{}, err
	}
	s.roles = nextRoles
	return cloneRole(role), nil
}

// UpdateRole updates an existing role with optimistic concurrency control.
func (s *LocalStore) UpdateRole(_ context.Context, roleID string, input UpdateRoleInput) (Role, error) {
	id, err := ValidateRoleID(roleID)
	if err != nil {
		return Role{}, err
	}
	if input.ExpectedVersion < 0 {
		return Role{}, fmt.Errorf("%w: expected version must be non-negative", ErrInvalidInput)
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	existing, ok := s.roles[id]
	if !ok {
		return Role{}, fmt.Errorf("%w: role %q", ErrNotFound, id)
	}
	if input.ExpectedVersion > 0 && existing.Version != input.ExpectedVersion {
		return Role{}, fmt.Errorf("%w: expected version %d, current version %d", ErrConflict, input.ExpectedVersion, existing.Version)
	}

	updated := cloneRole(existing)
	if input.Name != nil {
		name := strings.TrimSpace(*input.Name)
		if name == "" {
			return Role{}, fmt.Errorf("%w: role name cannot be empty", ErrInvalidInput)
		}
		if utf8.RuneCountInString(name) > MaxRoleNameLength {
			return Role{}, fmt.Errorf("%w: role name exceeds %d characters", ErrInvalidInput, MaxRoleNameLength)
		}
		updated.Name = name
	}
	if input.Description != nil {
		desc := strings.TrimSpace(*input.Description)
		if utf8.RuneCountInString(desc) > MaxRoleDescriptionLength {
			return Role{}, fmt.Errorf("%w: role description exceeds %d characters", ErrInvalidInput, MaxRoleDescriptionLength)
		}
		updated.Description = desc
	}
	if input.Rank != nil {
		if existing.IsSystem {
			return Role{}, fmt.Errorf("%w: built-in system role rank cannot be modified", ErrInvalidInput)
		}
		if *input.Rank < MinCustomRank || *input.Rank > MaxCustomRank {
			return Role{}, fmt.Errorf("%w: custom role rank must be between %d and %d", ErrInvalidInput, MinCustomRank, MaxCustomRank)
		}
		updated.Rank = *input.Rank
	}
	if input.Allow != nil {
		allow, err := NormalizePermissions(*input.Allow)
		if err != nil {
			return Role{}, err
		}
		updated.Allow = allow
	}
	if input.Deny != nil {
		deny, err := NormalizePermissions(*input.Deny)
		if err != nil {
			return Role{}, err
		}
		// Anti-lockout: owner/admin cannot have write_acl denied.
		if id == RoleOwner || id == RoleAdmin {
			for _, p := range deny {
				if p == acl.PermWriteACL {
					return Role{}, fmt.Errorf("%w: cannot deny write_acl on system role %q", ErrInvalidInput, id)
				}
			}
		}
		updated.Deny = deny
	}

	updated.Version = existing.Version + 1
	updated.UpdatedAt = s.now()

	nextRoles := cloneRolesMap(s.roles)
	nextRoles[id] = cloneRole(updated)
	if err := s.persistLocked(nextRoles, s.channelOverrides); err != nil {
		return Role{}, err
	}
	s.roles = nextRoles
	return cloneRole(updated), nil
}

// DeleteRole removes a custom role and prunes any channel overrides referencing it.
func (s *LocalStore) DeleteRole(_ context.Context, roleID string, expectedVersion int64) error {
	id, err := ValidateRoleID(roleID)
	if err != nil {
		return err
	}
	if expectedVersion < 0 {
		return fmt.Errorf("%w: expected version must be non-negative", ErrInvalidInput)
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	existing, ok := s.roles[id]
	if !ok {
		return fmt.Errorf("%w: role %q", ErrNotFound, id)
	}
	if existing.IsSystem {
		return fmt.Errorf("%w: %q", ErrSystemRoleProtected, id)
	}
	if expectedVersion > 0 && existing.Version != expectedVersion {
		return fmt.Errorf("%w: expected version %d, current version %d", ErrConflict, expectedVersion, existing.Version)
	}

	nextRoles := cloneRolesMap(s.roles)
	delete(nextRoles, id)

	nextOverrides := cloneOverridesMap(s.channelOverrides)
	for chID, cfg := range nextOverrides {
		filtered := make([]ChannelRoleOverride, 0, len(cfg.Overrides))
		changed := false
		for _, ov := range cfg.Overrides {
			if ov.RoleID == id {
				changed = true
				continue
			}
			filtered = append(filtered, ov)
		}
		if changed {
			cfg.Overrides = filtered
			cfg.Version++
			cfg.UpdatedAt = s.now()
			nextOverrides[chID] = cfg
		}
	}

	if err := s.persistLocked(nextRoles, nextOverrides); err != nil {
		return err
	}
	s.roles = nextRoles
	s.channelOverrides = nextOverrides
	return nil
}

// GetChannelOverrides returns the stored role overrides for channelID, or default if unset.
func (s *LocalStore) GetChannelOverrides(_ context.Context, channelID string) (ChannelRoleOverrides, bool, error) {
	id := strings.TrimSpace(channelID)
	if id == "" {
		return ChannelRoleOverrides{}, false, fmt.Errorf("%w: channel_id is required", ErrInvalidInput)
	}
	s.mu.RLock()
	defer s.mu.RUnlock()

	if cfg, ok := s.channelOverrides[id]; ok {
		return cloneChannelOverrides(cfg), true, nil
	}
	return DefaultChannelRoleOverrides(id), false, nil
}

// ListChannelOverrides returns a snapshot map of all explicitly configured channel role overrides.
func (s *LocalStore) ListChannelOverrides(_ context.Context) (map[string]ChannelRoleOverrides, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return cloneOverridesMap(s.channelOverrides), nil
}

// PutChannelOverrides validates and atomically replaces the role overrides for a channel.
func (s *LocalStore) PutChannelOverrides(_ context.Context, input PutChannelOverridesInput) (ChannelRoleOverrides, error) {
	chID := strings.TrimSpace(input.ChannelID)
	if chID == "" {
		return ChannelRoleOverrides{}, fmt.Errorf("%w: channel_id is required", ErrInvalidInput)
	}
	if input.ExpectedVersion < 0 {
		return ChannelRoleOverrides{}, fmt.Errorf("%w: expected version must be non-negative", ErrInvalidInput)
	}
	overrides, err := NormalizeAndValidateOverrides(input.Overrides)
	if err != nil {
		return ChannelRoleOverrides{}, err
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	for _, ov := range overrides {
		if _, exists := s.roles[ov.RoleID]; !exists {
			return ChannelRoleOverrides{}, fmt.Errorf("%w: unknown role_id %q", ErrInvalidInput, ov.RoleID)
		}
	}

	existing, exists := s.channelOverrides[chID]
	if input.ExpectedVersion > 0 {
		if !exists || existing.Version != input.ExpectedVersion {
			return ChannelRoleOverrides{}, fmt.Errorf("%w: expected version %d, current version %d", ErrConflict, input.ExpectedVersion, existing.Version)
		}
	}

	nextVersion := int64(1)
	if exists && existing.Version > 0 {
		nextVersion = existing.Version + 1
	}

	entry := ChannelRoleOverrides{
		ChannelID:     chID,
		InheritParent: input.InheritParent,
		Overrides:     overrides,
		Version:       nextVersion,
		UpdatedAt:     s.now(),
	}

	nextOverrides := cloneOverridesMap(s.channelOverrides)
	nextOverrides[chID] = cloneChannelOverrides(entry)
	if err := s.persistLocked(s.roles, nextOverrides); err != nil {
		return ChannelRoleOverrides{}, err
	}
	s.channelOverrides = nextOverrides
	return cloneChannelOverrides(entry), nil
}

// DeleteChannelOverrides removes any stored role overrides for channelID (idempotent).
func (s *LocalStore) DeleteChannelOverrides(_ context.Context, channelID string) error {
	chID := strings.TrimSpace(channelID)
	if chID == "" {
		return nil
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	if _, exists := s.channelOverrides[chID]; !exists {
		return nil
	}
	nextOverrides := cloneOverridesMap(s.channelOverrides)
	delete(nextOverrides, chID)
	if err := s.persistLocked(s.roles, nextOverrides); err != nil {
		return err
	}
	s.channelOverrides = nextOverrides
	return nil
}

func (s *LocalStore) loadFromDisk() error {
	data, err := os.ReadFile(s.path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return fmt.Errorf("read rbac file %q: %w", s.path, err)
	}

	var snap persistedSnapshot
	if err := json.Unmarshal(data, &snap); err != nil {
		return fmt.Errorf("decode rbac file %q: %w", s.path, err)
	}
	if snap.SchemaVersion != 0 && snap.SchemaVersion != snapshotSchemaVersion {
		return fmt.Errorf("unsupported rbac schema_version %d in %q", snap.SchemaVersion, s.path)
	}

	loadedRoles := make(map[string]Role, len(snap.Roles))
	for _, r := range snap.Roles {
		id, err := ValidateRoleID(r.ID)
		if err != nil {
			return fmt.Errorf("persisted rbac role invalid in %q: %w", s.path, err)
		}
		allow, err := NormalizePermissions(r.Allow)
		if err != nil {
			return fmt.Errorf("persisted rbac role %q allow invalid: %w", id, err)
		}
		deny, err := NormalizePermissions(r.Deny)
		if err != nil {
			return fmt.Errorf("persisted rbac role %q deny invalid: %w", id, err)
		}
		version := r.Version
		if version <= 0 {
			version = 1
		}
		createdAt := r.CreatedAt.UTC()
		if createdAt.IsZero() {
			createdAt = s.now()
		}
		updatedAt := r.UpdatedAt.UTC()
		if updatedAt.IsZero() {
			updatedAt = createdAt
		}
		loadedRoles[id] = Role{
			ID:          id,
			Name:        strings.TrimSpace(r.Name),
			Description: strings.TrimSpace(r.Description),
			Rank:        r.Rank,
			IsSystem:    IsSystemRoleID(id),
			Allow:       allow,
			Deny:        deny,
			Version:     version,
			CreatedAt:   createdAt,
			UpdatedAt:   updatedAt,
		}
	}

	applyDefaultPermissionAdditions(loadedRoles, snap.PermissionDefaults, s.now())

	loadedOverrides := make(map[string]ChannelRoleOverrides, len(snap.ChannelOverrides))
	for _, cfg := range snap.ChannelOverrides {
		chID := strings.TrimSpace(cfg.ChannelID)
		if chID == "" {
			return fmt.Errorf("persisted rbac channel override has empty channel_id in %q", s.path)
		}
		ovs, err := NormalizeAndValidateOverrides(cfg.Overrides)
		if err != nil {
			return fmt.Errorf("persisted rbac channel override %q invalid: %w", chID, err)
		}
		version := cfg.Version
		if version <= 0 {
			version = 1
		}
		updatedAt := cfg.UpdatedAt.UTC()
		if updatedAt.IsZero() {
			updatedAt = s.now()
		}
		loadedOverrides[chID] = ChannelRoleOverrides{
			ChannelID:     chID,
			InheritParent: cfg.InheritParent,
			Overrides:     ovs,
			Version:       version,
			UpdatedAt:     updatedAt,
		}
	}

	s.roles = loadedRoles
	s.seedSystemRolesLocked()
	s.channelOverrides = loadedOverrides
	return nil
}

func applyDefaultPermissionAdditions(roles map[string]Role, applied int, now time.Time) {
	if applied < 0 || applied >= len(defaultPermissionAdditions) {
		return
	}
	for _, def := range DefaultSystemRoles(now) {
		role, ok := roles[def.ID]
		if !ok {
			continue
		}
		for _, p := range defaultPermissionAdditions[applied:] {
			if slices.Contains(def.Allow, p) && !slices.Contains(role.Allow, p) && !slices.Contains(role.Deny, p) {
				role.Allow = append(role.Allow, p)
			}
		}
		roles[def.ID] = role
	}
}

func (s *LocalStore) persistLocked(roles map[string]Role, overrides map[string]ChannelRoleOverrides) error {
	if s.path == "" {
		return nil
	}

	roleList := make([]Role, 0, len(roles))
	for _, r := range roles {
		roleList = append(roleList, cloneRole(r))
	}
	sort.Slice(roleList, func(i, j int) bool {
		if roleList[i].Rank != roleList[j].Rank {
			return roleList[i].Rank > roleList[j].Rank
		}
		return roleList[i].ID < roleList[j].ID
	})

	overrideList := make([]ChannelRoleOverrides, 0, len(overrides))
	for _, cfg := range overrides {
		overrideList = append(overrideList, cloneChannelOverrides(cfg))
	}
	sort.Slice(overrideList, func(i, j int) bool {
		return overrideList[i].ChannelID < overrideList[j].ChannelID
	})

	snap := persistedSnapshot{
		SchemaVersion:      snapshotSchemaVersion,
		Roles:              roleList,
		ChannelOverrides:   overrideList,
		PermissionDefaults: len(defaultPermissionAdditions),
	}
	payload, err := json.MarshalIndent(snap, "", "  ")
	if err != nil {
		return fmt.Errorf("encode rbac snapshot: %w", err)
	}
	payload = append(payload, '\n')

	dir := filepath.Dir(s.path)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return fmt.Errorf("create rbac directory %q: %w", dir, err)
	}

	tmp, err := os.CreateTemp(dir, ".rbac-*.tmp")
	if err != nil {
		return fmt.Errorf("create temp rbac file: %w", err)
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
		return fmt.Errorf("chmod temp rbac file: %w", err)
	}
	if _, err := tmp.Write(payload); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("write temp rbac file: %w", err)
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("sync temp rbac file: %w", err)
	}
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("close temp rbac file: %w", err)
	}
	if err := os.Rename(tmpName, s.path); err != nil {
		return fmt.Errorf("rename temp rbac file to %q: %w", s.path, err)
	}
	cleanup = false
	return nil
}

func cloneRolesMap(in map[string]Role) map[string]Role {
	out := make(map[string]Role, len(in))
	for k, v := range in {
		out[k] = cloneRole(v)
	}
	return out
}

func cloneOverridesMap(in map[string]ChannelRoleOverrides) map[string]ChannelRoleOverrides {
	out := make(map[string]ChannelRoleOverrides, len(in))
	for k, v := range in {
		out[k] = cloneChannelOverrides(v)
	}
	return out
}
