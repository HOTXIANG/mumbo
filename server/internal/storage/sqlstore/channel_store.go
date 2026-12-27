package sqlstore

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"strings"

	"github.com/mumbo-org/mumbo/server/internal/channel"
)

// ChannelPersistence implements channel.Persistence backed by SQLite or PostgreSQL.
type ChannelPersistence struct {
	db      *sql.DB
	dialect Dialect
}

// NewChannelPersistence constructs a SQL-backed channel.Persistence adapter.
func NewChannelPersistence(db *sql.DB, dialect Dialect) *ChannelPersistence {
	return &ChannelPersistence{db: db, dialect: dialect}
}

// Compile-time interface check.
var _ channel.Persistence = (*ChannelPersistence)(nil)

// Load reads all persisted channels from the channels table.
func (p *ChannelPersistence) Load() ([]channel.Channel, error) {
	rows, err := p.db.Query(p.dialect.Rebind(`
		SELECT
			id, parent_id, name, description, position, max_users,
			temporary, password_hash, audio_profile, allow_screen_share,
			allow_video, room_name, voice_node_id, stream_node_id,
			e2ee_enabled, e2ee_mode, created_at
		FROM channels
		ORDER BY position ASC, id ASC
	`))
	if err != nil {
		return nil, fmt.Errorf("query channels: %w", err)
	}
	defer func() { _ = rows.Close() }()

	var out []channel.Channel
	for rows.Next() {
		var (
			ch           channel.Channel
			parentID     sql.NullString
			voiceNodeID  sql.NullString
			streamNodeID sql.NullString
			passwordHash string
			audioProfile string
			e2eeMode     string
			createdAtRaw string
		)
		if err := rows.Scan(
			&ch.ID,
			&parentID,
			&ch.Name,
			&ch.Description,
			&ch.Position,
			&ch.MaxUsers,
			&ch.Temporary,
			&passwordHash,
			&audioProfile,
			&ch.AllowScreenShare,
			&ch.AllowVideo,
			&ch.Room,
			&voiceNodeID,
			&streamNodeID,
			&ch.E2EEEnabled,
			&e2eeMode,
			&createdAtRaw,
		); err != nil {
			return nil, fmt.Errorf("scan channel row: %w", err)
		}
		if parentID.Valid {
			pid := parentID.String
			ch.ParentID = &pid
		}
		if voiceNodeID.Valid {
			ch.VoiceNodeID = strings.TrimSpace(voiceNodeID.String)
		}
		if streamNodeID.Valid {
			ch.StreamNodeID = strings.TrimSpace(streamNodeID.String)
		}
		ch.SetPasswordHash(passwordHash)
		ch.AudioProfile = channel.AudioProfile(audioProfile)
		ch.E2EEMode = channel.E2EEMode(e2eeMode)
		ts, err := parseTime(createdAtRaw)
		if err != nil {
			return nil, fmt.Errorf("parse channel %q created_at: %w", ch.ID, err)
		}
		ch.CreatedAt = ts
		out = append(out, ch)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("iterate channels: %w", err)
	}
	return out, nil
}

// Save atomically replaces the channel snapshot inside a single transaction.
// To satisfy self-referencing parent_id foreign keys in both SQLite and
// PostgreSQL regardless of input order, rows are upserted with NULL parent_id
// first, parent_id links are then applied, and removed channels are detached
// and deleted.
func (p *ChannelPersistence) Save(channels []channel.Channel) error {
	ctx := context.Background()
	tx, err := p.db.BeginTx(ctx, nil)
	if err != nil {
		return fmt.Errorf("begin channels save tx: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	keep := make(map[string]struct{}, len(channels))
	upsertSQL := p.dialect.Rebind(`
		INSERT INTO channels (
			id, parent_id, name, description, position, max_users,
			temporary, password_hash, audio_profile, allow_screen_share,
			allow_video, room_name, voice_node_id, stream_node_id,
			e2ee_enabled, e2ee_mode, created_at
		) VALUES (?, NULL, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(id) DO UPDATE SET
			parent_id = NULL,
			name = excluded.name,
			description = excluded.description,
			position = excluded.position,
			max_users = excluded.max_users,
			temporary = excluded.temporary,
			password_hash = excluded.password_hash,
			audio_profile = excluded.audio_profile,
			allow_screen_share = excluded.allow_screen_share,
			allow_video = excluded.allow_video,
			room_name = excluded.room_name,
			voice_node_id = excluded.voice_node_id,
			stream_node_id = excluded.stream_node_id,
			e2ee_enabled = excluded.e2ee_enabled,
			e2ee_mode = excluded.e2ee_mode,
			created_at = excluded.created_at
	`)

	for _, ch := range channels {
		id := strings.TrimSpace(ch.ID)
		if id == "" {
			return errors.New("channel id must not be empty")
		}
		keep[id] = struct{}{}
		var voiceNodeID, streamNodeID sql.NullString
		if v := strings.TrimSpace(ch.VoiceNodeID); v != "" {
			voiceNodeID = sql.NullString{String: v, Valid: true}
		}
		if v := strings.TrimSpace(ch.StreamNodeID); v != "" {
			streamNodeID = sql.NullString{String: v, Valid: true}
		}
		if _, err := tx.ExecContext(ctx, upsertSQL,
			id,
			ch.Name,
			ch.Description,
			ch.Position,
			ch.MaxUsers,
			ch.Temporary,
			ch.PasswordHash(),
			string(ch.AudioProfile),
			ch.AllowScreenShare,
			ch.AllowVideo,
			ch.Room,
			voiceNodeID,
			streamNodeID,
			ch.E2EEEnabled,
			string(ch.E2EEMode),
			formatTime(ch.CreatedAt),
		); err != nil {
			return fmt.Errorf("upsert channel %q: %w", id, err)
		}
	}

	updateParentSQL := p.dialect.Rebind(`UPDATE channels SET parent_id = ? WHERE id = ?`)
	for _, ch := range channels {
		if ch.ParentID == nil {
			continue
		}
		if _, err := tx.ExecContext(ctx, updateParentSQL, *ch.ParentID, strings.TrimSpace(ch.ID)); err != nil {
			return fmt.Errorf("set parent_id for channel %q: %w", ch.ID, err)
		}
	}

	// Collect stale channel IDs and remove them safely.
	rows, err := tx.QueryContext(ctx, `SELECT id FROM channels`)
	if err != nil {
		return fmt.Errorf("list existing channel ids: %w", err)
	}
	var stale []string
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			_ = rows.Close()
			return fmt.Errorf("scan existing channel id: %w", err)
		}
		if _, ok := keep[id]; !ok {
			stale = append(stale, id)
		}
	}
	if err := rows.Close(); err != nil {
		return fmt.Errorf("close channel ids cursor: %w", err)
	}
	if err := rows.Err(); err != nil {
		return fmt.Errorf("iterate channel ids: %w", err)
	}

	if len(stale) > 0 {
		detachSQL := p.dialect.Rebind(`UPDATE channels SET parent_id = NULL WHERE id = ?`)
		deleteSQL := p.dialect.Rebind(`DELETE FROM channels WHERE id = ?`)
		for _, id := range stale {
			if _, err := tx.ExecContext(ctx, detachSQL, id); err != nil {
				return fmt.Errorf("detach stale channel %q: %w", id, err)
			}
		}
		for _, id := range stale {
			if _, err := tx.ExecContext(ctx, deleteSQL, id); err != nil {
				return fmt.Errorf("delete stale channel %q: %w", id, err)
			}
		}
	}

	if err := tx.Commit(); err != nil {
		return fmt.Errorf("commit channels save tx: %w", err)
	}
	return nil
}
