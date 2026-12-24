package acl

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
)

const snapshotSchemaVersion = 1

// PutInput replaces the ACL configuration for a single channel.
// ExpectedVersion > 0 enforces optimistic concurrency control.
type PutInput struct {
	ChannelID        string
	InheritParentACL bool
	Rules            []Rule
	ExpectedVersion  int64
}

// Store defines the atomic persistence interface for channel ACLs.
type Store interface {
	Get(ctx context.Context, channelID string) (ChannelACL, bool, error)
	List(ctx context.Context) (map[string]ChannelACL, error)
	Put(ctx context.Context, input PutInput) (ChannelACL, error)
	Delete(ctx context.Context, channelID string) error
}

// StoreOption configures a LocalStore.
type StoreOption func(*LocalStore)

// WithClock overrides the clock used for ACL UpdatedAt timestamps.
func WithClock(now func() time.Time) StoreOption {
	return func(s *LocalStore) {
		if now != nil {
			s.now = func() time.Time { return now().UTC() }
		}
	}
}

type persistedSnapshot struct {
	SchemaVersion int          `json:"schema_version"`
	Channels      []ChannelACL `json:"channels"`
}

// LocalStore is a thread-safe pure-Go Store supporting in-memory mode and
// atomic JSON file persistence (temp file -> fsync -> close -> rename, 0600).
type LocalStore struct {
	mu      sync.RWMutex
	path    string
	now     func() time.Time
	entries map[string]ChannelACL
}

// NewMemoryStore creates an in-memory LocalStore with no disk persistence.
func NewMemoryStore(opts ...StoreOption) *LocalStore {
	s := &LocalStore{
		now:     func() time.Time { return time.Now().UTC() },
		entries: make(map[string]ChannelACL),
	}
	for _, opt := range opts {
		if opt != nil {
			opt(s)
		}
	}
	return s
}

// NewFileStore creates a LocalStore backed by an atomic JSON file at path.
// Existing entries are strictly validated on startup (unknown permission names fail fast).
func NewFileStore(path string, opts ...StoreOption) (*LocalStore, error) {
	cleaned := strings.TrimSpace(path)
	if cleaned == "" {
		return nil, errors.New("acl file path must not be empty")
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

// Get returns the stored ACL for channelID, or (DefaultChannelACL(channelID), false, nil) if unset.
func (s *LocalStore) Get(_ context.Context, channelID string) (ChannelACL, bool, error) {
	id := strings.TrimSpace(channelID)
	if id == "" {
		return ChannelACL{}, false, fmt.Errorf("%w: channel_id is required", ErrInvalidInput)
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	if entry, ok := s.entries[id]; ok {
		return cloneChannelACL(entry), true, nil
	}
	return DefaultChannelACL(id), false, nil
}

// List returns a snapshot map of all explicitly configured channel ACLs.
func (s *LocalStore) List(_ context.Context) (map[string]ChannelACL, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	out := make(map[string]ChannelACL, len(s.entries))
	for k, v := range s.entries {
		out[k] = cloneChannelACL(v)
	}
	return out, nil
}

// Put validates and atomically replaces the ACL for a channel.
func (s *LocalStore) Put(_ context.Context, input PutInput) (ChannelACL, error) {
	id := strings.TrimSpace(input.ChannelID)
	if id == "" {
		return ChannelACL{}, fmt.Errorf("%w: channel_id is required", ErrInvalidInput)
	}
	if input.ExpectedVersion < 0 {
		return ChannelACL{}, fmt.Errorf("%w: expected version must be non-negative", ErrInvalidInput)
	}
	rules, err := NormalizeAndValidateRules(input.Rules)
	if err != nil {
		return ChannelACL{}, err
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	existing, exists := s.entries[id]
	if input.ExpectedVersion > 0 {
		if !exists || existing.Version != input.ExpectedVersion {
			return ChannelACL{}, fmt.Errorf("%w: expected version %d, current version %d", ErrConflict, input.ExpectedVersion, existing.Version)
		}
	}

	nextVersion := int64(1)
	if exists && existing.Version > 0 {
		nextVersion = existing.Version + 1
	}

	entry := ChannelACL{
		ChannelID:        id,
		InheritParentACL: input.InheritParentACL,
		Rules:            rules,
		Version:          nextVersion,
		UpdatedAt:        s.now(),
	}

	next := make(map[string]ChannelACL, len(s.entries)+1)
	for k, v := range s.entries {
		next[k] = cloneChannelACL(v)
	}
	next[id] = cloneChannelACL(entry)

	if err := s.persistLocked(next); err != nil {
		return ChannelACL{}, err
	}
	s.entries = next
	return cloneChannelACL(entry), nil
}

// Delete removes any stored ACL configuration for channelID (idempotent).
func (s *LocalStore) Delete(_ context.Context, channelID string) error {
	id := strings.TrimSpace(channelID)
	if id == "" {
		return nil
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	if _, exists := s.entries[id]; !exists {
		return nil
	}
	next := make(map[string]ChannelACL, len(s.entries))
	for k, v := range s.entries {
		if k == id {
			continue
		}
		next[k] = cloneChannelACL(v)
	}
	if err := s.persistLocked(next); err != nil {
		return err
	}
	s.entries = next
	return nil
}

func (s *LocalStore) loadFromDisk() error {
	data, err := os.ReadFile(s.path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return fmt.Errorf("read acl file %q: %w", s.path, err)
	}

	var snap persistedSnapshot
	if err := json.Unmarshal(data, &snap); err != nil {
		return fmt.Errorf("decode acl file %q: %w", s.path, err)
	}
	if snap.SchemaVersion != 0 && snap.SchemaVersion != snapshotSchemaVersion {
		return fmt.Errorf("unsupported acl schema_version %d in %q", snap.SchemaVersion, s.path)
	}

	entries := make(map[string]ChannelACL, len(snap.Channels))
	for _, chACL := range snap.Channels {
		id := strings.TrimSpace(chACL.ChannelID)
		if id == "" {
			return fmt.Errorf("persisted acl entry has empty channel_id in %q", s.path)
		}
		if _, dup := entries[id]; dup {
			return fmt.Errorf("duplicate persisted acl channel_id %q in %q", id, s.path)
		}
		rules, err := NormalizeAndValidateRules(chACL.Rules)
		if err != nil {
			return fmt.Errorf("persisted acl %q invalid in %q: %w", id, s.path, err)
		}
		version := chACL.Version
		if version <= 0 {
			version = 1
		}
		updatedAt := chACL.UpdatedAt.UTC()
		if updatedAt.IsZero() {
			updatedAt = s.now()
		}
		entries[id] = ChannelACL{
			ChannelID:        id,
			InheritParentACL: chACL.InheritParentACL,
			Rules:            rules,
			Version:          version,
			UpdatedAt:        updatedAt,
		}
	}
	s.entries = entries
	return nil
}

func (s *LocalStore) persistLocked(entries map[string]ChannelACL) error {
	if s.path == "" {
		return nil
	}
	list := make([]ChannelACL, 0, len(entries))
	for _, entry := range entries {
		list = append(list, cloneChannelACL(entry))
	}
	sort.Slice(list, func(i, j int) bool {
		return list[i].ChannelID < list[j].ChannelID
	})

	snap := persistedSnapshot{
		SchemaVersion: snapshotSchemaVersion,
		Channels:      list,
	}
	payload, err := json.MarshalIndent(snap, "", "  ")
	if err != nil {
		return fmt.Errorf("encode acl snapshot: %w", err)
	}
	payload = append(payload, '\n')

	dir := filepath.Dir(s.path)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return fmt.Errorf("create acl directory %q: %w", dir, err)
	}

	tmp, err := os.CreateTemp(dir, ".acl-*.tmp")
	if err != nil {
		return fmt.Errorf("create temp acl file: %w", err)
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
		return fmt.Errorf("chmod temp acl file: %w", err)
	}
	if _, err := tmp.Write(payload); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("write temp acl file: %w", err)
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("sync temp acl file: %w", err)
	}
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("close temp acl file: %w", err)
	}
	if err := os.Rename(tmpName, s.path); err != nil {
		return fmt.Errorf("rename temp acl file to %q: %w", s.path, err)
	}
	cleanup = false
	return nil
}
