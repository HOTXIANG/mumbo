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

	"github.com/mumbo-org/mumbo/server/internal/observability"
)

// StoreOptions configures TTL, quota, and clock behavior for attachment stores.
type StoreOptions struct {
	OrphanTTL         time.Duration
	RetentionTTL      time.Duration
	MaxTotalBytes     int64
	MaxUploaderBytes  int64
	LiveVideoMaxBytes int64
	Now               func() time.Time
}

type usageEntry struct {
	uploader string
	bytes    int64
}

func isEncryptedWithoutThumb(meta Metadata, thumb []byte) bool {
	return meta.Encrypted && len(thumb) == 0
}

func isDedupedThumb(meta Metadata) bool {
	return meta.ThumbETag != "" && meta.ThumbETag == meta.ETag
}

func shouldDedupeThumb(meta Metadata, original, thumb []byte) bool {
	return isDedupedThumb(meta) && bytes.Equal(original, thumb)
}

func metaChargedBytes(meta Metadata) int64 {
	total := max(meta.SizeBytes, int64(0))
	if !meta.Encrypted && !isDedupedThumb(meta) {
		total += max(meta.ThumbSizeBytes, int64(0))
	}
	total += max(meta.LiveVideoSizeBytes, int64(0))
	return total
}

func putChargedBytes(meta Metadata, original, thumb []byte) int64 {
	total := int64(len(original))
	if !isEncryptedWithoutThumb(meta, thumb) && !shouldDedupeThumb(meta, original, thumb) {
		total += int64(len(thumb))
	}
	total += max(meta.LiveVideoSizeBytes, int64(0))
	return total
}

func applyLiveVideoMetadata(meta *Metadata, video ProcessedLiveVideo) {
	meta.MediaKind = MediaKindLivePhoto
	meta.LiveVideoMIMEType = video.MIMEType
	meta.LiveVideoSizeBytes = video.SizeBytes
	meta.LiveVideoETag = video.ETag
	meta.LiveVideoDurationMS = video.DurationMS
}

func validateLiveVideoAttach(meta Metadata, video ProcessedLiveVideo, now time.Time, retentionTTL time.Duration) error {
	if isExpiredAt(meta, now, retentionTTL) {
		return ErrExpired
	}
	if len(video.Data) == 0 {
		return ErrInvalidVideo
	}
	if meta.Encrypted && video.MIMEType != EncryptedMIMEType {
		return ErrE2EEPlaintextForbidden
	}
	if !meta.Encrypted && video.MIMEType == EncryptedMIMEType {
		return ErrLiveVideoNotAllowed
	}
	return nil
}

type bytesReadSeekCloser struct {
	*bytes.Reader
}

func (bytesReadSeekCloser) Close() error { return nil }

type limitReadCloser struct {
	io.Reader
	io.Closer
}

func checkQuotaLocked(opts StoreOptions, totalBytes int64, perUploader map[string]int64, usage map[string]usageEntry, id, uploader string, needed int64) error {
	baseTotal := totalBytes
	baseUploader := perUploader[uploader]
	if prev, ok := usage[id]; ok {
		baseTotal -= prev.bytes
		if baseTotal < 0 {
			baseTotal = 0
		}
		if prev.uploader == uploader {
			baseUploader -= prev.bytes
			if baseUploader < 0 {
				baseUploader = 0
			}
		}
	}
	if opts.MaxTotalBytes > 0 && (needed > opts.MaxTotalBytes || baseTotal > opts.MaxTotalBytes-needed) {
		return ErrStorageFull
	}
	if opts.MaxUploaderBytes > 0 && (needed > opts.MaxUploaderBytes || baseUploader > opts.MaxUploaderBytes-needed) {
		return ErrQuotaExceeded
	}
	return nil
}

func setUsageLocked(totalBytes *int64, perUploader map[string]int64, usage map[string]usageEntry, id, uploader string, bytesUsed int64) {
	if prev, ok := usage[id]; ok {
		removeUsageLocked(totalBytes, perUploader, usage, id, prev)
	}
	usage[id] = usageEntry{uploader: uploader, bytes: bytesUsed}
	*totalBytes += bytesUsed
	perUploader[uploader] += bytesUsed
}

func removeUsageLocked(totalBytes *int64, perUploader map[string]int64, usage map[string]usageEntry, id string, entry usageEntry) {
	delete(usage, id)
	*totalBytes -= entry.bytes
	if *totalBytes < 0 {
		*totalBytes = 0
	}
	if cur, ok := perUploader[entry.uploader]; ok {
		next := cur - entry.bytes
		if next <= 0 {
			delete(perUploader, entry.uploader)
		} else {
			perUploader[entry.uploader] = next
		}
	}
}

func isHexShardDir(name string) bool {
	if len(name) != 2 {
		return false
	}
	for i := 0; i < 2; i++ {
		c := name[i]
		isDigit := c >= '0' && c <= '9'
		isHexLower := c >= 'a' && c <= 'f'
		if !isDigit && !isHexLower {
			return false
		}
	}
	return true
}

func (o StoreOptions) normalized() StoreOptions {
	if o.OrphanTTL <= 0 {
		o.OrphanTTL = DefaultOrphanTTL
	}
	if o.LiveVideoMaxBytes <= 0 {
		o.LiveVideoMaxBytes = DefaultLiveVideoMaxBytes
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

func applyBoundExpiry(meta *Metadata, now time.Time, retentionTTL time.Duration) {
	if retentionTTL <= 0 {
		meta.ExpiresAt = time.Time{}
		return
	}
	base := meta.CreatedAt
	if base.IsZero() {
		base = now
	}
	meta.ExpiresAt = base.Add(retentionTTL)
}

func newEmptyStats(backend string, opts StoreOptions) Stats {
	return Stats{
		Backend:          backend,
		MaxTotalBytes:    max(opts.MaxTotalBytes, int64(0)),
		MaxUploaderBytes: max(opts.MaxUploaderBytes, int64(0)),
		ByMIMEType:       make(map[string]int64),
		BytesByMIMEType:  make(map[string]int64),
		ByScope: map[string]int64{
			string(ScopeChannel): 0,
			string(ScopeTree):    0,
			string(ScopeDirect):  0,
			"unbound":            0,
		},
	}
}

func accumulateMetaStats(stats *Stats, meta Metadata, dedupAware bool) {
	stats.TotalCount++
	if meta.Referenced {
		stats.ReferencedCount++
	} else {
		stats.OrphanCount++
	}

	origBytes := max(meta.SizeBytes, int64(0))
	var thumbBytes int64
	if !meta.Encrypted && (!dedupAware || !isDedupedThumb(meta)) {
		thumbBytes = max(meta.ThumbSizeBytes, int64(0))
	}
	liveVideoBytes := max(meta.LiveVideoSizeBytes, int64(0))
	itemTotal := origBytes + thumbBytes + liveVideoBytes
	stats.OriginalBytes += origBytes
	stats.ThumbBytes += thumbBytes
	stats.TotalBytes += itemTotal

	mimeType := strings.TrimSpace(meta.MIMEType)
	if mimeType == "" {
		mimeType = "unknown"
	}
	stats.ByMIMEType[mimeType]++
	stats.BytesByMIMEType[mimeType] += itemTotal

	scopeKey := string(meta.Scope)
	if scopeKey == "" {
		scopeKey = "unbound"
	}
	stats.ByScope[scopeKey]++
}

var (
	_ StatsProvider       = (*MemoryStore)(nil)
	_ StatsProvider       = (*LocalDiskStore)(nil)
	_ StatsProvider       = (*ObjectStore)(nil)
	_ RetentionController = (*MemoryStore)(nil)
	_ RetentionController = (*LocalDiskStore)(nil)
	_ RetentionController = (*ObjectStore)(nil)
	_ SweepBytesCleaner   = (*MemoryStore)(nil)
	_ SweepBytesCleaner   = (*LocalDiskStore)(nil)
	_ SweepBytesCleaner   = (*ObjectStore)(nil)
	_ LiveVideoStore      = (*MemoryStore)(nil)
	_ LiveVideoStore      = (*LocalDiskStore)(nil)
	_ LiveVideoStore      = (*ObjectStore)(nil)
	_ RangeOpener         = (*MemoryStore)(nil)
	_ RangeOpener         = (*LocalDiskStore)(nil)
	_ RangeOpener         = (*ObjectStore)(nil)
)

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
	mu               sync.RWMutex
	opts             StoreOptions
	records          map[string]memoryRecord
	totalBytes       int64
	perUploaderBytes map[string]int64
	usage            map[string]usageEntry
}

type memoryRecord struct {
	meta      Metadata
	original  []byte
	thumb     []byte
	liveVideo []byte
}

// NewMemoryStore constructs an in-memory AttachmentStore.
func NewMemoryStore(opts ...StoreOptions) *MemoryStore {
	var o StoreOptions
	if len(opts) > 0 {
		o = opts[0]
	}
	return &MemoryStore{
		opts:             o.normalized(),
		records:          make(map[string]memoryRecord),
		perUploaderBytes: make(map[string]int64),
		usage:            make(map[string]usageEntry),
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
	deduped := shouldDedupeThumb(meta, original, thumb)
	noThumb := isEncryptedWithoutThumb(meta, thumb)
	needed := int64(len(original))
	if !deduped && !noThumb {
		needed += int64(len(thumb))
	}
	origCopy := append([]byte(nil), original...)
	var thumbCopy []byte
	switch {
	case noThumb:
		thumbCopy = nil
	case deduped:
		thumbCopy = origCopy
	default:
		thumbCopy = append([]byte(nil), thumb...)
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	if err := checkQuotaLocked(s.opts, s.totalBytes, s.perUploaderBytes, s.usage, meta.ID, meta.UploaderIdentity, needed); err != nil {
		return Metadata{}, err
	}
	s.records[meta.ID] = memoryRecord{
		meta:     meta,
		original: origCopy,
		thumb:    thumbCopy,
	}
	setUsageLocked(&s.totalBytes, s.perUploaderBytes, s.usage, meta.ID, meta.UploaderIdentity, needed)
	return meta, nil
}

// PutLiveVideo attaches a Live Photo companion video blob under an existing canonical attachment ID.
func (s *MemoryStore) PutLiveVideo(_ context.Context, id string, video ProcessedLiveVideo) (Metadata, error) {
	if !IsValidID(id) {
		return Metadata{}, ErrInvalidID
	}
	now := s.opts.Now()
	liveCopy := append([]byte(nil), video.Data...)
	video.Data = liveCopy
	if video.SizeBytes <= 0 {
		video.SizeBytes = int64(len(liveCopy))
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	rec, ok := s.records[id]
	if !ok {
		return Metadata{}, ErrNotFound
	}
	if err := validateLiveVideoAttach(rec.meta, video, now, s.opts.RetentionTTL); err != nil {
		return Metadata{}, err
	}
	baseMeta := rec.meta
	baseMeta.LiveVideoSizeBytes = 0
	needed := metaChargedBytes(baseMeta) + video.SizeBytes
	if err := checkQuotaLocked(s.opts, s.totalBytes, s.perUploaderBytes, s.usage, id, rec.meta.UploaderIdentity, needed); err != nil {
		return Metadata{}, err
	}
	applyLiveVideoMetadata(&rec.meta, video)
	rec.liveVideo = liveCopy
	s.records[id] = rec
	setUsageLocked(&s.totalBytes, s.perUploaderBytes, s.usage, id, rec.meta.UploaderIdentity, needed)
	return rec.meta, nil
}

// SetRetentionTTL updates the referenced attachment retention TTL safely at runtime.
func (s *MemoryStore) SetRetentionTTL(ttl time.Duration) {
	s.mu.Lock()
	s.opts.RetentionTTL = ttl
	s.mu.Unlock()
}

// RetentionTTL returns the current referenced attachment retention TTL.
func (s *MemoryStore) RetentionTTL() time.Duration {
	s.mu.RLock()
	ttl := s.opts.RetentionTTL
	s.mu.RUnlock()
	return ttl
}

func (s *MemoryStore) GetMetadata(_ context.Context, id string) (Metadata, error) {
	if !IsValidID(id) {
		return Metadata{}, ErrInvalidID
	}
	now := s.opts.Now()
	s.mu.RLock()
	rec, ok := s.records[id]
	retentionTTL := s.opts.RetentionTTL
	s.mu.RUnlock()
	if !ok {
		return Metadata{}, ErrNotFound
	}
	if isExpiredAt(rec.meta, now, retentionTTL) {
		return Metadata{}, ErrExpired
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
	retentionTTL := s.opts.RetentionTTL
	s.mu.RUnlock()
	if !ok {
		return Metadata{}, nil, ErrNotFound
	}
	if isExpiredAt(rec.meta, now, retentionTTL) {
		return Metadata{}, nil, ErrExpired
	}
	data := rec.original
	switch variant {
	case VariantThumb:
		if rec.meta.Encrypted {
			return Metadata{}, nil, ErrVariantUnavailable
		}
		data = rec.thumb
	case VariantLiveVideo:
		if len(rec.liveVideo) == 0 {
			return Metadata{}, nil, ErrVariantUnavailable
		}
		data = rec.liveVideo
	}
	return rec.meta, bytesReadSeekCloser{bytes.NewReader(data)}, nil
}

// OpenRange returns attachment metadata and a reader covering inclusive byte range [start, end].
func (s *MemoryStore) OpenRange(_ context.Context, id string, variant Variant, start, end int64) (Metadata, io.ReadCloser, int64, error) {
	if !IsValidID(id) {
		return Metadata{}, nil, 0, ErrInvalidID
	}
	now := s.opts.Now()
	s.mu.RLock()
	rec, ok := s.records[id]
	retentionTTL := s.opts.RetentionTTL
	s.mu.RUnlock()
	if !ok {
		return Metadata{}, nil, 0, ErrNotFound
	}
	if isExpiredAt(rec.meta, now, retentionTTL) {
		return Metadata{}, nil, 0, ErrExpired
	}
	data := rec.original
	switch variant {
	case VariantThumb:
		if rec.meta.Encrypted {
			return Metadata{}, nil, 0, ErrVariantUnavailable
		}
		data = rec.thumb
	case VariantLiveVideo:
		if len(rec.liveVideo) == 0 {
			return Metadata{}, nil, 0, ErrVariantUnavailable
		}
		data = rec.liveVideo
	}
	total := int64(len(data))
	if start < 0 || start >= total || end < start {
		return rec.meta, nil, total, ErrRangeNotSatisfiable
	}
	if end >= total {
		end = total - 1
	}
	return rec.meta, bytesReadSeekCloser{bytes.NewReader(data[start : end+1])}, total, nil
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
		applyBoundExpiry(&rec.meta, now, s.opts.RetentionTTL)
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
	if entry, ok := s.usage[id]; ok {
		removeUsageLocked(&s.totalBytes, s.perUploaderBytes, s.usage, id, entry)
	}
	return nil
}

func (s *MemoryStore) CleanupOrphans(ctx context.Context, now time.Time) (int, error) {
	removed, _, err := s.CleanupOrphansWithBytes(ctx, now)
	return removed, err
}

func (s *MemoryStore) CleanupOrphansWithBytes(_ context.Context, now time.Time) (int, int64, error) {
	if now.IsZero() {
		now = s.opts.Now()
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	removed := 0
	var freedBytes int64
	for id, rec := range s.records {
		if isExpiredAt(rec.meta, now, s.opts.RetentionTTL) {
			if entry, ok := s.usage[id]; ok {
				freedBytes += entry.bytes
				removeUsageLocked(&s.totalBytes, s.perUploaderBytes, s.usage, id, entry)
			} else {
				freedBytes += metaChargedBytes(rec.meta)
			}
			delete(s.records, id)
			removed++
		}
	}
	return removed, freedBytes, nil
}

// Stats returns privacy-safe aggregate storage counts and byte totals for MemoryStore.
func (s *MemoryStore) Stats(ctx context.Context) (Stats, error) {
	if err := ctx.Err(); err != nil {
		return Stats{}, err
	}
	now := s.opts.Now()
	stats := newEmptyStats("memory", s.opts)

	s.mu.RLock()
	defer s.mu.RUnlock()
	for _, rec := range s.records {
		if isExpiredAt(rec.meta, now, s.opts.RetentionTTL) {
			continue
		}
		accumulateMetaStats(&stats, rec.meta, true)
	}
	return stats, nil
}

// LocalDiskStore persists sanitized attachments and thumbnails in a local
// directory with 2-level hex prefix sharding, backward-compatible legacy flat
// reads/cleanup, quota accounting, path-traversal protection, and atomic 0600 writes.
type LocalDiskStore struct {
	mu               sync.RWMutex
	rootDir          string
	opts             StoreOptions
	totalBytes       int64
	perUploaderBytes map[string]int64
	usage            map[string]usageEntry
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
	store := &LocalDiskStore{
		rootDir:          absDir,
		opts:             o.normalized(),
		perUploaderBytes: make(map[string]int64),
		usage:            make(map[string]usageEntry),
	}
	if err := store.initUsageLocked(); err != nil {
		return nil, fmt.Errorf("initialize attachment quota accounting: %w", err)
	}
	return store, nil
}

// RootDir returns the canonical absolute directory path used by this store.
func (s *LocalDiskStore) RootDir() string {
	return s.rootDir
}

func (s *LocalDiskStore) initUsageLocked() error {
	ids, err := s.listMetaIDsLocked()
	if err != nil {
		return err
	}
	for _, id := range ids {
		meta, _, err := s.locateMetaLocked(id)
		if err != nil {
			continue
		}
		setUsageLocked(&s.totalBytes, s.perUploaderBytes, s.usage, id, meta.UploaderIdentity, metaChargedBytes(meta))
	}
	return nil
}

func (s *LocalDiskStore) listMetaIDsLocked() ([]string, error) {
	entries, err := os.ReadDir(s.rootDir)
	if err != nil {
		return nil, fmt.Errorf("read attachment directory: %w", err)
	}
	seen := make(map[string]struct{})
	ids := make([]string, 0)
	addID := func(name string) {
		if !strings.HasSuffix(name, ".meta.json") {
			return
		}
		id := strings.TrimSuffix(name, ".meta.json")
		if !IsValidID(id) {
			return
		}
		if _, dup := seen[id]; dup {
			return
		}
		seen[id] = struct{}{}
		ids = append(ids, id)
	}

	for _, entry := range entries {
		if !entry.IsDir() {
			addID(entry.Name())
			continue
		}
		lvl1 := entry.Name()
		if !isHexShardDir(lvl1) {
			continue
		}
		lvl1Path := filepath.Join(s.rootDir, lvl1)
		subEntries, err := os.ReadDir(lvl1Path)
		if err != nil {
			continue
		}
		for _, sub := range subEntries {
			if !sub.IsDir() {
				continue
			}
			lvl2 := sub.Name()
			if !isHexShardDir(lvl2) {
				continue
			}
			lvl2Path := filepath.Join(lvl1Path, lvl2)
			leafEntries, err := os.ReadDir(lvl2Path)
			if err != nil {
				continue
			}
			for _, leaf := range leafEntries {
				if !leaf.IsDir() {
					addID(leaf.Name())
				}
			}
		}
	}
	return ids, nil
}

func (s *LocalDiskStore) safeShardedPath(id, suffix string) (string, error) {
	if !IsValidID(id) {
		return "", ErrInvalidID
	}
	name := id + suffix
	if strings.ContainsAny(name, `/\`) || strings.Contains(name, "..") {
		return "", ErrPathTraversal
	}
	shard1, shard2 := id[4:6], id[6:8]
	if !isHexShardDir(shard1) || !isHexShardDir(shard2) {
		return "", ErrPathTraversal
	}
	target := filepath.Join(s.rootDir, shard1, shard2, name)
	rel, err := filepath.Rel(s.rootDir, target)
	if err != nil || rel == "." || strings.HasPrefix(rel, "..") || filepath.IsAbs(rel) {
		return "", ErrPathTraversal
	}
	return target, nil
}

func (s *LocalDiskStore) safeLegacyPath(id, suffix string) (string, error) {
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

func (s *LocalDiskStore) pruneEmptyShardDirs(id string) {
	if !IsValidID(id) {
		return
	}
	lvl1 := filepath.Join(s.rootDir, id[4:6])
	lvl2 := filepath.Join(lvl1, id[6:8])
	_ = os.Remove(lvl2)
	_ = os.Remove(lvl1)
}

func (s *LocalDiskStore) Put(_ context.Context, meta Metadata, original, thumb []byte) (Metadata, error) {
	metaPath, err := s.safeShardedPath(meta.ID, ".meta.json")
	if err != nil {
		return Metadata{}, err
	}
	origPath, err := s.safeShardedPath(meta.ID, ".orig")
	if err != nil {
		return Metadata{}, err
	}
	thumbPath, err := s.safeShardedPath(meta.ID, ".thumb")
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

	deduped := shouldDedupeThumb(meta, original, thumb)
	skipThumb := deduped || isEncryptedWithoutThumb(meta, thumb)
	needed := putChargedBytes(meta, original, thumb)

	encodedMeta, err := json.Marshal(meta)
	if err != nil {
		return Metadata{}, fmt.Errorf("marshal attachment metadata: %w", err)
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	if err := checkQuotaLocked(s.opts, s.totalBytes, s.perUploaderBytes, s.usage, meta.ID, meta.UploaderIdentity, needed); err != nil {
		return Metadata{}, err
	}
	if err := os.MkdirAll(filepath.Dir(origPath), 0o700); err != nil {
		return Metadata{}, fmt.Errorf("create attachment shard directory: %w", err)
	}
	if err := atomicWriteFile(origPath, original); err != nil {
		s.pruneEmptyShardDirs(meta.ID)
		return Metadata{}, err
	}
	if !skipThumb {
		if err := atomicWriteFile(thumbPath, thumb); err != nil {
			_ = os.Remove(origPath)
			s.pruneEmptyShardDirs(meta.ID)
			return Metadata{}, err
		}
	}
	if err := atomicWriteFile(metaPath, encodedMeta); err != nil {
		_ = os.Remove(origPath)
		if !skipThumb {
			_ = os.Remove(thumbPath)
		}
		s.pruneEmptyShardDirs(meta.ID)
		return Metadata{}, err
	}
	if skipThumb {
		if err := os.Remove(thumbPath); err != nil && !errors.Is(err, os.ErrNotExist) {
			return Metadata{}, fmt.Errorf("remove redundant thumbnail file: %w", err)
		}
	}
	setUsageLocked(&s.totalBytes, s.perUploaderBytes, s.usage, meta.ID, meta.UploaderIdentity, needed)
	return meta, nil
}

// PutLiveVideo attaches a Live Photo companion video blob under an existing canonical attachment ID.
func (s *LocalDiskStore) PutLiveVideo(_ context.Context, id string, video ProcessedLiveVideo) (Metadata, error) {
	livePath, err := s.safeShardedPath(id, ".live")
	if err != nil {
		return Metadata{}, err
	}
	if video.SizeBytes <= 0 {
		video.SizeBytes = int64(len(video.Data))
	}
	now := s.opts.Now()

	s.mu.Lock()
	defer s.mu.Unlock()
	meta, metaPath, err := s.locateMetaLocked(id)
	if err != nil {
		return Metadata{}, err
	}
	if err := validateLiveVideoAttach(meta, video, now, s.opts.RetentionTTL); err != nil {
		return Metadata{}, err
	}
	baseMeta := meta
	baseMeta.LiveVideoSizeBytes = 0
	needed := metaChargedBytes(baseMeta) + video.SizeBytes
	if err := checkQuotaLocked(s.opts, s.totalBytes, s.perUploaderBytes, s.usage, id, meta.UploaderIdentity, needed); err != nil {
		return Metadata{}, err
	}
	if err := os.MkdirAll(filepath.Dir(livePath), 0o700); err != nil {
		return Metadata{}, fmt.Errorf("create attachment shard directory: %w", err)
	}
	hadPrevious := meta.LiveVideoSizeBytes > 0
	if err := atomicWriteFile(livePath, video.Data); err != nil {
		return Metadata{}, err
	}
	applyLiveVideoMetadata(&meta, video)
	encodedMeta, err := json.Marshal(meta)
	if err != nil {
		if !hadPrevious {
			_ = os.Remove(livePath)
		}
		return Metadata{}, fmt.Errorf("marshal attachment metadata: %w", err)
	}
	if err := atomicWriteFile(metaPath, encodedMeta); err != nil {
		if !hadPrevious {
			_ = os.Remove(livePath)
		}
		return Metadata{}, err
	}
	setUsageLocked(&s.totalBytes, s.perUploaderBytes, s.usage, id, meta.UploaderIdentity, needed)
	return meta, nil
}

func (s *LocalDiskStore) readMetaLocked(id string) (Metadata, error) {
	meta, _, err := s.locateMetaLocked(id)
	return meta, err
}

func (s *LocalDiskStore) locateMetaLocked(id string) (Metadata, string, error) {
	shardedPath, err := s.safeShardedPath(id, ".meta.json")
	if err != nil {
		return Metadata{}, "", err
	}
	raw, err := os.ReadFile(shardedPath)
	metaPath := shardedPath
	if err != nil {
		if !errors.Is(err, os.ErrNotExist) {
			return Metadata{}, "", fmt.Errorf("read attachment metadata: %w", err)
		}
		legacyPath, lerr := s.safeLegacyPath(id, ".meta.json")
		if lerr != nil {
			return Metadata{}, "", lerr
		}
		raw, err = os.ReadFile(legacyPath)
		if err != nil {
			if errors.Is(err, os.ErrNotExist) {
				return Metadata{}, "", ErrNotFound
			}
			return Metadata{}, "", fmt.Errorf("read attachment metadata: %w", err)
		}
		metaPath = legacyPath
	}
	var meta Metadata
	if err := json.Unmarshal(raw, &meta); err != nil {
		return Metadata{}, "", fmt.Errorf("decode attachment metadata: %w", err)
	}
	return meta, metaPath, nil
}

func (s *LocalDiskStore) openBlobLocked(id, suffix string) (*os.File, error) {
	shardedPath, err := s.safeShardedPath(id, suffix)
	if err != nil {
		return nil, err
	}
	f, err := os.Open(shardedPath)
	if err == nil {
		return f, nil
	}
	if !errors.Is(err, os.ErrNotExist) {
		return nil, fmt.Errorf("open attachment blob: %w", err)
	}
	legacyPath, err := s.safeLegacyPath(id, suffix)
	if err != nil {
		return nil, err
	}
	f, err = os.Open(legacyPath)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, ErrNotFound
		}
		return nil, fmt.Errorf("open attachment blob: %w", err)
	}
	return f, nil
}

// SetRetentionTTL updates the referenced attachment retention TTL safely at runtime.
func (s *LocalDiskStore) SetRetentionTTL(ttl time.Duration) {
	s.mu.Lock()
	s.opts.RetentionTTL = ttl
	s.mu.Unlock()
}

// RetentionTTL returns the current referenced attachment retention TTL.
func (s *LocalDiskStore) RetentionTTL() time.Duration {
	s.mu.RLock()
	ttl := s.opts.RetentionTTL
	s.mu.RUnlock()
	return ttl
}

func (s *LocalDiskStore) GetMetadata(_ context.Context, id string) (Metadata, error) {
	now := s.opts.Now()
	s.mu.RLock()
	meta, err := s.readMetaLocked(id)
	retentionTTL := s.opts.RetentionTTL
	s.mu.RUnlock()
	if err != nil {
		return Metadata{}, err
	}
	if isExpiredAt(meta, now, retentionTTL) {
		return Metadata{}, ErrExpired
	}
	return meta, nil
}

func (s *LocalDiskStore) Open(_ context.Context, id string, variant Variant) (Metadata, io.ReadCloser, error) {
	if !IsValidID(id) {
		return Metadata{}, nil, ErrInvalidID
	}

	now := s.opts.Now()
	s.mu.RLock()
	defer s.mu.RUnlock()
	meta, err := s.readMetaLocked(id)
	if err != nil {
		return Metadata{}, nil, err
	}
	if isExpiredAt(meta, now, s.opts.RetentionTTL) {
		return Metadata{}, nil, ErrExpired
	}
	if variant == VariantThumb {
		if meta.Encrypted {
			return Metadata{}, nil, ErrVariantUnavailable
		}
		f, err := s.openBlobLocked(id, ".thumb")
		if err == nil {
			return meta, f, nil
		}
		if !errors.Is(err, ErrNotFound) || !isDedupedThumb(meta) {
			return Metadata{}, nil, err
		}
		// Deduplicated thumbnails (e.g. WebP pass-through) omit .thumb on disk.
	}
	if variant == VariantLiveVideo {
		if meta.LiveVideoSizeBytes <= 0 {
			return Metadata{}, nil, ErrVariantUnavailable
		}
		f, err := s.openBlobLocked(id, ".live")
		if err != nil {
			if errors.Is(err, ErrNotFound) {
				return Metadata{}, nil, ErrVariantUnavailable
			}
			return Metadata{}, nil, err
		}
		return meta, f, nil
	}
	f, err := s.openBlobLocked(id, ".orig")
	if err != nil {
		return Metadata{}, nil, err
	}
	return meta, f, nil
}

// OpenRange returns attachment metadata and a reader covering inclusive byte range [start, end].
func (s *LocalDiskStore) OpenRange(ctx context.Context, id string, variant Variant, start, end int64) (Metadata, io.ReadCloser, int64, error) {
	meta, rc, err := s.Open(ctx, id, variant)
	if err != nil {
		return Metadata{}, nil, 0, err
	}
	f, ok := rc.(*os.File)
	if !ok {
		_ = rc.Close()
		return Metadata{}, nil, 0, errors.New("unexpected non-file reader")
	}
	fi, err := f.Stat()
	if err != nil {
		_ = f.Close()
		return Metadata{}, nil, 0, err
	}
	total := fi.Size()
	if start < 0 || start >= total || end < start {
		_ = f.Close()
		return meta, nil, total, ErrRangeNotSatisfiable
	}
	if end >= total {
		end = total - 1
	}
	if _, err := f.Seek(start, io.SeekStart); err != nil {
		_ = f.Close()
		return Metadata{}, nil, total, err
	}
	return meta, limitReadCloser{Reader: io.LimitReader(f, end-start+1), Closer: f}, total, nil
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
	type locatedMeta struct {
		meta     Metadata
		metaPath string
	}
	now := s.opts.Now()
	s.mu.Lock()
	defer s.mu.Unlock()
	items := make([]locatedMeta, 0, len(req.AttachmentIDs))
	for _, id := range req.AttachmentIDs {
		meta, metaPath, err := s.locateMetaLocked(id)
		if err != nil {
			return err
		}
		if err := validateBindCompatibility(meta, req, now, s.opts.RetentionTTL); err != nil {
			return err
		}
		items = append(items, locatedMeta{meta: meta, metaPath: metaPath})
	}
	for _, item := range items {
		meta := item.meta
		meta.Referenced = true
		meta.Scope = req.Scope
		meta.ChannelID = req.ChannelID
		meta.RecipientIdentity = req.RecipientIdentity
		if meta.MessageID == "" {
			meta.MessageID = req.MessageID
		}
		applyBoundExpiry(&meta, now, s.opts.RetentionTTL)
		encoded, err := json.Marshal(meta)
		if err != nil {
			return fmt.Errorf("marshal bound attachment metadata: %w", err)
		}
		if err := atomicWriteFile(item.metaPath, encoded); err != nil {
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
	_, err := s.deleteLockedWithBytes(id)
	return err
}

func (s *LocalDiskStore) deleteLockedWithBytes(id string) (int64, error) {
	if !IsValidID(id) {
		return 0, ErrInvalidID
	}
	entry, hasUsage := s.usage[id]
	if !hasUsage {
		if meta, err := s.readMetaLocked(id); err == nil {
			entry = usageEntry{uploader: meta.UploaderIdentity, bytes: metaChargedBytes(meta)}
			hasUsage = true
		}
	}
	var freed int64
	for _, suffix := range []string{".meta.json", ".orig", ".thumb", ".live"} {
		shardedPath, err := s.safeShardedPath(id, suffix)
		if err != nil {
			return 0, err
		}
		if fi, statErr := os.Stat(shardedPath); statErr == nil && suffix != ".meta.json" {
			freed += fi.Size()
		}
		if err := os.Remove(shardedPath); err != nil && !errors.Is(err, os.ErrNotExist) {
			return 0, fmt.Errorf("remove attachment file %s: %w", filepath.Base(shardedPath), err)
		}
		legacyPath, err := s.safeLegacyPath(id, suffix)
		if err != nil {
			return 0, err
		}
		if fi, statErr := os.Stat(legacyPath); statErr == nil && suffix != ".meta.json" {
			freed += fi.Size()
		}
		if err := os.Remove(legacyPath); err != nil && !errors.Is(err, os.ErrNotExist) {
			return 0, fmt.Errorf("remove attachment file %s: %w", filepath.Base(legacyPath), err)
		}
	}
	s.pruneEmptyShardDirs(id)
	if hasUsage {
		removeUsageLocked(&s.totalBytes, s.perUploaderBytes, s.usage, id, entry)
		if freed == 0 && entry.bytes > 0 {
			freed = entry.bytes
		}
	}
	return freed, nil
}

func (s *LocalDiskStore) CleanupOrphans(ctx context.Context, now time.Time) (int, error) {
	removed, _, err := s.CleanupOrphansWithBytes(ctx, now)
	return removed, err
}

func (s *LocalDiskStore) CleanupOrphansWithBytes(_ context.Context, now time.Time) (int, int64, error) {
	if now.IsZero() {
		now = s.opts.Now()
	}
	s.mu.Lock()
	defer s.mu.Unlock()

	ids, err := s.listMetaIDsLocked()
	if err != nil {
		return 0, 0, err
	}
	removed := 0
	var freedBytes int64
	for _, id := range ids {
		meta, err := s.readMetaLocked(id)
		if err != nil {
			continue
		}
		if isExpiredAt(meta, now, s.opts.RetentionTTL) {
			if freed, err := s.deleteLockedWithBytes(id); err == nil {
				removed++
				freedBytes += freed
			}
		}
	}
	s.pruneAllEmptyShardDirsLocked()
	return removed, freedBytes, nil
}

// Stats returns privacy-safe aggregate storage counts and byte totals for LocalDiskStore,
// scanning both 2-level sharded directories and legacy flat files.
func (s *LocalDiskStore) Stats(ctx context.Context) (Stats, error) {
	if err := ctx.Err(); err != nil {
		return Stats{}, err
	}
	now := s.opts.Now()
	stats := newEmptyStats("local_disk", s.opts)

	s.mu.RLock()
	defer s.mu.RUnlock()

	ids, err := s.listMetaIDsLocked()
	if err != nil {
		return Stats{}, err
	}
	for _, id := range ids {
		if err := ctx.Err(); err != nil {
			return Stats{}, err
		}
		meta, err := s.readMetaLocked(id)
		if err != nil {
			continue
		}
		if isExpiredAt(meta, now, s.opts.RetentionTTL) {
			continue
		}
		accumulateMetaStats(&stats, meta, true)
	}
	return stats, nil
}

func (s *LocalDiskStore) pruneAllEmptyShardDirsLocked() {
	entries, err := os.ReadDir(s.rootDir)
	if err != nil {
		return
	}
	for _, entry := range entries {
		if !entry.IsDir() || !isHexShardDir(entry.Name()) {
			continue
		}
		lvl1Path := filepath.Join(s.rootDir, entry.Name())
		subEntries, err := os.ReadDir(lvl1Path)
		if err != nil {
			continue
		}
		for _, sub := range subEntries {
			if sub.IsDir() && isHexShardDir(sub.Name()) {
				_ = os.Remove(filepath.Join(lvl1Path, sub.Name()))
			}
		}
		_ = os.Remove(lvl1Path)
	}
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
	mu      sync.RWMutex
	backend ObjectBackend
	prefix  string
	opts    StoreOptions
}

// SetRetentionTTL updates the referenced attachment retention TTL safely at runtime.
func (s *ObjectStore) SetRetentionTTL(ttl time.Duration) {
	s.mu.Lock()
	s.opts.RetentionTTL = ttl
	s.mu.Unlock()
}

// RetentionTTL returns the current referenced attachment retention TTL.
func (s *ObjectStore) RetentionTTL() time.Duration {
	s.mu.RLock()
	ttl := s.opts.RetentionTTL
	s.mu.RUnlock()
	return ttl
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
	skipThumb := isEncryptedWithoutThumb(meta, thumb)
	if err := s.backend.PutObject(ctx, origKey, original, meta.MIMEType); err != nil {
		return Metadata{}, err
	}
	if !skipThumb {
		if err := s.backend.PutObject(ctx, thumbKey, thumb, meta.ThumbMIMEType); err != nil {
			_ = s.backend.DeleteObject(ctx, origKey)
			return Metadata{}, err
		}
	}
	if err := s.backend.PutObject(ctx, metaKey, encodedMeta, "application/json"); err != nil {
		_ = s.backend.DeleteObject(ctx, origKey)
		if !skipThumb {
			_ = s.backend.DeleteObject(ctx, thumbKey)
		}
		return Metadata{}, err
	}
	return meta, nil
}

// PutLiveVideo attaches a Live Photo companion video blob under an existing canonical attachment ID.
func (s *ObjectStore) PutLiveVideo(ctx context.Context, id string, video ProcessedLiveVideo) (Metadata, error) {
	if !IsValidID(id) {
		return Metadata{}, ErrInvalidID
	}
	if video.SizeBytes <= 0 {
		video.SizeBytes = int64(len(video.Data))
	}
	meta, err := s.loadMeta(ctx, id)
	if err != nil {
		return Metadata{}, err
	}
	if err := validateLiveVideoAttach(meta, video, s.opts.Now(), s.RetentionTTL()); err != nil {
		return Metadata{}, err
	}
	liveKey, err := s.objectKey(id, ".live")
	if err != nil {
		return Metadata{}, err
	}
	metaKey, _ := s.objectKey(id, ".meta.json")
	hadPrevious := meta.LiveVideoSizeBytes > 0
	if err := s.backend.PutObject(ctx, liveKey, video.Data, video.MIMEType); err != nil {
		return Metadata{}, err
	}
	applyLiveVideoMetadata(&meta, video)
	encodedMeta, err := json.Marshal(meta)
	if err != nil {
		if !hadPrevious {
			_ = s.backend.DeleteObject(ctx, liveKey)
		}
		return Metadata{}, fmt.Errorf("marshal attachment metadata: %w", err)
	}
	if err := s.backend.PutObject(ctx, metaKey, encodedMeta, "application/json"); err != nil {
		if !hadPrevious {
			_ = s.backend.DeleteObject(ctx, liveKey)
		}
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
	if isExpiredAt(meta, s.opts.Now(), s.RetentionTTL()) {
		return Metadata{}, ErrExpired
	}
	return meta, nil
}

func (s *ObjectStore) Open(ctx context.Context, id string, variant Variant) (Metadata, io.ReadCloser, error) {
	meta, err := s.GetMetadata(ctx, id)
	if err != nil {
		return Metadata{}, nil, err
	}
	suffix := ".orig"
	switch variant {
	case VariantThumb:
		if meta.Encrypted {
			return Metadata{}, nil, ErrVariantUnavailable
		}
		suffix = ".thumb"
	case VariantLiveVideo:
		if meta.LiveVideoSizeBytes <= 0 {
			return Metadata{}, nil, ErrVariantUnavailable
		}
		suffix = ".live"
	}
	key, err := s.objectKey(id, suffix)
	if err != nil {
		return Metadata{}, nil, err
	}
	rc, err := s.backend.GetObject(ctx, key)
	if err != nil {
		if variant == VariantLiveVideo && errors.Is(err, ErrNotFound) {
			return Metadata{}, nil, ErrVariantUnavailable
		}
		return Metadata{}, nil, err
	}
	return meta, rc, nil
}

// OpenRange streams an inclusive byte range [start, end] using RangeObjectBackend when
// implemented, or falls back to bounded in-memory buffering capped by opts.LiveVideoMaxBytes.
func (s *ObjectStore) OpenRange(ctx context.Context, id string, variant Variant, start, end int64) (Metadata, io.ReadCloser, int64, error) {
	meta, err := s.GetMetadata(ctx, id)
	if err != nil {
		return Metadata{}, nil, 0, err
	}
	suffix := ".orig"
	expectedSize := meta.SizeBytes
	switch variant {
	case VariantThumb:
		if meta.Encrypted {
			return Metadata{}, nil, 0, ErrVariantUnavailable
		}
		suffix = ".thumb"
		expectedSize = meta.ThumbSizeBytes
	case VariantLiveVideo:
		if meta.LiveVideoSizeBytes <= 0 {
			return Metadata{}, nil, 0, ErrVariantUnavailable
		}
		suffix = ".live"
		expectedSize = meta.LiveVideoSizeBytes
	}
	if start < 0 || (end >= 0 && end < start) {
		return meta, nil, expectedSize, ErrRangeNotSatisfiable
	}
	key, err := s.objectKey(id, suffix)
	if err != nil {
		return Metadata{}, nil, 0, err
	}
	if rb, ok := s.backend.(RangeObjectBackend); ok {
		rc, total, err := rb.GetObjectRange(ctx, key, start, end)
		if err != nil {
			if variant == VariantLiveVideo && errors.Is(err, ErrNotFound) {
				return Metadata{}, nil, 0, ErrVariantUnavailable
			}
			return Metadata{}, nil, total, err
		}
		if total <= 0 && expectedSize > 0 {
			total = expectedSize
		}
		return meta, rc, total, nil
	}

	// Fallback for custom ObjectBackend implementations without RangeObjectBackend:
	// bounded in-memory buffering capped by LiveVideoMaxBytes (default 15 MiB).
	capBytes := s.opts.LiveVideoMaxBytes
	if capBytes <= 0 {
		capBytes = DefaultLiveVideoMaxBytes
	}
	rc, err := s.backend.GetObject(ctx, key)
	if err != nil {
		if variant == VariantLiveVideo && errors.Is(err, ErrNotFound) {
			return Metadata{}, nil, 0, ErrVariantUnavailable
		}
		return Metadata{}, nil, 0, err
	}
	defer func() { _ = rc.Close() }()
	buf, err := io.ReadAll(io.LimitReader(rc, capBytes+1))
	if err != nil {
		return Metadata{}, nil, 0, err
	}
	if int64(len(buf)) > capBytes {
		return Metadata{}, nil, 0, ErrTooLarge
	}
	total := int64(len(buf))
	if start >= total {
		return meta, nil, total, ErrRangeNotSatisfiable
	}
	if end >= total {
		end = total - 1
	}
	return meta, bytesReadSeekCloser{bytes.NewReader(buf[start : end+1])}, total, nil
}

func (s *ObjectStore) ValidateForMessage(ctx context.Context, req BindRequest) error {
	now := s.opts.Now()
	retentionTTL := s.RetentionTTL()
	for _, id := range req.AttachmentIDs {
		meta, err := s.loadMeta(ctx, id)
		if err != nil {
			return err
		}
		if err := validateBindCompatibility(meta, req, now, retentionTTL); err != nil {
			return err
		}
	}
	return nil
}

func (s *ObjectStore) BindMessage(ctx context.Context, req BindRequest) error {
	now := s.opts.Now()
	retentionTTL := s.RetentionTTL()
	metas := make([]Metadata, 0, len(req.AttachmentIDs))
	for _, id := range req.AttachmentIDs {
		meta, err := s.loadMeta(ctx, id)
		if err != nil {
			return err
		}
		if err := validateBindCompatibility(meta, req, now, retentionTTL); err != nil {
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
		applyBoundExpiry(&meta, now, retentionTTL)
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
	for _, suffix := range []string{".meta.json", ".orig", ".thumb", ".live"} {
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
	removed, _, err := s.CleanupOrphansWithBytes(ctx, now)
	return removed, err
}

func (s *ObjectStore) CleanupOrphansWithBytes(ctx context.Context, now time.Time) (int, int64, error) {
	if now.IsZero() {
		now = s.opts.Now()
	}
	retentionTTL := s.RetentionTTL()
	keys, err := s.backend.ListKeys(ctx, s.prefix)
	if err != nil {
		return 0, 0, err
	}
	removed := 0
	var freedBytes int64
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
		if isExpiredAt(meta, now, retentionTTL) {
			if err := s.Delete(ctx, id); err == nil {
				removed++
				freedBytes += metaChargedBytes(meta)
			}
		}
	}
	return removed, freedBytes, nil
}

// Stats returns privacy-safe aggregate storage counts and byte totals for ObjectStore.
func (s *ObjectStore) Stats(ctx context.Context) (Stats, error) {
	if err := ctx.Err(); err != nil {
		return Stats{}, err
	}
	now := s.opts.Now()
	retentionTTL := s.RetentionTTL()
	stats := newEmptyStats("s3", s.opts)

	keys, err := s.backend.ListKeys(ctx, s.prefix)
	if err != nil {
		return Stats{}, err
	}
	seen := make(map[string]struct{})
	for _, key := range keys {
		if err := ctx.Err(); err != nil {
			return Stats{}, err
		}
		if !strings.HasSuffix(key, ".meta.json") {
			continue
		}
		name := strings.TrimPrefix(key, s.prefix)
		id := strings.TrimSuffix(name, ".meta.json")
		if !IsValidID(id) {
			continue
		}
		if _, dup := seen[id]; dup {
			continue
		}
		seen[id] = struct{}{}

		meta, err := s.loadMeta(ctx, id)
		if err != nil {
			continue
		}
		if isExpiredAt(meta, now, retentionTTL) {
			continue
		}
		accumulateMetaStats(&stats, meta, false)
	}
	return stats, nil
}

// Cleaner periodically sweeps expired orphan attachments from a Store.
type Cleaner struct {
	store    Store
	interval time.Duration
	now      func() time.Time
	logger   *slog.Logger
	metrics  *observability.Metrics
	onSweep  func(removed int, freedBytes int64, sweptAt time.Time)
}

// SetMetrics registers an optional panic metrics registry for background sweeps.
func (c *Cleaner) SetMetrics(m *observability.Metrics) {
	if c == nil {
		return
	}
	c.metrics = m
}

// SetOnSweep registers an optional callback invoked after each successful sweep pass.
func (c *Cleaner) SetOnSweep(fn func(removed int, freedBytes int64, sweptAt time.Time)) {
	if c == nil {
		return
	}
	c.onSweep = fn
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
	sweptAt := c.now().UTC()
	var (
		removed    int
		freedBytes int64
		err        error
	)
	if bc, ok := c.store.(SweepBytesCleaner); ok {
		removed, freedBytes, err = bc.CleanupOrphansWithBytes(ctx, sweptAt)
	} else {
		removed, err = c.store.CleanupOrphans(ctx, sweptAt)
	}
	if err != nil {
		c.logger.Warn("attachment cleanup sweep failed", "error", "attachment cleanup error")
		return 0
	}
	if removed > 0 {
		c.logger.Info("attachment cleanup sweep removed expired attachments", "purged_attachments", removed, "freed_bytes", freedBytes)
	}
	if c.onSweep != nil {
		c.onSweep(removed, freedBytes, sweptAt)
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
			observability.RecoverPanic(c.logger, c.metrics, "attachment_cleaner", func() {
				c.Sweep(ctx)
			})
		}
	}
}
