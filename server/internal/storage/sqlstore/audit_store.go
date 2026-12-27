package sqlstore

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/audit"
	"github.com/mumbo-org/mumbo/server/internal/events"
)

// AuditStore implements audit.Store backed by SQLite or PostgreSQL.
type AuditStore struct {
	db      *sql.DB
	dialect Dialect
	now     func() time.Time

	mu     sync.RWMutex
	closed bool
}

// NewAuditStore constructs a SQL-backed audit.Store.
func NewAuditStore(db *sql.DB, dialect Dialect, now func() time.Time) *AuditStore {
	if now == nil {
		now = func() time.Time { return time.Now().UTC() }
	}
	return &AuditStore{
		db:      db,
		dialect: dialect,
		now:     func() time.Time { return now().UTC() },
	}
}

// Compile-time interface check.
var _ audit.Store = (*AuditStore)(nil)

func normalizeAuditEntry(entry audit.Entry, now func() time.Time) audit.Entry {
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
	return audit.Entry{
		ID:        strings.TrimSpace(entry.ID),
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

// Append redacts and inserts a new audit entry.
func (s *AuditStore) Append(ctx context.Context, entry audit.Entry) (audit.Entry, error) {
	if err := ctx.Err(); err != nil {
		return audit.Entry{}, err
	}
	s.mu.RLock()
	closed := s.closed
	s.mu.RUnlock()
	if closed {
		return audit.Entry{}, errors.New("audit store is closed")
	}

	normalized := normalizeAuditEntry(entry, s.now)
	var metaJSON string
	if len(normalized.Metadata) > 0 {
		raw, err := json.Marshal(normalized.Metadata)
		if err != nil {
			return audit.Entry{}, fmt.Errorf("encode audit metadata: %w", err)
		}
		metaJSON = string(raw)
	}

	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return audit.Entry{}, fmt.Errorf("begin audit append tx: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	if normalized.ID == "" {
		// Assign sequential numeric ID matching MemoryStore/JSONLStore behavior.
		var maxSeq int64
		if err := tx.QueryRowContext(ctx, `SELECT COALESCE(MAX(seq), 0) FROM audit_entries`).Scan(&maxSeq); err != nil {
			return audit.Entry{}, fmt.Errorf("query audit max seq: %w", err)
		}
		normalized.ID = strconv.FormatInt(maxSeq+1, 10)
	}

	if _, err := tx.ExecContext(ctx, s.dialect.Rebind(`
		INSERT INTO audit_entries (
			id, timestamp, actor, role, action, target, reason, client_ip, outcome, metadata_json
		) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
	`),
		normalized.ID,
		formatTime(normalized.Timestamp),
		normalized.Actor,
		normalized.Role,
		normalized.Action,
		normalized.Target,
		normalized.Reason,
		normalized.ClientIP,
		normalized.Outcome,
		metaJSON,
	); err != nil {
		return audit.Entry{}, fmt.Errorf("insert audit entry: %w", err)
	}

	if err := tx.Commit(); err != nil {
		return audit.Entry{}, fmt.Errorf("commit audit append tx: %w", err)
	}
	if len(normalized.Metadata) > 0 {
		normalized.Metadata = events.CloneMap(normalized.Metadata)
	}
	return normalized, nil
}

// Query returns matching audit entries in reverse chronological (newest-first) order.
func (s *AuditStore) Query(ctx context.Context, q audit.Query) (audit.Page, error) {
	if err := ctx.Err(); err != nil {
		return audit.Page{}, err
	}

	limit := q.Limit
	if limit <= 0 {
		limit = audit.DefaultQueryLimit
	}
	if limit > audit.MaxQueryLimit {
		limit = audit.MaxQueryLimit
	}

	var (
		where []string
		args  []any
	)

	if cursor := strings.TrimSpace(q.Cursor); cursor != "" {
		var cursorSeq int64
		err := s.db.QueryRowContext(ctx, s.dialect.Rebind(`SELECT seq FROM audit_entries WHERE id = ?`), cursor).Scan(&cursorSeq)
		if errors.Is(err, sql.ErrNoRows) {
			return audit.Page{}, audit.ErrInvalidCursor
		}
		if err != nil {
			return audit.Page{}, fmt.Errorf("resolve audit cursor: %w", err)
		}
		where = append(where, "seq < ?")
		args = append(args, cursorSeq)
	}

	if actor := strings.TrimSpace(q.Actor); actor != "" {
		where = append(where, "actor = ?")
		args = append(args, actor)
	}
	if action := strings.TrimSpace(q.Action); action != "" {
		where = append(where, "action = ?")
		args = append(args, action)
	}
	if target := strings.TrimSpace(q.Target); target != "" {
		where = append(where, "target = ?")
		args = append(args, target)
	}

	querySQL := `SELECT id, timestamp, actor, role, action, target, reason, client_ip, outcome, metadata_json FROM audit_entries`
	if len(where) > 0 {
		querySQL += " WHERE " + strings.Join(where, " AND ")
	}
	querySQL += " ORDER BY seq DESC"

	rows, err := s.db.QueryContext(ctx, s.dialect.Rebind(querySQL), args...)
	if err != nil {
		return audit.Page{}, fmt.Errorf("query audit entries: %w", err)
	}
	defer func() { _ = rows.Close() }()

	results := make([]audit.Entry, 0, limit)
	hasMore := false

	for rows.Next() {
		var (
			e        audit.Entry
			tsRaw    string
			metaJSON string
		)
		if err := rows.Scan(
			&e.ID,
			&tsRaw,
			&e.Actor,
			&e.Role,
			&e.Action,
			&e.Target,
			&e.Reason,
			&e.ClientIP,
			&e.Outcome,
			&metaJSON,
		); err != nil {
			return audit.Page{}, fmt.Errorf("scan audit entry: %w", err)
		}
		ts, err := parseTime(tsRaw)
		if err != nil {
			return audit.Page{}, fmt.Errorf("parse audit %q timestamp: %w", e.ID, err)
		}
		e.Timestamp = ts

		if !q.Since.IsZero() && e.Timestamp.Before(q.Since) {
			continue
		}
		if !q.Until.IsZero() && e.Timestamp.After(q.Until) {
			continue
		}

		if strings.TrimSpace(metaJSON) != "" {
			var meta map[string]any
			if err := json.Unmarshal([]byte(metaJSON), &meta); err != nil {
				return audit.Page{}, fmt.Errorf("decode audit %q metadata: %w", e.ID, err)
			}
			e.Metadata = meta
		}

		if len(results) >= limit {
			hasMore = true
			break
		}
		results = append(results, e)
	}
	if err := rows.Err(); err != nil {
		return audit.Page{}, fmt.Errorf("iterate audit entries: %w", err)
	}

	page := audit.Page{Entries: results}
	if hasMore && len(results) > 0 {
		page.NextCursor = results[len(results)-1].ID
	}
	return page, nil
}

// Close marks the AuditStore closed without closing the shared *sql.DB.
func (s *AuditStore) Close() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.closed = true
	return nil
}
