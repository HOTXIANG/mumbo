package sqlstore

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/acl"
)

// ACLStore implements acl.Store backed by SQLite or PostgreSQL.
type ACLStore struct {
	db      *sql.DB
	dialect Dialect
	now     func() time.Time
}

// NewACLStore constructs a SQL-backed acl.Store.
func NewACLStore(db *sql.DB, dialect Dialect, now func() time.Time) *ACLStore {
	if now == nil {
		now = func() time.Time { return time.Now().UTC() }
	}
	return &ACLStore{
		db:      db,
		dialect: dialect,
		now:     func() time.Time { return now().UTC() },
	}
}

// Compile-time interface check.
var _ acl.Store = (*ACLStore)(nil)

// Get returns the stored ACL for channelID, or (DefaultChannelACL(channelID), false, nil) if unset.
func (s *ACLStore) Get(ctx context.Context, channelID string) (acl.ChannelACL, bool, error) {
	id := strings.TrimSpace(channelID)
	if id == "" {
		return acl.ChannelACL{}, false, fmt.Errorf("%w: channel_id is required", acl.ErrInvalidInput)
	}

	var (
		inherit      bool
		rulesJSON    string
		version      int64
		updatedAtRaw string
	)
	err := s.db.QueryRowContext(ctx, s.dialect.Rebind(`
		SELECT inherit_parent_acl, rules_json, version, updated_at
		FROM channel_acls
		WHERE channel_id = ?
	`), id).Scan(&inherit, &rulesJSON, &version, &updatedAtRaw)
	if errors.Is(err, sql.ErrNoRows) {
		return acl.DefaultChannelACL(id), false, nil
	}
	if err != nil {
		return acl.ChannelACL{}, false, fmt.Errorf("query channel acl %q: %w", id, err)
	}

	var rules []acl.Rule
	if err := json.Unmarshal([]byte(rulesJSON), &rules); err != nil {
		return acl.ChannelACL{}, false, fmt.Errorf("decode channel acl %q rules: %w", id, err)
	}
	if rules == nil {
		rules = []acl.Rule{}
	}
	updatedAt, err := parseTime(updatedAtRaw)
	if err != nil {
		return acl.ChannelACL{}, false, err
	}

	return acl.ChannelACL{
		ChannelID:        id,
		InheritParentACL: inherit,
		Rules:            rules,
		Version:          version,
		UpdatedAt:        updatedAt,
	}, true, nil
}

// List returns a snapshot map of all explicitly configured channel ACLs.
func (s *ACLStore) List(ctx context.Context) (map[string]acl.ChannelACL, error) {
	rows, err := s.db.QueryContext(ctx, `
		SELECT channel_id, inherit_parent_acl, rules_json, version, updated_at
		FROM channel_acls
		ORDER BY channel_id ASC
	`)
	if err != nil {
		return nil, fmt.Errorf("list channel acls: %w", err)
	}
	defer func() { _ = rows.Close() }()

	out := make(map[string]acl.ChannelACL)
	for rows.Next() {
		var (
			id           string
			inherit      bool
			rulesJSON    string
			version      int64
			updatedAtRaw string
		)
		if err := rows.Scan(&id, &inherit, &rulesJSON, &version, &updatedAtRaw); err != nil {
			return nil, fmt.Errorf("scan channel acl: %w", err)
		}
		var rules []acl.Rule
		if err := json.Unmarshal([]byte(rulesJSON), &rules); err != nil {
			return nil, fmt.Errorf("decode channel acl %q rules: %w", id, err)
		}
		if rules == nil {
			rules = []acl.Rule{}
		}
		updatedAt, err := parseTime(updatedAtRaw)
		if err != nil {
			return nil, err
		}
		out[id] = acl.ChannelACL{
			ChannelID:        id,
			InheritParentACL: inherit,
			Rules:            rules,
			Version:          version,
			UpdatedAt:        updatedAt,
		}
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("iterate channel acls: %w", err)
	}
	return out, nil
}

// Put validates and atomically replaces the ACL for a channel with optional
// optimistic concurrency control.
func (s *ACLStore) Put(ctx context.Context, input acl.PutInput) (acl.ChannelACL, error) {
	id := strings.TrimSpace(input.ChannelID)
	if id == "" {
		return acl.ChannelACL{}, fmt.Errorf("%w: channel_id is required", acl.ErrInvalidInput)
	}
	if input.ExpectedVersion < 0 {
		return acl.ChannelACL{}, fmt.Errorf("%w: expected version must be non-negative", acl.ErrInvalidInput)
	}
	rules, err := acl.NormalizeAndValidateRules(input.Rules)
	if err != nil {
		return acl.ChannelACL{}, err
	}
	if rules == nil {
		rules = []acl.Rule{}
	}
	rulesBytes, err := json.Marshal(rules)
	if err != nil {
		return acl.ChannelACL{}, fmt.Errorf("encode acl rules: %w", err)
	}

	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return acl.ChannelACL{}, fmt.Errorf("begin acl put tx: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	var currentVersion int64
	exists := true
	err = tx.QueryRowContext(ctx, s.dialect.Rebind(`SELECT version FROM channel_acls WHERE channel_id = ?`), id).Scan(&currentVersion)
	if errors.Is(err, sql.ErrNoRows) {
		exists = false
		currentVersion = 0
	} else if err != nil {
		return acl.ChannelACL{}, fmt.Errorf("query current acl version: %w", err)
	}

	if input.ExpectedVersion > 0 {
		if !exists || currentVersion != input.ExpectedVersion {
			return acl.ChannelACL{}, fmt.Errorf("%w: expected version %d, current version %d", acl.ErrConflict, input.ExpectedVersion, currentVersion)
		}
	}

	nextVersion := int64(1)
	if exists && currentVersion > 0 {
		nextVersion = currentVersion + 1
	}
	now := s.now()

	if _, err := tx.ExecContext(ctx, s.dialect.Rebind(`
		INSERT INTO channel_acls (channel_id, inherit_parent_acl, rules_json, version, updated_at)
		VALUES (?, ?, ?, ?, ?)
		ON CONFLICT(channel_id) DO UPDATE SET
			inherit_parent_acl = excluded.inherit_parent_acl,
			rules_json = excluded.rules_json,
			version = excluded.version,
			updated_at = excluded.updated_at
	`), id, input.InheritParentACL, string(rulesBytes), nextVersion, formatTime(now)); err != nil {
		return acl.ChannelACL{}, fmt.Errorf("upsert channel acl %q: %w", id, err)
	}

	if err := tx.Commit(); err != nil {
		return acl.ChannelACL{}, fmt.Errorf("commit acl put tx: %w", err)
	}

	return acl.ChannelACL{
		ChannelID:        id,
		InheritParentACL: input.InheritParentACL,
		Rules:            rules,
		Version:          nextVersion,
		UpdatedAt:        now,
	}, nil
}

// Delete removes any stored ACL configuration for channelID (idempotent).
func (s *ACLStore) Delete(ctx context.Context, channelID string) error {
	id := strings.TrimSpace(channelID)
	if id == "" {
		return nil
	}
	if _, err := s.db.ExecContext(ctx, s.dialect.Rebind(`DELETE FROM channel_acls WHERE channel_id = ?`), id); err != nil {
		return fmt.Errorf("delete channel acl %q: %w", id, err)
	}
	return nil
}
