package sqlstore

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/adminauth"
)

// AdminSessionStore implements adminauth.SessionStore backed by SQLite or PostgreSQL.
// Raw opaque session tokens are never stored; only their SHA-256 hex digest is persisted.
type AdminSessionStore struct {
	db      *sql.DB
	dialect Dialect
	now     func() time.Time
}

// NewAdminSessionStore constructs a SQL-backed adminauth.SessionStore.
func NewAdminSessionStore(db *sql.DB, dialect Dialect, now func() time.Time) *AdminSessionStore {
	if now == nil {
		now = func() time.Time { return time.Now().UTC() }
	}
	return &AdminSessionStore{
		db:      db,
		dialect: dialect,
		now:     func() time.Time { return now().UTC() },
	}
}

// Compile-time interface check.
var _ adminauth.SessionStore = (*AdminSessionStore)(nil)

func hashSessionToken(token string) string {
	sum := sha256.Sum256([]byte(token))
	return hex.EncodeToString(sum[:])
}

// Create stores a new session record keyed by the SHA-256 hash of its opaque ID.
func (s *AdminSessionStore) Create(ctx context.Context, session adminauth.Session) error {
	if strings.TrimSpace(session.ID) == "" {
		return errors.New("session id must not be empty")
	}
	if !session.Role.Valid() {
		return fmt.Errorf("invalid session role %q", session.Role)
	}
	if session.ExpiresAt.IsZero() {
		return errors.New("session expires_at must not be zero")
	}

	tokenHash := hashSessionToken(session.ID)
	now := s.now()
	createdAt := session.CreatedAt
	if createdAt.IsZero() {
		createdAt = now
	}

	// Best-effort purge of expired sessions.
	_, _ = s.db.ExecContext(ctx, s.dialect.Rebind(`DELETE FROM admin_sessions WHERE expires_at <= ?`), formatTime(now))

	query := s.dialect.Rebind(`
		INSERT INTO admin_sessions (
			token_hash, subject, role, csrf_token, auth_method, created_at, expires_at
		) VALUES (?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(token_hash) DO UPDATE SET
			subject = excluded.subject,
			role = excluded.role,
			csrf_token = excluded.csrf_token,
			auth_method = excluded.auth_method,
			created_at = excluded.created_at,
			expires_at = excluded.expires_at
	`)
	if _, err := s.db.ExecContext(ctx, query,
		tokenHash,
		session.Subject,
		string(session.Role),
		session.CSRFToken,
		string(session.AuthMethod),
		formatTime(createdAt),
		formatTime(session.ExpiresAt),
	); err != nil {
		return fmt.Errorf("store admin session: %w", err)
	}
	return nil
}

// Get retrieves an unexpired session by opaque ID.
func (s *AdminSessionStore) Get(ctx context.Context, sessionID string) (adminauth.Session, bool, error) {
	if strings.TrimSpace(sessionID) == "" {
		return adminauth.Session{}, false, nil
	}
	tokenHash := hashSessionToken(sessionID)
	now := s.now()

	var (
		sess          adminauth.Session
		roleStr       string
		authMethodStr string
		createdAtRaw  string
		expiresAtRaw  string
	)
	err := s.db.QueryRowContext(ctx, s.dialect.Rebind(`
		SELECT subject, role, csrf_token, auth_method, created_at, expires_at
		FROM admin_sessions
		WHERE token_hash = ?
	`), tokenHash).Scan(
		&sess.Subject,
		&roleStr,
		&sess.CSRFToken,
		&authMethodStr,
		&createdAtRaw,
		&expiresAtRaw,
	)
	if errors.Is(err, sql.ErrNoRows) {
		return adminauth.Session{}, false, nil
	}
	if err != nil {
		return adminauth.Session{}, false, fmt.Errorf("query admin session: %w", err)
	}

	createdAt, err := parseTime(createdAtRaw)
	if err != nil {
		return adminauth.Session{}, false, err
	}
	expiresAt, err := parseTime(expiresAtRaw)
	if err != nil {
		return adminauth.Session{}, false, err
	}
	if !now.Before(expiresAt) {
		_, _ = s.db.ExecContext(ctx, s.dialect.Rebind(`DELETE FROM admin_sessions WHERE token_hash = ?`), tokenHash)
		return adminauth.Session{}, false, nil
	}

	sess.Role = adminauth.Role(roleStr)
	sess.AuthMethod = adminauth.AuthMethod(authMethodStr)
	sess.CreatedAt = createdAt
	sess.ExpiresAt = expiresAt
	return sess, true, nil
}

// Delete removes a session by opaque ID if present.
func (s *AdminSessionStore) Delete(ctx context.Context, sessionID string) error {
	if strings.TrimSpace(sessionID) == "" {
		return nil
	}
	tokenHash := hashSessionToken(sessionID)
	if _, err := s.db.ExecContext(ctx, s.dialect.Rebind(`DELETE FROM admin_sessions WHERE token_hash = ?`), tokenHash); err != nil {
		return fmt.Errorf("delete admin session: %w", err)
	}
	return nil
}
