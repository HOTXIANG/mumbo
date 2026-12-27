package sqlstore

import (
	"context"
	"crypto/rand"
	"database/sql"
	"encoding/hex"
	"errors"
	"fmt"
	"net/netip"
	"sort"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/mumbo-org/mumbo/server/internal/policy"
)

const banIDBytes = 12

// PolicyStore implements policy.Store backed by SQLite or PostgreSQL.
type PolicyStore struct {
	db      *sql.DB
	dialect Dialect
	now     func() time.Time
}

// NewPolicyStore constructs a SQL-backed policy.Store.
func NewPolicyStore(db *sql.DB, dialect Dialect, now func() time.Time) *PolicyStore {
	if now == nil {
		now = func() time.Time { return time.Now().UTC() }
	}
	return &PolicyStore{
		db:      db,
		dialect: dialect,
		now:     func() time.Time { return now().UTC() },
	}
}

// Compile-time interface check.
var _ policy.Store = (*PolicyStore)(nil)

func generateBanID() (string, error) {
	buf := make([]byte, banIDBytes)
	if _, err := rand.Read(buf); err != nil {
		return "", err
	}
	return "ban-" + hex.EncodeToString(buf), nil
}

func validateIdentityOptional(identity string) error {
	if identity == "" {
		return nil
	}
	if utf8.RuneCountInString(identity) > policy.MaxIdentityLength {
		return fmt.Errorf("%w: identity exceeds maximum length", policy.ErrInvalidInput)
	}
	return nil
}

func isBanExpired(expiresAt *time.Time, now time.Time) bool {
	if expiresAt == nil {
		return false
	}
	return !expiresAt.After(now)
}

func scanBan(scanner interface {
	Scan(dest ...any) error
}) (policy.Ban, error) {
	var (
		b          policy.Ban
		expiresRaw sql.NullString
		createdRaw string
		updatedRaw string
	)
	if err := scanner.Scan(
		&b.ID,
		&b.Identity,
		&b.IPCIDR,
		&b.Reason,
		&expiresRaw,
		&b.Version,
		&b.CreatedBy,
		&createdRaw,
		&updatedRaw,
	); err != nil {
		return policy.Ban{}, err
	}
	if expiresRaw.Valid && strings.TrimSpace(expiresRaw.String) != "" {
		ts, err := parseTime(expiresRaw.String)
		if err != nil {
			return policy.Ban{}, fmt.Errorf("parse ban %q expires_at: %w", b.ID, err)
		}
		b.ExpiresAt = &ts
	}
	createdAt, err := parseTime(createdRaw)
	if err != nil {
		return policy.Ban{}, fmt.Errorf("parse ban %q created_at: %w", b.ID, err)
	}
	updatedAt, err := parseTime(updatedRaw)
	if err != nil {
		return policy.Ban{}, fmt.Errorf("parse ban %q updated_at: %w", b.ID, err)
	}
	b.CreatedAt = createdAt
	b.UpdatedAt = updatedAt
	return b, nil
}

// ListBans returns bans in deterministic order (created_at asc, id asc).
func (s *PolicyStore) ListBans(ctx context.Context, includeExpired bool) ([]policy.Ban, error) {
	rows, err := s.db.QueryContext(ctx, `
		SELECT id, identity, ip_cidr, reason, expires_at, version, created_by, created_at, updated_at
		FROM policy_bans
		ORDER BY created_at ASC, id ASC
	`)
	if err != nil {
		return nil, fmt.Errorf("list policy bans: %w", err)
	}
	defer func() { _ = rows.Close() }()

	now := s.now()
	out := make([]policy.Ban, 0)
	for rows.Next() {
		b, err := scanBan(rows)
		if err != nil {
			return nil, err
		}
		if !includeExpired && isBanExpired(b.ExpiresAt, now) {
			continue
		}
		out = append(out, b)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("iterate policy bans: %w", err)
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
func (s *PolicyStore) GetBan(ctx context.Context, id string) (policy.Ban, error) {
	id = strings.TrimSpace(id)
	if id == "" {
		return policy.Ban{}, policy.ErrNotFound
	}
	b, err := scanBan(s.db.QueryRowContext(ctx, s.dialect.Rebind(`
		SELECT id, identity, ip_cidr, reason, expires_at, version, created_by, created_at, updated_at
		FROM policy_bans
		WHERE id = ?
	`), id))
	if errors.Is(err, sql.ErrNoRows) {
		return policy.Ban{}, policy.ErrNotFound
	}
	if err != nil {
		return policy.Ban{}, fmt.Errorf("get policy ban %q: %w", id, err)
	}
	return b, nil
}

// CreateBan validates and atomically persists a new ban rule.
func (s *PolicyStore) CreateBan(ctx context.Context, input policy.CreateBanInput) (policy.Ban, error) {
	identity := strings.TrimSpace(input.Identity)
	reason := strings.TrimSpace(input.Reason)
	createdBy := strings.TrimSpace(input.CreatedBy)
	if err := validateIdentityOptional(identity); err != nil {
		return policy.Ban{}, err
	}
	if utf8.RuneCountInString(reason) > policy.MaxReasonLength {
		return policy.Ban{}, fmt.Errorf("%w: reason exceeds maximum length", policy.ErrInvalidInput)
	}

	var canonicalCIDR string
	if rawCIDR := strings.TrimSpace(input.IPCIDR); rawCIDR != "" {
		p, err := policy.ParseIPCIDR(rawCIDR)
		if err != nil {
			return policy.Ban{}, err
		}
		canonicalCIDR = p.String()
	}

	if identity == "" && canonicalCIDR == "" {
		return policy.Ban{}, fmt.Errorf("%w: at least one of identity or ip_cidr is required", policy.ErrInvalidInput)
	}

	id, err := generateBanID()
	if err != nil {
		return policy.Ban{}, fmt.Errorf("generate ban id: %w", err)
	}

	var (
		expiresAt *time.Time
		expiresDB sql.NullString
	)
	if input.ExpiresAt != nil {
		t := input.ExpiresAt.UTC()
		expiresAt = &t
		expiresDB = sql.NullString{String: formatTime(t), Valid: true}
	}

	now := s.now()
	ban := policy.Ban{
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

	if _, err := s.db.ExecContext(ctx, s.dialect.Rebind(`
		INSERT INTO policy_bans (
			id, identity, ip_cidr, reason, expires_at, version, created_by, created_at, updated_at
		) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
	`),
		ban.ID,
		ban.Identity,
		ban.IPCIDR,
		ban.Reason,
		expiresDB,
		ban.Version,
		ban.CreatedBy,
		formatTime(ban.CreatedAt),
		formatTime(ban.UpdatedAt),
	); err != nil {
		return policy.Ban{}, fmt.Errorf("insert policy ban: %w", err)
	}

	return ban, nil
}

// UpdateBan applies a partial update to an existing ban with optional optimistic locking.
func (s *PolicyStore) UpdateBan(ctx context.Context, id string, input policy.UpdateBanInput) (policy.Ban, error) {
	id = strings.TrimSpace(id)
	if id == "" {
		return policy.Ban{}, policy.ErrNotFound
	}

	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return policy.Ban{}, fmt.Errorf("begin update ban tx: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	existing, err := scanBan(tx.QueryRowContext(ctx, s.dialect.Rebind(`
		SELECT id, identity, ip_cidr, reason, expires_at, version, created_by, created_at, updated_at
		FROM policy_bans
		WHERE id = ?
	`), id))
	if errors.Is(err, sql.ErrNoRows) {
		return policy.Ban{}, policy.ErrNotFound
	}
	if err != nil {
		return policy.Ban{}, fmt.Errorf("load ban for update: %w", err)
	}

	if input.ExpectedVersion > 0 && existing.Version != input.ExpectedVersion {
		return policy.Ban{}, fmt.Errorf("%w: expected version %d, current version %d", policy.ErrConflict, input.ExpectedVersion, existing.Version)
	}

	updated := existing
	if input.Identity != nil {
		identity := strings.TrimSpace(*input.Identity)
		if err := validateIdentityOptional(identity); err != nil {
			return policy.Ban{}, err
		}
		updated.Identity = identity
	}

	if input.IPCIDR != nil {
		rawCIDR := strings.TrimSpace(*input.IPCIDR)
		if rawCIDR == "" {
			updated.IPCIDR = ""
		} else {
			p, err := policy.ParseIPCIDR(rawCIDR)
			if err != nil {
				return policy.Ban{}, err
			}
			updated.IPCIDR = p.String()
		}
	}

	if input.Reason != nil {
		reason := strings.TrimSpace(*input.Reason)
		if utf8.RuneCountInString(reason) > policy.MaxReasonLength {
			return policy.Ban{}, fmt.Errorf("%w: reason exceeds maximum length", policy.ErrInvalidInput)
		}
		updated.Reason = reason
	}

	if input.ClearExpiresAt {
		updated.ExpiresAt = nil
	} else if input.ExpiresAt != nil {
		t := input.ExpiresAt.UTC()
		updated.ExpiresAt = &t
	}

	if updated.Identity == "" && updated.IPCIDR == "" {
		return policy.Ban{}, fmt.Errorf("%w: at least one of identity or ip_cidr is required", policy.ErrInvalidInput)
	}

	updated.Version = existing.Version + 1
	updated.UpdatedAt = s.now()

	var expiresDB sql.NullString
	if updated.ExpiresAt != nil {
		expiresDB = sql.NullString{String: formatTime(*updated.ExpiresAt), Valid: true}
	}

	res, err := tx.ExecContext(ctx, s.dialect.Rebind(`
		UPDATE policy_bans
		SET identity = ?, ip_cidr = ?, reason = ?, expires_at = ?, version = ?, updated_at = ?
		WHERE id = ? AND version = ?
	`),
		updated.Identity,
		updated.IPCIDR,
		updated.Reason,
		expiresDB,
		updated.Version,
		formatTime(updated.UpdatedAt),
		id,
		existing.Version,
	)
	if err != nil {
		return policy.Ban{}, fmt.Errorf("update policy ban: %w", err)
	}
	affected, _ := res.RowsAffected()
	if affected == 0 {
		return policy.Ban{}, policy.ErrConflict
	}

	if err := tx.Commit(); err != nil {
		return policy.Ban{}, fmt.Errorf("commit update ban tx: %w", err)
	}
	return updated, nil
}

// DeleteBan removes a ban by ID with optional optimistic version verification.
func (s *PolicyStore) DeleteBan(ctx context.Context, id string, expectedVersion int64) (policy.Ban, error) {
	id = strings.TrimSpace(id)
	if id == "" {
		return policy.Ban{}, policy.ErrNotFound
	}

	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return policy.Ban{}, fmt.Errorf("begin delete ban tx: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	existing, err := scanBan(tx.QueryRowContext(ctx, s.dialect.Rebind(`
		SELECT id, identity, ip_cidr, reason, expires_at, version, created_by, created_at, updated_at
		FROM policy_bans
		WHERE id = ?
	`), id))
	if errors.Is(err, sql.ErrNoRows) {
		return policy.Ban{}, policy.ErrNotFound
	}
	if err != nil {
		return policy.Ban{}, fmt.Errorf("load ban for delete: %w", err)
	}

	if expectedVersion > 0 && existing.Version != expectedVersion {
		return policy.Ban{}, fmt.Errorf("%w: expected version %d, current version %d", policy.ErrConflict, expectedVersion, existing.Version)
	}

	res, err := tx.ExecContext(ctx, s.dialect.Rebind(`DELETE FROM policy_bans WHERE id = ? AND version = ?`), id, existing.Version)
	if err != nil {
		return policy.Ban{}, fmt.Errorf("delete policy ban: %w", err)
	}
	affected, _ := res.RowsAffected()
	if affected == 0 {
		return policy.Ban{}, policy.ErrConflict
	}

	if err := tx.Commit(); err != nil {
		return policy.Ban{}, fmt.Errorf("commit delete ban tx: %w", err)
	}
	return existing, nil
}

func (s *PolicyStore) loadAllowlistMeta(ctx context.Context, q interface {
	QueryRowContext(ctx context.Context, query string, args ...any) *sql.Row
}) (policy.AllowlistMode, int64, time.Time, error) {
	var (
		modeStr    string
		version    int64
		updatedRaw string
	)
	err := q.QueryRowContext(ctx, `SELECT mode, version, updated_at FROM policy_allowlist_meta WHERE id = 1`).Scan(&modeStr, &version, &updatedRaw)
	if errors.Is(err, sql.ErrNoRows) {
		return policy.AllowlistModeOff, 1, s.now(), nil
	}
	if err != nil {
		return "", 0, time.Time{}, fmt.Errorf("query allowlist meta: %w", err)
	}
	updatedAt, err := parseTime(updatedRaw)
	if err != nil {
		return "", 0, time.Time{}, err
	}
	mode := policy.AllowlistMode(modeStr)
	if !mode.Valid() {
		mode = policy.AllowlistModeOff
	}
	return mode, version, updatedAt, nil
}

func (s *PolicyStore) upsertAllowlistMetaTx(ctx context.Context, tx *sql.Tx, mode policy.AllowlistMode, version int64, updatedAt time.Time) error {
	_, err := tx.ExecContext(ctx, s.dialect.Rebind(`
		INSERT INTO policy_allowlist_meta (id, mode, version, updated_at)
		VALUES (1, ?, ?, ?)
		ON CONFLICT(id) DO UPDATE SET
			mode = excluded.mode,
			version = excluded.version,
			updated_at = excluded.updated_at
	`), string(mode), version, formatTime(updatedAt))
	return err
}

func (s *PolicyStore) listAllowlistEntries(ctx context.Context, q interface {
	QueryContext(ctx context.Context, query string, args ...any) (*sql.Rows, error)
}) ([]policy.AllowlistEntry, error) {
	rows, err := q.QueryContext(ctx, `
		SELECT identity, note, version, created_by, created_at, updated_at
		FROM policy_allowlist_entries
		ORDER BY identity_key ASC
	`)
	if err != nil {
		return nil, fmt.Errorf("list allowlist entries: %w", err)
	}
	defer func() { _ = rows.Close() }()

	entries := make([]policy.AllowlistEntry, 0)
	for rows.Next() {
		var (
			e          policy.AllowlistEntry
			createdRaw string
			updatedRaw string
		)
		if err := rows.Scan(&e.Identity, &e.Note, &e.Version, &e.CreatedBy, &createdRaw, &updatedRaw); err != nil {
			return nil, fmt.Errorf("scan allowlist entry: %w", err)
		}
		createdAt, err := parseTime(createdRaw)
		if err != nil {
			return nil, err
		}
		updatedAt, err := parseTime(updatedRaw)
		if err != nil {
			return nil, err
		}
		e.CreatedAt = createdAt
		e.UpdatedAt = updatedAt
		entries = append(entries, e)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("iterate allowlist entries: %w", err)
	}
	return entries, nil
}

// GetAllowlist returns the current allowlist mode, version, and sorted entries.
func (s *PolicyStore) GetAllowlist(ctx context.Context) (policy.AllowlistState, error) {
	mode, version, updatedAt, err := s.loadAllowlistMeta(ctx, s.db)
	if err != nil {
		return policy.AllowlistState{}, err
	}
	entries, err := s.listAllowlistEntries(ctx, s.db)
	if err != nil {
		return policy.AllowlistState{}, err
	}
	return policy.AllowlistState{
		Mode:      mode,
		Version:   version,
		UpdatedAt: updatedAt,
		Entries:   entries,
	}, nil
}

// SetAllowlistMode toggles allowlist mode between "off" and "enforce".
func (s *PolicyStore) SetAllowlistMode(ctx context.Context, input policy.SetAllowlistModeInput) (policy.AllowlistState, error) {
	mode := policy.AllowlistMode(strings.TrimSpace(string(input.Mode)))
	if !mode.Valid() {
		return policy.AllowlistState{}, fmt.Errorf("%w: allowlist mode must be %q or %q", policy.ErrInvalidInput, policy.AllowlistModeOff, policy.AllowlistModeEnforce)
	}

	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return policy.AllowlistState{}, fmt.Errorf("begin set allowlist mode tx: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	_, curVersion, _, err := s.loadAllowlistMeta(ctx, tx)
	if err != nil {
		return policy.AllowlistState{}, err
	}
	if input.ExpectedVersion > 0 && curVersion != input.ExpectedVersion {
		return policy.AllowlistState{}, fmt.Errorf("%w: expected version %d, current version %d", policy.ErrConflict, input.ExpectedVersion, curVersion)
	}

	nextVersion := curVersion + 1
	now := s.now()
	if err := s.upsertAllowlistMetaTx(ctx, tx, mode, nextVersion, now); err != nil {
		return policy.AllowlistState{}, fmt.Errorf("update allowlist mode: %w", err)
	}
	entries, err := s.listAllowlistEntries(ctx, tx)
	if err != nil {
		return policy.AllowlistState{}, err
	}
	if err := tx.Commit(); err != nil {
		return policy.AllowlistState{}, fmt.Errorf("commit set allowlist mode tx: %w", err)
	}
	return policy.AllowlistState{
		Mode:      mode,
		Version:   nextVersion,
		UpdatedAt: now,
		Entries:   entries,
	}, nil
}

// UpsertAllowlistEntry atomically creates or updates a single allowlist entry.
func (s *PolicyStore) UpsertAllowlistEntry(ctx context.Context, input policy.UpsertAllowlistInput) (policy.AllowlistEntry, bool, int64, error) {
	identity := strings.TrimSpace(input.Identity)
	if identity == "" {
		return policy.AllowlistEntry{}, false, 0, fmt.Errorf("%w: identity is required", policy.ErrInvalidInput)
	}
	if utf8.RuneCountInString(identity) > policy.MaxIdentityLength {
		return policy.AllowlistEntry{}, false, 0, fmt.Errorf("%w: identity exceeds maximum length", policy.ErrInvalidInput)
	}
	note := strings.TrimSpace(input.Note)
	if utf8.RuneCountInString(note) > policy.MaxNoteLength {
		return policy.AllowlistEntry{}, false, 0, fmt.Errorf("%w: note exceeds maximum length", policy.ErrInvalidInput)
	}
	createdBy := strings.TrimSpace(input.CreatedBy)
	key := strings.ToLower(identity)

	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return policy.AllowlistEntry{}, false, 0, fmt.Errorf("begin upsert allowlist tx: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	mode, curStateVersion, _, err := s.loadAllowlistMeta(ctx, tx)
	if err != nil {
		return policy.AllowlistEntry{}, false, 0, err
	}

	var (
		existing       policy.AllowlistEntry
		exists         = true
		createdRaw     string
		existingUpdRaw string
	)
	err = tx.QueryRowContext(ctx, s.dialect.Rebind(`
		SELECT identity, note, version, created_by, created_at, updated_at
		FROM policy_allowlist_entries
		WHERE identity_key = ?
	`), key).Scan(&existing.Identity, &existing.Note, &existing.Version, &existing.CreatedBy, &createdRaw, &existingUpdRaw)
	if errors.Is(err, sql.ErrNoRows) {
		exists = false
	} else if err != nil {
		return policy.AllowlistEntry{}, false, 0, fmt.Errorf("load allowlist entry: %w", err)
	} else {
		existing.CreatedAt, err = parseTime(createdRaw)
		if err != nil {
			return policy.AllowlistEntry{}, false, 0, err
		}
	}

	if input.ExpectedVersion > 0 {
		if !exists || existing.Version != input.ExpectedVersion {
			return policy.AllowlistEntry{}, false, 0, fmt.Errorf("%w: allowlist entry version conflict", policy.ErrConflict)
		}
	}

	now := s.now()
	created := !exists
	var entry policy.AllowlistEntry
	if exists {
		entry = policy.AllowlistEntry{
			Identity:  identity,
			Note:      note,
			Version:   existing.Version + 1,
			CreatedBy: existing.CreatedBy,
			CreatedAt: existing.CreatedAt,
			UpdatedAt: now,
		}
	} else {
		entry = policy.AllowlistEntry{
			Identity:  identity,
			Note:      note,
			Version:   1,
			CreatedBy: createdBy,
			CreatedAt: now,
			UpdatedAt: now,
		}
	}

	if _, err := tx.ExecContext(ctx, s.dialect.Rebind(`
		INSERT INTO policy_allowlist_entries (
			identity_key, identity, note, version, created_by, created_at, updated_at
		) VALUES (?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(identity_key) DO UPDATE SET
			identity = excluded.identity,
			note = excluded.note,
			version = excluded.version,
			created_by = excluded.created_by,
			created_at = excluded.created_at,
			updated_at = excluded.updated_at
	`), key, entry.Identity, entry.Note, entry.Version, entry.CreatedBy, formatTime(entry.CreatedAt), formatTime(entry.UpdatedAt)); err != nil {
		return policy.AllowlistEntry{}, false, 0, fmt.Errorf("upsert allowlist entry: %w", err)
	}

	nextStateVersion := curStateVersion + 1
	if err := s.upsertAllowlistMetaTx(ctx, tx, mode, nextStateVersion, now); err != nil {
		return policy.AllowlistEntry{}, false, 0, fmt.Errorf("update allowlist state version: %w", err)
	}

	if err := tx.Commit(); err != nil {
		return policy.AllowlistEntry{}, false, 0, fmt.Errorf("commit upsert allowlist tx: %w", err)
	}
	return entry, created, nextStateVersion, nil
}

// DeleteAllowlistEntry atomically deletes a single allowlist entry by identity.
func (s *PolicyStore) DeleteAllowlistEntry(ctx context.Context, identity string, expectedVersion int64) (int64, error) {
	identity = strings.TrimSpace(identity)
	if identity == "" {
		return 0, policy.ErrNotFound
	}
	key := strings.ToLower(identity)

	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return 0, fmt.Errorf("begin delete allowlist tx: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	mode, curStateVersion, _, err := s.loadAllowlistMeta(ctx, tx)
	if err != nil {
		return 0, err
	}

	var existingVersion int64
	err = tx.QueryRowContext(ctx, s.dialect.Rebind(`SELECT version FROM policy_allowlist_entries WHERE identity_key = ?`), key).Scan(&existingVersion)
	if errors.Is(err, sql.ErrNoRows) {
		return 0, policy.ErrNotFound
	}
	if err != nil {
		return 0, fmt.Errorf("load allowlist entry for delete: %w", err)
	}
	if expectedVersion > 0 && existingVersion != expectedVersion {
		return 0, fmt.Errorf("%w: expected version %d, current version %d", policy.ErrConflict, expectedVersion, existingVersion)
	}

	if _, err := tx.ExecContext(ctx, s.dialect.Rebind(`DELETE FROM policy_allowlist_entries WHERE identity_key = ?`), key); err != nil {
		return 0, fmt.Errorf("delete allowlist entry: %w", err)
	}

	nextStateVersion := curStateVersion + 1
	now := s.now()
	if err := s.upsertAllowlistMetaTx(ctx, tx, mode, nextStateVersion, now); err != nil {
		return 0, fmt.Errorf("update allowlist state version: %w", err)
	}

	if err := tx.Commit(); err != nil {
		return 0, fmt.Errorf("commit delete allowlist tx: %w", err)
	}
	return nextStateVersion, nil
}

// CheckAccess evaluates active bans first (bans always override allowlist membership),
// then allowlist enforcement when mode is "enforce".
func (s *PolicyStore) CheckAccess(ctx context.Context, identity string, clientIP netip.Addr) (policy.AccessDecision, error) {
	identity = strings.TrimSpace(identity)
	hasClientIP := clientIP.IsValid() && clientIP.Zone() == ""
	if hasClientIP {
		clientIP = clientIP.Unmap()
	}

	bans, err := s.ListBans(ctx, false)
	if err != nil {
		return policy.AccessDecision{}, err
	}

	for _, b := range bans {
		identityMatch := b.Identity != "" && identity != "" && strings.EqualFold(b.Identity, identity)
		ipMatch := false
		if b.IPCIDR != "" && hasClientIP {
			if prefix, err := policy.ParseIPCIDR(b.IPCIDR); err == nil && prefix.Contains(clientIP) {
				ipMatch = true
			}
		}
		if identityMatch || ipMatch {
			reason := b.Reason
			if reason == "" {
				reason = "access denied by active ban"
			}
			return policy.AccessDecision{
				Allowed: false,
				Code:    policy.DenyCodeBanned,
				Reason:  reason,
				BanID:   b.ID,
			}, nil
		}
	}

	mode, _, _, err := s.loadAllowlistMeta(ctx, s.db)
	if err != nil {
		return policy.AccessDecision{}, err
	}
	if mode == policy.AllowlistModeEnforce {
		if identity == "" {
			return policy.AccessDecision{
				Allowed: false,
				Code:    policy.DenyCodeNotAllowlisted,
				Reason:  "identity is not on the allowlist",
			}, nil
		}
		var exists int
		err := s.db.QueryRowContext(ctx, s.dialect.Rebind(`SELECT 1 FROM policy_allowlist_entries WHERE identity_key = ?`), strings.ToLower(identity)).Scan(&exists)
		if errors.Is(err, sql.ErrNoRows) {
			return policy.AccessDecision{
				Allowed: false,
				Code:    policy.DenyCodeNotAllowlisted,
				Reason:  "identity is not on the allowlist",
			}, nil
		}
		if err != nil {
			return policy.AccessDecision{}, fmt.Errorf("check allowlist membership: %w", err)
		}
	}

	return policy.AccessDecision{Allowed: true}, nil
}
