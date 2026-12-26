// Package retention provides persisted runtime retention policy storage,
// bounds validation/clamping, and a thread-safe sweep coordinator for messages
// and attachments.
package retention

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

const (
	// MinTTL is the hard lower floor for message and attachment retention TTLs (1h).
	MinTTL = time.Hour
	// DefaultMessageTTL is the default retention TTL for messages (30 days).
	DefaultMessageTTL = 30 * 24 * time.Hour
	// DefaultAttachmentTTL is the default retention TTL for referenced attachments (30 days).
	DefaultAttachmentTTL = 30 * 24 * time.Hour
	// DefaultMaxTTL is the default upper ceiling for retention TTLs (365 days).
	DefaultMaxTTL = 365 * 24 * time.Hour

	snapshotSchemaVersion = 1
)

// ErrInvalidTTL indicates a retention TTL was zero, negative, below MinTTL, or above the configured ceiling.
var ErrInvalidTTL = errors.New("invalid retention ttl")

// Policy represents the effective persisted retention TTL settings for messages and attachments.
type Policy struct {
	MessageRetentionTTL    time.Duration
	AttachmentRetentionTTL time.Duration
	UpdatedAt              time.Time
	UpdatedBy              string
	Source                 string
}

// SweepResult captures aggregate counts from a retention sweep run.
// It strictly excludes message bodies, DM contents, and participant identities.
type SweepResult struct {
	PurgedMessages    int       `json:"purged_messages"`
	PurgedAttachments int       `json:"purged_attachments"`
	FreedBytes        int64     `json:"freed_bytes"`
	SweptAt           time.Time `json:"swept_at"`
}

// Store persists runtime retention policy overrides.
type Store interface {
	// Get returns the persisted policy and found=true, or (Policy{}, false, nil) if unset.
	Get(ctx context.Context) (Policy, bool, error)

	// Update validates and persists new message and attachment retention TTLs.
	Update(ctx context.Context, msgTTL, attTTL time.Duration, updatedBy string) (Policy, error)
}

// ValidateTTL enforces MinTTL <= ttl <= maxTTL (rejecting 0 and negative values).
func ValidateTTL(ttl, maxTTL time.Duration) error {
	if maxTTL < MinTTL {
		maxTTL = DefaultMaxTTL
	}
	if ttl < MinTTL || ttl > maxTTL {
		return fmt.Errorf("%w: must be between %s and %s", ErrInvalidTTL, MinTTL, maxTTL)
	}
	return nil
}

// ClampTTL clamps ttl into [minTTL, maxTTL] and reports whether clamping occurred.
func ClampTTL(ttl, minTTL, maxTTL time.Duration) (time.Duration, bool) {
	if minTTL <= 0 {
		minTTL = MinTTL
	}
	if maxTTL < minTTL {
		maxTTL = DefaultMaxTTL
	}
	if ttl < minTTL {
		return minTTL, true
	}
	if ttl > maxTTL {
		return maxTTL, true
	}
	return ttl, false
}

// StoreOptions configures bounds, clock, and logging for retention stores.
type StoreOptions struct {
	MaxTTL time.Duration
	Now    func() time.Time
	Logger *slog.Logger
}

func (o StoreOptions) normalized() StoreOptions {
	if o.MaxTTL < MinTTL {
		o.MaxTTL = DefaultMaxTTL
	}
	if o.Now == nil {
		o.Now = func() time.Time { return time.Now().UTC() }
	}
	if o.Logger == nil {
		o.Logger = slog.New(slog.NewTextHandler(io.Discard, nil))
	}
	return o
}

type persistedSnapshot struct {
	SchemaVersion              int       `json:"schema_version"`
	MessageRetentionSeconds    int64     `json:"message_retention_seconds"`
	AttachmentRetentionSeconds int64     `json:"attachment_retention_seconds"`
	UpdatedBy                  string    `json:"updated_by,omitempty"`
	UpdatedAt                  time.Time `json:"updated_at"`
}

// MemoryStore is a thread-safe in-memory retention.Store implementation.
// When created via NewJSONFileStore, updates persist atomically with 0600 permissions.
type MemoryStore struct {
	mu       sync.RWMutex
	filePath string
	opts     StoreOptions
	set      bool
	policy   Policy
}

var _ Store = (*MemoryStore)(nil)

// NewMemoryStore constructs an in-memory retention Store.
func NewMemoryStore(opts ...StoreOptions) *MemoryStore {
	var o StoreOptions
	if len(opts) > 0 {
		o = opts[0]
	}
	return &MemoryStore{
		opts: o.normalized(),
	}
}

// NewJSONFileStore constructs a retention Store backed by an atomic 0600 JSON file.
// Loaded TTLs exceeding maxTTL or below MinTTL are clamped with a metadata-only warning.
func NewJSONFileStore(path string, opts ...StoreOptions) (*MemoryStore, error) {
	cleaned := strings.TrimSpace(path)
	if cleaned == "" {
		return nil, errors.New("retention store file path must not be empty")
	}
	s := NewMemoryStore(opts...)
	s.filePath = cleaned
	if err := s.loadLocked(); err != nil {
		return nil, err
	}
	return s, nil
}

// FilePath returns the configured JSON file path (empty for pure memory).
func (s *MemoryStore) FilePath() string {
	return s.filePath
}

func (s *MemoryStore) loadLocked() error {
	data, err := os.ReadFile(s.filePath)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return fmt.Errorf("read retention file %q: %w", s.filePath, err)
	}
	if len(strings.TrimSpace(string(data))) == 0 {
		return nil
	}
	var snap persistedSnapshot
	if err := json.Unmarshal(data, &snap); err != nil {
		return fmt.Errorf("decode retention file %q: %w", s.filePath, err)
	}
	if snap.SchemaVersion != 0 && snap.SchemaVersion != snapshotSchemaVersion {
		return fmt.Errorf("unsupported retention snapshot schema_version %d", snap.SchemaVersion)
	}

	rawMsgTTL := time.Duration(snap.MessageRetentionSeconds) * time.Second
	rawAttTTL := time.Duration(snap.AttachmentRetentionSeconds) * time.Second
	msgTTL, msgClamped := ClampTTL(rawMsgTTL, MinTTL, s.opts.MaxTTL)
	attTTL, attClamped := ClampTTL(rawAttTTL, MinTTL, s.opts.MaxTTL)
	if msgClamped || attClamped {
		s.opts.Logger.Warn("persisted retention policy clamped to configured bounds",
			"message_retention_seconds", int64(msgTTL/time.Second),
			"attachment_retention_seconds", int64(attTTL/time.Second),
			"min_retention_seconds", int64(MinTTL/time.Second),
			"max_retention_seconds", int64(s.opts.MaxTTL/time.Second),
		)
	}

	s.set = true
	s.policy = Policy{
		MessageRetentionTTL:    msgTTL,
		AttachmentRetentionTTL: attTTL,
		UpdatedAt:              snap.UpdatedAt.UTC(),
		UpdatedBy:              strings.TrimSpace(snap.UpdatedBy),
		Source:                 "persisted",
	}
	return nil
}

func (s *MemoryStore) persistLocked(p Policy) error {
	if s.filePath == "" {
		return nil
	}
	snap := persistedSnapshot{
		SchemaVersion:              snapshotSchemaVersion,
		MessageRetentionSeconds:    int64(p.MessageRetentionTTL / time.Second),
		AttachmentRetentionSeconds: int64(p.AttachmentRetentionTTL / time.Second),
		UpdatedBy:                  p.UpdatedBy,
		UpdatedAt:                  p.UpdatedAt.UTC(),
	}
	payload, err := json.MarshalIndent(snap, "", "  ")
	if err != nil {
		return fmt.Errorf("encode retention snapshot: %w", err)
	}
	payload = append(payload, '\n')

	dir := filepath.Dir(s.filePath)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return fmt.Errorf("create retention directory %q: %w", dir, err)
	}

	tmp, err := os.CreateTemp(dir, ".retention-*.tmp")
	if err != nil {
		return fmt.Errorf("create temp retention file: %w", err)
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
		return fmt.Errorf("chmod temp retention file: %w", err)
	}
	if _, err := tmp.Write(payload); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("write temp retention file: %w", err)
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("sync temp retention file: %w", err)
	}
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("close temp retention file: %w", err)
	}
	if err := os.Rename(tmpName, s.filePath); err != nil {
		return fmt.Errorf("rename temp retention file to %q: %w", s.filePath, err)
	}
	cleanup = false
	return nil
}

// Get returns the persisted policy (clamped to current bounds) and whether one was set.
func (s *MemoryStore) Get(ctx context.Context) (Policy, bool, error) {
	if err := ctx.Err(); err != nil {
		return Policy{}, false, err
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	if !s.set {
		return Policy{}, false, nil
	}
	p := s.policy
	p.MessageRetentionTTL, _ = ClampTTL(p.MessageRetentionTTL, MinTTL, s.opts.MaxTTL)
	p.AttachmentRetentionTTL, _ = ClampTTL(p.AttachmentRetentionTTL, MinTTL, s.opts.MaxTTL)
	return p, true, nil
}

// Update validates and persists new retention TTLs atomically.
func (s *MemoryStore) Update(ctx context.Context, msgTTL, attTTL time.Duration, updatedBy string) (Policy, error) {
	if err := ctx.Err(); err != nil {
		return Policy{}, err
	}
	if err := ValidateTTL(msgTTL, s.opts.MaxTTL); err != nil {
		return Policy{}, fmt.Errorf("message_retention_seconds: %w", err)
	}
	if err := ValidateTTL(attTTL, s.opts.MaxTTL); err != nil {
		return Policy{}, fmt.Errorf("attachment_retention_seconds: %w", err)
	}

	next := Policy{
		MessageRetentionTTL:    msgTTL.Truncate(time.Second),
		AttachmentRetentionTTL: attTTL.Truncate(time.Second),
		UpdatedAt:              s.opts.Now().UTC(),
		UpdatedBy:              strings.TrimSpace(updatedBy),
		Source:                 "admin",
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.persistLocked(next); err != nil {
		return Policy{}, err
	}
	s.set = true
	s.policy = next
	return next, nil
}
