package sqlstore

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"strings"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/retention"
)

// RetentionStore implements retention.Store backed by SQLite or PostgreSQL.
type RetentionStore struct {
	db      *sql.DB
	dialect Dialect
	maxTTL  time.Duration
	now     func() time.Time
	logger  *slog.Logger
}

// NewRetentionStore constructs a SQL-backed retention.Store.
func NewRetentionStore(db *sql.DB, dialect Dialect, opts ...retention.StoreOptions) *RetentionStore {
	var o retention.StoreOptions
	if len(opts) > 0 {
		o = opts[0]
	}
	maxTTL := o.MaxTTL
	if maxTTL < retention.MinTTL {
		maxTTL = retention.DefaultMaxTTL
	}
	now := o.Now
	if now == nil {
		now = func() time.Time { return time.Now().UTC() }
	}
	logger := o.Logger
	if logger == nil {
		logger = slog.New(slog.NewTextHandler(io.Discard, nil))
	}
	return &RetentionStore{
		db:      db,
		dialect: dialect,
		maxTTL:  maxTTL,
		now:     func() time.Time { return now().UTC() },
		logger:  logger,
	}
}

var _ retention.Store = (*RetentionStore)(nil)

// Get returns the persisted singleton retention policy (clamped to bounds), or found=false when unset.
func (s *RetentionStore) Get(ctx context.Context) (retention.Policy, bool, error) {
	var (
		msgSeconds int64
		attSeconds int64
		updatedBy  string
		updatedRaw string
	)
	err := s.db.QueryRowContext(ctx, `
		SELECT message_retention_seconds, attachment_retention_seconds, updated_by, updated_at
		FROM retention_policy
		WHERE id = 1
	`).Scan(&msgSeconds, &attSeconds, &updatedBy, &updatedRaw)
	if errors.Is(err, sql.ErrNoRows) {
		return retention.Policy{}, false, nil
	}
	if err != nil {
		return retention.Policy{}, false, fmt.Errorf("query retention policy: %w", err)
	}

	updatedAt, err := parseTime(updatedRaw)
	if err != nil {
		return retention.Policy{}, false, err
	}

	rawMsgTTL := time.Duration(msgSeconds) * time.Second
	rawAttTTL := time.Duration(attSeconds) * time.Second
	msgTTL, msgClamped := retention.ClampTTL(rawMsgTTL, retention.MinTTL, s.maxTTL)
	attTTL, attClamped := retention.ClampTTL(rawAttTTL, retention.MinTTL, s.maxTTL)
	if msgClamped || attClamped {
		s.logger.Warn("persisted retention policy clamped to configured bounds",
			"message_retention_seconds", int64(msgTTL/time.Second),
			"attachment_retention_seconds", int64(attTTL/time.Second),
			"min_retention_seconds", int64(retention.MinTTL/time.Second),
			"max_retention_seconds", int64(s.maxTTL/time.Second),
		)
	}

	return retention.Policy{
		MessageRetentionTTL:    msgTTL,
		AttachmentRetentionTTL: attTTL,
		UpdatedAt:              updatedAt,
		UpdatedBy:              strings.TrimSpace(updatedBy),
		Source:                 "persisted",
	}, true, nil
}

// Update validates and atomically persists the singleton retention policy.
func (s *RetentionStore) Update(ctx context.Context, msgTTL, attTTL time.Duration, updatedBy string) (retention.Policy, error) {
	if err := retention.ValidateTTL(msgTTL, s.maxTTL); err != nil {
		return retention.Policy{}, fmt.Errorf("message_retention_seconds: %w", err)
	}
	if err := retention.ValidateTTL(attTTL, s.maxTTL); err != nil {
		return retention.Policy{}, fmt.Errorf("attachment_retention_seconds: %w", err)
	}

	msgTTL = msgTTL.Truncate(time.Second)
	attTTL = attTTL.Truncate(time.Second)
	now := s.now()
	actor := strings.TrimSpace(updatedBy)

	if _, err := s.db.ExecContext(ctx, s.dialect.Rebind(`
		INSERT INTO retention_policy (id, message_retention_seconds, attachment_retention_seconds, updated_by, updated_at)
		VALUES (1, ?, ?, ?, ?)
		ON CONFLICT(id) DO UPDATE SET
			message_retention_seconds = excluded.message_retention_seconds,
			attachment_retention_seconds = excluded.attachment_retention_seconds,
			updated_by = excluded.updated_by,
			updated_at = excluded.updated_at
	`), int64(msgTTL/time.Second), int64(attTTL/time.Second), actor, formatTime(now)); err != nil {
		return retention.Policy{}, fmt.Errorf("upsert retention policy: %w", err)
	}

	return retention.Policy{
		MessageRetentionTTL:    msgTTL,
		AttachmentRetentionTTL: attTTL,
		UpdatedAt:              now,
		UpdatedBy:              actor,
		Source:                 "admin",
	}, nil
}
