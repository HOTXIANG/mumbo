package audit

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/events"
)

const (
	// DefaultQueryLimit is the default page size for Query.
	DefaultQueryLimit = 50
	// MaxQueryLimit is the maximum page size accepted by Query.
	MaxQueryLimit = 200
	// DefaultMaxInMemoryEntries caps retained entries in RAM while JSONL stores
	// continue appending durably on disk.
	DefaultMaxInMemoryEntries = 10000
	// ActionAdminUserBioReset is the audit action recorded when a moderator/admin
	// resets a target user's bio via DELETE /api/v1/admin/users/{id}/bio.
	ActionAdminUserBioReset = "admin.user.bio.reset"
	maxJSONLLineBytes       = 1 << 20 // 1 MiB
)

// ErrInvalidCursor is returned when a Query cursor cannot be resolved.
var ErrInvalidCursor = errors.New("invalid audit cursor")

// Entry represents a single redacted operator/control-plane audit record.
type Entry struct {
	ID        string         `json:"id"`
	Timestamp time.Time      `json:"timestamp"`
	Actor     string         `json:"actor"`
	Role      string         `json:"role"`
	Action    string         `json:"action"`
	Target    string         `json:"target"`
	Reason    string         `json:"reason,omitempty"`
	ClientIP  string         `json:"client_ip,omitempty"`
	Outcome   string         `json:"outcome"`
	Metadata  map[string]any `json:"metadata,omitempty"`
}

// Query filters audit entries returned newest-first with cursor pagination.
type Query struct {
	Actor  string
	Action string
	Target string
	Since  time.Time
	Until  time.Time
	Cursor string
	Limit  int
}

// Page holds a paginated slice of audit entries and optional continuation cursor.
type Page struct {
	Entries    []Entry `json:"entries"`
	NextCursor string  `json:"next_cursor,omitempty"`
}

// Store is the persistence contract for control-plane audit logs.
// Implementations include an in-memory adapter and a pure-Go append-only JSONL
// file adapter (CGO_ENABLED=0 safe), swappable for SQLite/PostgreSQL later.
type Store interface {
	Append(ctx context.Context, entry Entry) (Entry, error)
	Query(ctx context.Context, q Query) (Page, error)
	Close() error
}

// AdminBioResetRecord captures redacted fields for an admin target bio reset
// audit event. Raw bio content is intentionally never accepted or logged.
type AdminBioResetRecord struct {
	Actor            string
	Role             string
	TargetUserID     string
	Reason           string
	ClientIP         string
	HadBio           bool
	PreviousBioBytes int
}

// RecordAdminBioReset appends a redacted audit entry for DELETE /api/v1/admin/users/{id}/bio.
// It records only non-sensitive metadata (never raw bio text or credentials).
func RecordAdminBioReset(ctx context.Context, store Store, rec AdminBioResetRecord) (Entry, error) {
	if store == nil {
		return Entry{}, nil
	}
	return store.Append(ctx, Entry{
		Actor:    rec.Actor,
		Role:     rec.Role,
		Action:   ActionAdminUserBioReset,
		Target:   rec.TargetUserID,
		Reason:   rec.Reason,
		ClientIP: rec.ClientIP,
		Outcome:  "success",
		Metadata: map[string]any{
			"target_user_id":     rec.TargetUserID,
			"had_bio":            rec.HadBio,
			"previous_bio_bytes": rec.PreviousBioBytes,
			"bio_redacted":       true,
		},
	})
}

// MemoryStore is a thread-safe bounded in-memory audit store.
type MemoryStore struct {
	mu         sync.RWMutex
	maxEntries int
	nextSeq    uint64
	entries    []Entry
	now        func() time.Time
}

// NewMemoryStore constructs an in-memory audit store.
func NewMemoryStore() *MemoryStore {
	return NewMemoryStoreWithLimit(DefaultMaxInMemoryEntries)
}

// NewMemoryStoreWithLimit constructs an in-memory audit store with a custom cap.
func NewMemoryStoreWithLimit(maxEntries int) *MemoryStore {
	if maxEntries <= 0 {
		maxEntries = DefaultMaxInMemoryEntries
	}
	return &MemoryStore{
		maxEntries: maxEntries,
		nextSeq:    1,
		entries:    make([]Entry, 0),
		now:        func() time.Time { return time.Now().UTC() },
	}
}

// Append redacts and stores a new audit entry in memory.
func (s *MemoryStore) Append(ctx context.Context, entry Entry) (Entry, error) {
	if err := ctx.Err(); err != nil {
		return Entry{}, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()

	normalized := normalizeEntry(entry, s.nextSeq, s.now)
	s.nextSeq = advanceSeq(s.nextSeq, normalized.ID)
	s.entries = appendBounded(s.entries, normalized, s.maxEntries)
	return cloneEntry(normalized), nil
}

// Query returns matching audit entries in reverse chronological (newest-first) order.
func (s *MemoryStore) Query(ctx context.Context, q Query) (Page, error) {
	if err := ctx.Err(); err != nil {
		return Page{}, err
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	return queryEntries(s.entries, q)
}

// Close is a no-op for MemoryStore.
func (s *MemoryStore) Close() error {
	return nil
}

// JSONLStore is a pure-Go append-only JSON Lines file-backed audit store.
type JSONLStore struct {
	mu         sync.RWMutex
	path       string
	file       *os.File
	maxEntries int
	nextSeq    uint64
	entries    []Entry
	now        func() time.Time
	closed     bool
}

// NewJSONLStore opens or creates an append-only JSONL audit file at path and
// loads existing records into its query index.
func NewJSONLStore(path string) (*JSONLStore, error) {
	return NewJSONLStoreWithLimit(path, DefaultMaxInMemoryEntries)
}

// NewJSONLStoreWithLimit opens or creates an append-only JSONL audit file with
// a bounded in-memory query index cap.
func NewJSONLStoreWithLimit(path string, maxEntries int) (*JSONLStore, error) {
	cleanPath := strings.TrimSpace(path)
	if cleanPath == "" {
		return nil, errors.New("audit JSONL path must not be empty")
	}
	if maxEntries <= 0 {
		maxEntries = DefaultMaxInMemoryEntries
	}

	dir := filepath.Dir(cleanPath)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, fmt.Errorf("create audit directory: %w", err)
	}

	f, err := os.OpenFile(cleanPath, os.O_CREATE|os.O_RDWR|os.O_APPEND, 0o600)
	if err != nil {
		return nil, fmt.Errorf("open audit log file: %w", err)
	}

	store := &JSONLStore{
		path:       cleanPath,
		file:       f,
		maxEntries: maxEntries,
		nextSeq:    1,
		entries:    make([]Entry, 0),
		now:        func() time.Time { return time.Now().UTC() },
	}
	if err := store.loadExistingLocked(); err != nil {
		_ = f.Close()
		return nil, err
	}
	return store, nil
}

func (s *JSONLStore) loadExistingLocked() error {
	if _, err := s.file.Seek(0, io.SeekStart); err != nil {
		return fmt.Errorf("seek audit log file: %w", err)
	}

	reader := bufio.NewReaderSize(s.file, 64*1024)
	lineNum := 0
	for {
		line, err := readLineBounded(reader, maxJSONLLineBytes)
		if errors.Is(err, io.EOF) && len(line) == 0 {
			break
		}
		if err != nil && !errors.Is(err, io.EOF) {
			return fmt.Errorf("read audit log line %d: %w", lineNum+1, err)
		}
		lineNum++
		trimmed := bytes.TrimSpace(line)
		if len(trimmed) == 0 {
			if errors.Is(err, io.EOF) {
				break
			}
			continue
		}
		var entry Entry
		if err := json.Unmarshal(trimmed, &entry); err != nil {
			return fmt.Errorf("parse audit log line %d: %w", lineNum, err)
		}
		// Ensure loaded entries are always redacted in memory even if externally edited.
		entry = normalizeEntry(entry, s.nextSeq, s.now)
		s.nextSeq = advanceSeq(s.nextSeq, entry.ID)
		s.entries = appendBounded(s.entries, entry, s.maxEntries)
		if errors.Is(err, io.EOF) {
			break
		}
	}

	// Ensure subsequent writes append at EOF.
	if _, err := s.file.Seek(0, io.SeekEnd); err != nil {
		return fmt.Errorf("seek audit log EOF: %w", err)
	}
	return nil
}

func readLineBounded(r *bufio.Reader, maxBytes int) ([]byte, error) {
	var buf []byte
	for {
		fragment, err := r.ReadSlice('\n')
		buf = append(buf, fragment...)
		if len(buf) > maxBytes {
			return nil, fmt.Errorf("line exceeds %d bytes", maxBytes)
		}
		if !errors.Is(err, bufio.ErrBufferFull) {
			return buf, err
		}
	}
}

// Append redacts, appends a JSON line, fsyncs the file, and updates the index.
func (s *JSONLStore) Append(ctx context.Context, entry Entry) (Entry, error) {
	if err := ctx.Err(); err != nil {
		return Entry{}, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()

	if s.closed {
		return Entry{}, errors.New("audit store is closed")
	}

	normalized := normalizeEntry(entry, s.nextSeq, s.now)
	encoded, err := json.Marshal(normalized)
	if err != nil {
		return Entry{}, fmt.Errorf("marshal audit entry: %w", err)
	}
	encoded = append(encoded, '\n')

	if _, err := s.file.Write(encoded); err != nil {
		return Entry{}, fmt.Errorf("write audit entry: %w", err)
	}
	if err := s.file.Sync(); err != nil {
		return Entry{}, fmt.Errorf("sync audit log: %w", err)
	}

	s.nextSeq = advanceSeq(s.nextSeq, normalized.ID)
	s.entries = appendBounded(s.entries, normalized, s.maxEntries)
	return cloneEntry(normalized), nil
}

// Query returns matching audit entries in reverse chronological (newest-first) order.
func (s *JSONLStore) Query(ctx context.Context, q Query) (Page, error) {
	if err := ctx.Err(); err != nil {
		return Page{}, err
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	return queryEntries(s.entries, q)
}

// Close closes the underlying JSONL file handle.
func (s *JSONLStore) Close() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return nil
	}
	s.closed = true
	if s.file != nil {
		return s.file.Close()
	}
	return nil
}

func normalizeEntry(entry Entry, nextSeq uint64, now func() time.Time) Entry {
	id := strings.TrimSpace(entry.ID)
	if id == "" {
		id = strconv.FormatUint(nextSeq, 10)
	}
	ts := entry.Timestamp
	if ts.IsZero() {
		ts = now().UTC()
	} else {
		ts = ts.UTC()
	}
	outcome := events.RedactString(strings.TrimSpace(entry.Outcome))
	if outcome == "" {
		outcome = "success"
	}
	return Entry{
		ID:        id,
		Timestamp: ts,
		Actor:     events.RedactString(strings.TrimSpace(entry.Actor)),
		Role:      events.RedactString(strings.TrimSpace(entry.Role)),
		Action:    events.RedactString(strings.TrimSpace(entry.Action)),
		Target:    events.RedactString(strings.TrimSpace(entry.Target)),
		Reason:    events.RedactString(strings.TrimSpace(entry.Reason)),
		ClientIP:  events.RedactString(strings.TrimSpace(entry.ClientIP)),
		Outcome:   outcome,
		Metadata:  events.RedactMap(entry.Metadata),
	}
}

func advanceSeq(current uint64, id string) uint64 {
	if parsed, err := strconv.ParseUint(id, 10, 64); err == nil && parsed >= current {
		return parsed + 1
	}
	return current + 1
}

func appendBounded(entries []Entry, entry Entry, maxEntries int) []Entry {
	if len(entries) >= maxEntries {
		copy(entries, entries[1:])
		entries[len(entries)-1] = entry
		return entries
	}
	return append(entries, entry)
}

func cloneEntry(entry Entry) Entry {
	if len(entry.Metadata) > 0 {
		entry.Metadata = events.CloneMap(entry.Metadata)
	}
	return entry
}

func queryEntries(entries []Entry, q Query) (Page, error) {
	limit := q.Limit
	if limit <= 0 {
		limit = DefaultQueryLimit
	}
	if limit > MaxQueryLimit {
		limit = MaxQueryLimit
	}

	actorFilter := strings.TrimSpace(q.Actor)
	actionFilter := strings.TrimSpace(q.Action)
	targetFilter := strings.TrimSpace(q.Target)
	cursor := strings.TrimSpace(q.Cursor)

	startIdx := len(entries) - 1
	if cursor != "" {
		found := -1
		for i := len(entries) - 1; i >= 0; i-- {
			if entries[i].ID == cursor {
				found = i
				break
			}
		}
		if found < 0 {
			return Page{}, ErrInvalidCursor
		}
		startIdx = found - 1
	}

	results := make([]Entry, 0, min(limit, max(startIdx+1, 0)))
	hasMore := false

	for i := startIdx; i >= 0; i-- {
		e := entries[i]
		if actorFilter != "" && e.Actor != actorFilter {
			continue
		}
		if actionFilter != "" && e.Action != actionFilter {
			continue
		}
		if targetFilter != "" && e.Target != targetFilter {
			continue
		}
		if !q.Since.IsZero() && e.Timestamp.Before(q.Since) {
			continue
		}
		if !q.Until.IsZero() && e.Timestamp.After(q.Until) {
			continue
		}
		if len(results) >= limit {
			hasMore = true
			break
		}
		results = append(results, cloneEntry(e))
	}

	page := Page{Entries: results}
	if hasMore && len(results) > 0 {
		page.NextCursor = results[len(results)-1].ID
	}
	return page, nil
}
