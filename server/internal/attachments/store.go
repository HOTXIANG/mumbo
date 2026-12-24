package attachments

import (
	"bytes"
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

// StoreOptions configures TTL and clock behavior for attachment stores.
type StoreOptions struct {
	OrphanTTL    time.Duration
	RetentionTTL time.Duration
	Now          func() time.Time
}

func (o StoreOptions) normalized() StoreOptions {
	if o.OrphanTTL <= 0 {
		o.OrphanTTL = DefaultOrphanTTL
	}
	if o.Now == nil {
		o.Now = func() time.Time { return time.Now().UTC() }
	}
	return o
}

func isExpiredAt(meta Metadata, now time.Time, retentionTTL time.Duration) bool {
	if !meta.Referenced {
		return !meta.ExpiresAt.IsZero() && !now.Before(meta.ExpiresAt)
	}
	if retentionTTL > 0 && !meta.CreatedAt.IsZero() {
		return !now.Before(meta.CreatedAt.Add(retentionTTL))
	}
	return false
}

func validateBindCompatibility(meta Metadata, req BindRequest, now time.Time, retentionTTL time.Duration) error {
	if isExpiredAt(meta, now, retentionTTL) {
		return ErrExpired
	}
	if meta.UploaderIdentity != req.UploaderIdentity {
		return fmt.Errorf("%w: attachment %s belongs to another participant", ErrForbidden, meta.ID)
	}
	if meta.Referenced {
		if meta.Scope != req.Scope || meta.ChannelID != req.ChannelID || meta.RecipientIdentity != req.RecipientIdentity {
			return fmt.Errorf("%w: attachment %s is bound to a different target", ErrAlreadyBound, meta.ID)
		}
		return nil
	}
	// If pre-scoped at upload time, ensure the message matches that scope.
	if meta.Scope != ScopeUnbound {
		if meta.Scope != req.Scope || meta.ChannelID != req.ChannelID || meta.RecipientIdentity != req.RecipientIdentity {
			return fmt.Errorf("%w: attachment %s was uploaded for a different target", ErrAlreadyBound, meta.ID)
		}
	}
	return nil
}

// MemoryStore is an in-memory AttachmentStore suitable for tests and non-persistent runs.
type MemoryStore struct {
	mu      sync.RWMutex
	opts    StoreOptions
	records map[string]memoryRecord
}

type memoryRecord struct {
	meta     Metadata
	original []byte
	thumb    []byte
}

// NewMemoryStore constructs an in-memory AttachmentStore.
func NewMemoryStore(opts ...StoreOptions) *MemoryStore {
	var o StoreOptions
	if len(opts) > 0 {
		o = opts[0]
	}
	return &MemoryStore{
		opts:    o.normalized(),
		records: make(map[string]memoryRecord),
	}
}

func (s *MemoryStore) Put(_ context.Context, meta Metadata, original, thumb []byte) (Metadata, error) {
	if !IsValidID(meta.ID) {
		return Metadata{}, ErrInvalidID
	}
	now := s.opts.Now()
	if meta.CreatedAt.IsZero() {
		meta.CreatedAt = now
	}
	if !meta.Referenced && meta.ExpiresAt.IsZero() {
		meta.ExpiresAt = meta.CreatedAt.Add(s.opts.OrphanTTL)
	}
	origCopy := append([]byte(nil), original...)
	thumbCopy := append([]byte(nil), thumb...)

	s.mu.Lock()
	defer s.mu.Unlock()
	s.records[meta.ID] = memoryRecord{
		meta:     meta,
		original: origCopy,
		thumb:    thumbCopy,
	}
	return meta, nil
}

func (s *MemoryStore) GetMetadata(_ context.Context, id string) (Metadata, error) {
	if !IsValidID(id) {
		return Metadata{}, ErrInvalidID
	}
	now := s.opts.Now()
	s.mu.RLock()
	rec, ok := s.records[id]
	s.mu.RUnlock()
	if !ok {
		return Metadata{}, ErrNotFound
	}
	if isExpiredAt(rec.meta, now, s.opts.RetentionTTL) {
		return Metadata{}, ErrNotFound
	}
	return rec.meta, nil
}

func (s *MemoryStore) Open(_ context.Context, id string, variant Variant) (Metadata, io.ReadCloser, error) {
	if !IsValidID(id) {
		return Metadata{}, nil, ErrInvalidID
	}
	now := s.opts.Now()
	s.mu.RLock()
	rec, ok := s.records[id]
	s.mu.RUnlock()
	if !ok {
		return Metadata{}, nil, ErrNotFound
	}
	if isExpiredAt(rec.meta, now, s.opts.RetentionTTL) {
		return Metadata{}, nil, ErrNotFound
	}
	data := rec.original
	if variant == VariantThumb {
		data = rec.thumb
	}
	return rec.meta, io.NopCloser(bytes.NewReader(data)), nil
}

func (s *MemoryStore) ValidateForMessage(_ context.Context, req BindRequest) error {
	now := s.opts.Now()
	s.mu.RLock()
	defer s.mu.RUnlock()
	for _, id := range req.AttachmentIDs {
		if !IsValidID(id) {
			return ErrInvalidID
		}
		rec, ok := s.records[id]
		if !ok {
			return fmt.Errorf("%w: %s", ErrNotFound, id)
		}
		if err := validateBindCompatibility(rec.meta, req, now, s.opts.RetentionTTL); err != nil {
			return err
		}
	}
	return nil
}

func (s *MemoryStore) BindMessage(_ context.Context, req BindRequest) error {
	now := s.opts.Now()
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, id := range req.AttachmentIDs {
		if !IsValidID(id) {
			return ErrInvalidID
		}
		rec, ok := s.records[id]
		if !ok {
			return fmt.Errorf("%w: %s", ErrNotFound, id)
		}
		if err := validateBindCompatibility(rec.meta, req, now, s.opts.RetentionTTL); err != nil {
			return err
		}
	}
	for _, id := range req.AttachmentIDs {
		rec := s.records[id]
		rec.meta.Referenced = true
		rec.meta.Scope = req.Scope
		rec.meta.ChannelID = req.ChannelID
		rec.meta.RecipientIdentity = req.RecipientIdentity
		if rec.meta.MessageID == "" {
			rec.meta.MessageID = req.MessageID
		}
		rec.meta.ExpiresAt = time.Time{}
		s.records[id] = rec
	}
	return nil
}

func (s *MemoryStore) Delete(_ context.Context, id string) error {
	if !IsValidID(id) {
		return ErrInvalidID
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	delete(s.records, id)
	return nil
}

func (s *MemoryStore) CleanupOrphans(_ context.Context, now time.Time) (int, error) {
	if now.IsZero() {
		now = s.opts.Now()
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	removed := 0
	for id, rec := range s.records {
		if isExpiredAt(rec.meta, now, s.opts.RetentionTTL) {
			delete(s.records, id)
			removed++
		}
	}
	return removed, nil
}

// LocalDiskStore persists sanitized attachments and thumbnails in a local
// directory with strict path-traversal protection and atomic 0600 writes.
type LocalDiskStore struct {
	mu      sync.RWMutex
	rootDir string
	opts    StoreOptions
}

// NewLocalDiskStore initializes a local-disk AttachmentStore rooted at dir.
func NewLocalDiskStore(dir string, opts ...StoreOptions) (*LocalDiskStore, error) {
	cleaned := strings.TrimSpace(dir)
	if cleaned == "" {
		return nil, errors.New("attachment directory must not be empty")
	}
	absDir, err := filepath.Abs(cleaned)
	if err != nil {
		return nil, fmt.Errorf("resolve attachment directory %q: %w", cleaned, err)
	}
	if err := os.MkdirAll(absDir, 0o700); err != nil {
		return nil, fmt.Errorf("create attachment directory %q: %w", absDir, err)
	}
	var o StoreOptions
	if len(opts) > 0 {
		o = opts[0]
	}
	return &LocalDiskStore{
		rootDir: absDir,
		opts:    o.normalized(),
	}, nil
}

// RootDir returns the canonical absolute directory path used by this store.
func (s *LocalDiskStore) RootDir() string {
	return s.rootDir
}

func (s *LocalDiskStore) safePath(id, suffix string) (string, error) {
	if !IsValidID(id) {
		return "", ErrInvalidID
	}
	name := id + suffix
	if strings.ContainsAny(name, `/\`) || strings.Contains(name, "..") {
		return "", ErrPathTraversal
	}
	target := filepath.Join(s.rootDir, name)
	rel, err := filepath.Rel(s.rootDir, target)
	if err != nil || rel == "." || strings.HasPrefix(rel, "..") || filepath.IsAbs(rel) {
		return "", ErrPathTraversal
	}
	return target, nil
}

func (s *LocalDiskStore) Put(_ context.Context, meta Metadata, original, thumb []byte) (Metadata, error) {
	metaPath, err := s.safePath(meta.ID, ".meta.json")
	if err != nil {
		return Metadata{}, err
	}
	origPath, err := s.safePath(meta.ID, ".orig")
	if err != nil {
		return Metadata{}, err
	}
	thumbPath, err := s.safePath(meta.ID, ".thumb")
	if err != nil {
		return Metadata{}, err
	}

	now := s.opts.Now()
	if meta.CreatedAt.IsZero() {
		meta.CreatedAt = now
	}
	if !meta.Referenced && meta.ExpiresAt.IsZero() {
		meta.ExpiresAt = meta.CreatedAt.Add(s.opts.OrphanTTL)
	}

	encodedMeta, err := json.Marshal(meta)
	if err != nil {
		return Metadata{}, fmt.Errorf("marshal attachment metadata: %w", err)
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	if err := atomicWriteFile(origPath, original); err != nil {
		return Metadata{}, err
	}
	if err := atomicWriteFile(thumbPath, thumb); err != nil {
		_ = os.Remove(origPath)
		return Metadata{}, err
	}
	if err := atomicWriteFile(metaPath, encodedMeta); err != nil {
		_ = os.Remove(origPath)
		_ = os.Remove(thumbPath)
		return Metadata{}, err
	}
	return meta, nil
}

func (s *LocalDiskStore) readMetaLocked(id string) (Metadata, error) {
	metaPath, err := s.safePath(id, ".meta.json")
	if err != nil {
		return Metadata{}, err
	}
	raw, err := os.ReadFile(metaPath)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return Metadata{}, ErrNotFound
		}
		return Metadata{}, fmt.Errorf("read attachment metadata: %w", err)
	}
	var meta Metadata
	if err := json.Unmarshal(raw, &meta); err != nil {
		return Metadata{}, fmt.Errorf("decode attachment metadata: %w", err)
	}
	return meta, nil
}

func (s *LocalDiskStore) GetMetadata(_ context.Context, id string) (Metadata, error) {
	now := s.opts.Now()
	s.mu.RLock()
	meta, err := s.readMetaLocked(id)
	s.mu.RUnlock()
	if err != nil {
		return Metadata{}, err
	}
	if isExpiredAt(meta, now, s.opts.RetentionTTL) {
		return Metadata{}, ErrNotFound
	}
	return meta, nil
}

func (s *LocalDiskStore) Open(_ context.Context, id string, variant Variant) (Metadata, io.ReadCloser, error) {
	suffix := ".orig"
	if variant == VariantThumb {
		suffix = ".thumb"
	}
	blobPath, err := s.safePath(id, suffix)
	if err != nil {
		return Metadata{}, nil, err
	}

	now := s.opts.Now()
	s.mu.RLock()
	defer s.mu.RUnlock()
	meta, err := s.readMetaLocked(id)
	if err != nil {
		return Metadata{}, nil, err
	}
	if isExpiredAt(meta, now, s.opts.RetentionTTL) {
		return Metadata{}, nil, ErrNotFound
	}
	f, err := os.Open(blobPath)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return Metadata{}, nil, ErrNotFound
		}
		return Metadata{}, nil, fmt.Errorf("open attachment blob: %w", err)
	}
	return meta, f, nil
}

func (s *LocalDiskStore) ValidateForMessage(_ context.Context, req BindRequest) error {
	now := s.opts.Now()
	s.mu.RLock()
	defer s.mu.RUnlock()
	for _, id := range req.AttachmentIDs {
		meta, err := s.readMetaLocked(id)
		if err != nil {
			return err
		}
		if err := validateBindCompatibility(meta, req, now, s.opts.RetentionTTL); err != nil {
			return err
		}
	}
	return nil
}

func (s *LocalDiskStore) BindMessage(_ context.Context, req BindRequest) error {
	now := s.opts.Now()
	s.mu.Lock()
	defer s.mu.Unlock()
	metas := make([]Metadata, 0, len(req.AttachmentIDs))
	for _, id := range req.AttachmentIDs {
		meta, err := s.readMetaLocked(id)
		if err != nil {
			return err
		}
		if err := validateBindCompatibility(meta, req, now, s.opts.RetentionTTL); err != nil {
			return err
		}
		metas = append(metas, meta)
	}
	for _, meta := range metas {
		meta.Referenced = true
		meta.Scope = req.Scope
		meta.ChannelID = req.ChannelID
		meta.RecipientIdentity = req.RecipientIdentity
		if meta.MessageID == "" {
			meta.MessageID = req.MessageID
		}
		meta.ExpiresAt = time.Time{}
		metaPath, err := s.safePath(meta.ID, ".meta.json")
		if err != nil {
			return err
		}
		encoded, err := json.Marshal(meta)
		if err != nil {
			return fmt.Errorf("marshal bound attachment metadata: %w", err)
		}
		if err := atomicWriteFile(metaPath, encoded); err != nil {
			return err
		}
	}
	return nil
}

func (s *LocalDiskStore) Delete(_ context.Context, id string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.deleteLocked(id)
}

func (s *LocalDiskStore) deleteLocked(id string) error {
	for _, suffix := range []string{".meta.json", ".orig", ".thumb"} {
		p, err := s.safePath(id, suffix)
		if err != nil {
			return err
		}
		if err := os.Remove(p); err != nil && !errors.Is(err, os.ErrNotExist) {
			return fmt.Errorf("remove attachment file %s: %w", filepath.Base(p), err)
		}
	}
	return nil
}

func (s *LocalDiskStore) CleanupOrphans(_ context.Context, now time.Time) (int, error) {
	if now.IsZero() {
		now = s.opts.Now()
	}
	s.mu.Lock()
	defer s.mu.Unlock()

	entries, err := os.ReadDir(s.rootDir)
	if err != nil {
		return 0, fmt.Errorf("read attachment directory: %w", err)
	}
	removed := 0
	for _, entry := range entries {
		if entry.IsDir() || !strings.HasSuffix(entry.Name(), ".meta.json") {
			continue
		}
		id := strings.TrimSuffix(entry.Name(), ".meta.json")
		if !IsValidID(id) {
			continue
		}
		meta, err := s.readMetaLocked(id)
		if err != nil {
			continue
		}
		if isExpiredAt(meta, now, s.opts.RetentionTTL) {
			if err := s.deleteLocked(id); err == nil {
				removed++
			}
		}
	}
	return removed, nil
}

func atomicWriteFile(path string, data []byte) error {
	dir := filepath.Dir(path)
	tmp, err := os.CreateTemp(dir, ".att-tmp-*")
	if err != nil {
		return fmt.Errorf("create temp attachment file: %w", err)
	}
	tmpPath := tmp.Name()
	cleanup := func() {
		_ = tmp.Close()
		_ = os.Remove(tmpPath)
	}
	if err := tmp.Chmod(0o600); err != nil {
		cleanup()
		return fmt.Errorf("chmod temp attachment file: %w", err)
	}
	if _, err := tmp.Write(data); err != nil {
		cleanup()
		return fmt.Errorf("write temp attachment file: %w", err)
	}
	if err := tmp.Sync(); err != nil {
		cleanup()
		return fmt.Errorf("sync temp attachment file: %w", err)
	}
	if err := tmp.Close(); err != nil {
		_ = os.Remove(tmpPath)
		return fmt.Errorf("close temp attachment file: %w", err)
	}
	if err := os.Rename(tmpPath, path); err != nil {
		_ = os.Remove(tmpPath)
		return fmt.Errorf("rename temp attachment file: %w", err)
	}
	return nil
}

// ObjectStore adapts any S3-compatible ObjectBackend to the AttachmentStore interface.
type ObjectStore struct {
	backend ObjectBackend
	prefix  string
	opts    StoreOptions
}

// NewObjectStore wraps an S3-compatible ObjectBackend as an AttachmentStore.
func NewObjectStore(backend ObjectBackend, prefix string, opts ...StoreOptions) (*ObjectStore, error) {
	if backend == nil {
		return nil, errors.New("object backend must not be nil")
	}
	var o StoreOptions
	if len(opts) > 0 {
		o = opts[0]
	}
	cleaned := strings.Trim(strings.TrimSpace(prefix), "/")
	if cleaned != "" {
		cleaned += "/"
	}
	return &ObjectStore{
		backend: backend,
		prefix:  cleaned,
		opts:    o.normalized(),
	}, nil
}

func (s *ObjectStore) objectKey(id, suffix string) (string, error) {
	if !IsValidID(id) {
		return "", ErrInvalidID
	}
	return s.prefix + id + suffix, nil
}

func (s *ObjectStore) Put(ctx context.Context, meta Metadata, original, thumb []byte) (Metadata, error) {
	metaKey, err := s.objectKey(meta.ID, ".meta.json")
	if err != nil {
		return Metadata{}, err
	}
	origKey, _ := s.objectKey(meta.ID, ".orig")
	thumbKey, _ := s.objectKey(meta.ID, ".thumb")

	now := s.opts.Now()
	if meta.CreatedAt.IsZero() {
		meta.CreatedAt = now
	}
	if !meta.Referenced && meta.ExpiresAt.IsZero() {
		meta.ExpiresAt = meta.CreatedAt.Add(s.opts.OrphanTTL)
	}
	encodedMeta, err := json.Marshal(meta)
	if err != nil {
		return Metadata{}, fmt.Errorf("marshal attachment metadata: %w", err)
	}
	if err := s.backend.PutObject(ctx, origKey, original, meta.MIMEType); err != nil {
		return Metadata{}, err
	}
	if err := s.backend.PutObject(ctx, thumbKey, thumb, meta.ThumbMIMEType); err != nil {
		_ = s.backend.DeleteObject(ctx, origKey)
		return Metadata{}, err
	}
	if err := s.backend.PutObject(ctx, metaKey, encodedMeta, "application/json"); err != nil {
		_ = s.backend.DeleteObject(ctx, origKey)
		_ = s.backend.DeleteObject(ctx, thumbKey)
		return Metadata{}, err
	}
	return meta, nil
}

func (s *ObjectStore) loadMeta(ctx context.Context, id string) (Metadata, error) {
	metaKey, err := s.objectKey(id, ".meta.json")
	if err != nil {
		return Metadata{}, err
	}
	rc, err := s.backend.GetObject(ctx, metaKey)
	if err != nil {
		return Metadata{}, err
	}
	defer func() { _ = rc.Close() }()
	raw, err := io.ReadAll(io.LimitReader(rc, 64<<10))
	if err != nil {
		return Metadata{}, err
	}
	var meta Metadata
	if err := json.Unmarshal(raw, &meta); err != nil {
		return Metadata{}, err
	}
	return meta, nil
}

func (s *ObjectStore) GetMetadata(ctx context.Context, id string) (Metadata, error) {
	meta, err := s.loadMeta(ctx, id)
	if err != nil {
		return Metadata{}, err
	}
	if isExpiredAt(meta, s.opts.Now(), s.opts.RetentionTTL) {
		return Metadata{}, ErrNotFound
	}
	return meta, nil
}

func (s *ObjectStore) Open(ctx context.Context, id string, variant Variant) (Metadata, io.ReadCloser, error) {
	meta, err := s.GetMetadata(ctx, id)
	if err != nil {
		return Metadata{}, nil, err
	}
	suffix := ".orig"
	if variant == VariantThumb {
		suffix = ".thumb"
	}
	key, err := s.objectKey(id, suffix)
	if err != nil {
		return Metadata{}, nil, err
	}
	rc, err := s.backend.GetObject(ctx, key)
	if err != nil {
		return Metadata{}, nil, err
	}
	return meta, rc, nil
}

func (s *ObjectStore) ValidateForMessage(ctx context.Context, req BindRequest) error {
	now := s.opts.Now()
	for _, id := range req.AttachmentIDs {
		meta, err := s.loadMeta(ctx, id)
		if err != nil {
			return err
		}
		if err := validateBindCompatibility(meta, req, now, s.opts.RetentionTTL); err != nil {
			return err
		}
	}
	return nil
}

func (s *ObjectStore) BindMessage(ctx context.Context, req BindRequest) error {
	now := s.opts.Now()
	metas := make([]Metadata, 0, len(req.AttachmentIDs))
	for _, id := range req.AttachmentIDs {
		meta, err := s.loadMeta(ctx, id)
		if err != nil {
			return err
		}
		if err := validateBindCompatibility(meta, req, now, s.opts.RetentionTTL); err != nil {
			return err
		}
		metas = append(metas, meta)
	}
	for _, meta := range metas {
		meta.Referenced = true
		meta.Scope = req.Scope
		meta.ChannelID = req.ChannelID
		meta.RecipientIdentity = req.RecipientIdentity
		if meta.MessageID == "" {
			meta.MessageID = req.MessageID
		}
		meta.ExpiresAt = time.Time{}
		metaKey, _ := s.objectKey(meta.ID, ".meta.json")
		encoded, err := json.Marshal(meta)
		if err != nil {
			return err
		}
		if err := s.backend.PutObject(ctx, metaKey, encoded, "application/json"); err != nil {
			return err
		}
	}
	return nil
}

func (s *ObjectStore) Delete(ctx context.Context, id string) error {
	for _, suffix := range []string{".meta.json", ".orig", ".thumb"} {
		key, err := s.objectKey(id, suffix)
		if err != nil {
			return err
		}
		if err := s.backend.DeleteObject(ctx, key); err != nil && !errors.Is(err, ErrNotFound) {
			return err
		}
	}
	return nil
}

func (s *ObjectStore) CleanupOrphans(ctx context.Context, now time.Time) (int, error) {
	if now.IsZero() {
		now = s.opts.Now()
	}
	keys, err := s.backend.ListKeys(ctx, s.prefix)
	if err != nil {
		return 0, err
	}
	removed := 0
	for _, key := range keys {
		if !strings.HasSuffix(key, ".meta.json") {
			continue
		}
		name := strings.TrimPrefix(key, s.prefix)
		id := strings.TrimSuffix(name, ".meta.json")
		if !IsValidID(id) {
			continue
		}
		meta, err := s.loadMeta(ctx, id)
		if err != nil {
			continue
		}
		if isExpiredAt(meta, now, s.opts.RetentionTTL) {
			if err := s.Delete(ctx, id); err == nil {
				removed++
			}
		}
	}
	return removed, nil
}

// Cleaner periodically sweeps expired orphan attachments from a Store.
type Cleaner struct {
	store    Store
	interval time.Duration
	now      func() time.Time
	logger   *slog.Logger
}

// NewCleaner creates a background orphan attachment cleaner.
func NewCleaner(store Store, interval time.Duration, logger *slog.Logger) *Cleaner {
	if interval <= 0 {
		interval = DefaultCleanupInterval
	}
	if logger == nil {
		logger = slog.New(slog.NewTextHandler(io.Discard, nil))
	}
	return &Cleaner{
		store:    store,
		interval: interval,
		now:      func() time.Time { return time.Now().UTC() },
		logger:   logger,
	}
}

// Sweep runs a single cleanup pass and returns the number of removed attachments.
func (c *Cleaner) Sweep(ctx context.Context) int {
	if c == nil || c.store == nil {
		return 0
	}
	removed, err := c.store.CleanupOrphans(ctx, c.now())
	if err != nil {
		c.logger.Warn("attachment orphan cleanup sweep failed", "error", err)
		return 0
	}
	if removed > 0 {
		c.logger.Info("attachment orphan cleanup removed expired uploads", "removed", removed)
	}
	return removed
}

// Run loops until ctx is canceled, sweeping expired orphan attachments on each tick.
func (c *Cleaner) Run(ctx context.Context) {
	if c == nil || c.store == nil {
		return
	}
	ticker := time.NewTicker(c.interval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			c.Sweep(ctx)
		}
	}
}
