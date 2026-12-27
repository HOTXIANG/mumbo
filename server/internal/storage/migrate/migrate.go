// Package migrate provides idempotent versioned SQL schema migrations and
// one-shot legacy JSON-to-SQL data migration for Mumbo persistence adapters.
package migrate

import (
	"context"
	"database/sql"
	"fmt"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/storage/sqlstore"
)

type migration struct {
	version  int
	name     string
	sqlite   []string
	postgres []string
}

var migrations = []migration{
	{
		version: 1,
		name:    "initial_control_plane_schema",
		sqlite: []string{
			`CREATE TABLE IF NOT EXISTS channels (
				id TEXT PRIMARY KEY,
				parent_id TEXT NULL REFERENCES channels(id),
				name TEXT NOT NULL,
				description TEXT NOT NULL DEFAULT '',
				position INTEGER NOT NULL DEFAULT 0,
				max_users INTEGER NOT NULL DEFAULT 0,
				temporary INTEGER NOT NULL DEFAULT 0,
				password_hash TEXT NOT NULL DEFAULT '',
				audio_profile TEXT NOT NULL DEFAULT 'voice',
				allow_screen_share INTEGER NOT NULL DEFAULT 0,
				allow_video INTEGER NOT NULL DEFAULT 0,
				room_name TEXT NOT NULL,
				e2ee_enabled INTEGER NOT NULL DEFAULT 0,
				e2ee_mode TEXT NOT NULL DEFAULT 'none',
				created_at TEXT NOT NULL
			)`,
			`CREATE INDEX IF NOT EXISTS idx_channels_parent_id ON channels(parent_id)`,

			`CREATE TABLE IF NOT EXISTS policy_bans (
				id TEXT PRIMARY KEY,
				identity TEXT NOT NULL DEFAULT '',
				ip_cidr TEXT NOT NULL DEFAULT '',
				reason TEXT NOT NULL DEFAULT '',
				expires_at TEXT NULL,
				version INTEGER NOT NULL DEFAULT 1,
				created_by TEXT NOT NULL DEFAULT '',
				created_at TEXT NOT NULL,
				updated_at TEXT NOT NULL
			)`,
			`CREATE INDEX IF NOT EXISTS idx_policy_bans_created ON policy_bans(created_at, id)`,

			`CREATE TABLE IF NOT EXISTS policy_allowlist_meta (
				id INTEGER PRIMARY KEY CHECK (id = 1),
				mode TEXT NOT NULL DEFAULT 'off',
				version INTEGER NOT NULL DEFAULT 1,
				updated_at TEXT NOT NULL
			)`,

			`CREATE TABLE IF NOT EXISTS policy_allowlist_entries (
				identity_key TEXT PRIMARY KEY,
				identity TEXT NOT NULL,
				note TEXT NOT NULL DEFAULT '',
				version INTEGER NOT NULL DEFAULT 1,
				created_by TEXT NOT NULL DEFAULT '',
				created_at TEXT NOT NULL,
				updated_at TEXT NOT NULL
			)`,

			`CREATE TABLE IF NOT EXISTS audit_entries (
				seq INTEGER PRIMARY KEY AUTOINCREMENT,
				id TEXT NOT NULL UNIQUE,
				timestamp TEXT NOT NULL,
				actor TEXT NOT NULL DEFAULT '',
				role TEXT NOT NULL DEFAULT '',
				action TEXT NOT NULL DEFAULT '',
				target TEXT NOT NULL DEFAULT '',
				reason TEXT NOT NULL DEFAULT '',
				client_ip TEXT NOT NULL DEFAULT '',
				outcome TEXT NOT NULL DEFAULT 'success',
				metadata_json TEXT NOT NULL DEFAULT ''
			)`,
			`CREATE INDEX IF NOT EXISTS idx_audit_entries_actor ON audit_entries(actor)`,
			`CREATE INDEX IF NOT EXISTS idx_audit_entries_action ON audit_entries(action)`,
			`CREATE INDEX IF NOT EXISTS idx_audit_entries_timestamp ON audit_entries(timestamp)`,

			`CREATE TABLE IF NOT EXISTS admin_sessions (
				token_hash TEXT PRIMARY KEY,
				subject TEXT NOT NULL,
				role TEXT NOT NULL,
				csrf_token TEXT NOT NULL,
				auth_method TEXT NOT NULL,
				created_at TEXT NOT NULL,
				expires_at TEXT NOT NULL
			)`,
			`CREATE INDEX IF NOT EXISTS idx_admin_sessions_expires_at ON admin_sessions(expires_at)`,

			`CREATE TABLE IF NOT EXISTS channel_acls (
				channel_id TEXT PRIMARY KEY,
				inherit_parent_acl INTEGER NOT NULL DEFAULT 1,
				rules_json TEXT NOT NULL DEFAULT '[]',
				version INTEGER NOT NULL DEFAULT 1,
				updated_at TEXT NOT NULL
			)`,

			`CREATE TABLE IF NOT EXISTS messages (
				seq INTEGER PRIMARY KEY,
				id TEXT NOT NULL UNIQUE,
				client_msg_id TEXT NOT NULL,
				scope TEXT NOT NULL,
				channel_id TEXT NOT NULL DEFAULT '',
				sender_identity TEXT NOT NULL,
				sender_display_name TEXT NOT NULL DEFAULT '',
				recipient_identity TEXT NOT NULL DEFAULT '',
				body TEXT NOT NULL,
				format TEXT NOT NULL DEFAULT 'plain',
				reply_to_id TEXT NOT NULL DEFAULT '',
				tree_root_id TEXT NOT NULL DEFAULT '',
				attachment_ids_json TEXT NOT NULL DEFAULT '',
				created_at TEXT NOT NULL
			)`,
			`CREATE INDEX IF NOT EXISTS idx_messages_channel_seq ON messages(channel_id, seq DESC)`,
			`CREATE INDEX IF NOT EXISTS idx_messages_client_msg_id ON messages(client_msg_id)`,
			`CREATE INDEX IF NOT EXISTS idx_messages_direct_pair ON messages(sender_identity, recipient_identity, seq DESC)`,

			`CREATE TABLE IF NOT EXISTS message_read_cursors (
				identity TEXT NOT NULL,
				channel_id TEXT NOT NULL,
				last_read_message_id TEXT NOT NULL,
				updated_at TEXT NOT NULL,
				PRIMARY KEY (identity, channel_id)
			)`,

			`CREATE TABLE IF NOT EXISTS legacy_imports (
				source_key TEXT PRIMARY KEY,
				imported_at TEXT NOT NULL
			)`,
		},
		postgres: []string{
			`CREATE TABLE IF NOT EXISTS channels (
				id TEXT PRIMARY KEY,
				parent_id TEXT NULL REFERENCES channels(id),
				name TEXT NOT NULL,
				description TEXT NOT NULL DEFAULT '',
				position INTEGER NOT NULL DEFAULT 0,
				max_users INTEGER NOT NULL DEFAULT 0,
				temporary BOOLEAN NOT NULL DEFAULT FALSE,
				password_hash TEXT NOT NULL DEFAULT '',
				audio_profile TEXT NOT NULL DEFAULT 'voice',
				allow_screen_share BOOLEAN NOT NULL DEFAULT FALSE,
				allow_video BOOLEAN NOT NULL DEFAULT FALSE,
				room_name TEXT NOT NULL,
				e2ee_enabled BOOLEAN NOT NULL DEFAULT FALSE,
				e2ee_mode TEXT NOT NULL DEFAULT 'none',
				created_at TEXT NOT NULL
			)`,
			`CREATE INDEX IF NOT EXISTS idx_channels_parent_id ON channels(parent_id)`,

			`CREATE TABLE IF NOT EXISTS policy_bans (
				id TEXT PRIMARY KEY,
				identity TEXT NOT NULL DEFAULT '',
				ip_cidr TEXT NOT NULL DEFAULT '',
				reason TEXT NOT NULL DEFAULT '',
				expires_at TEXT NULL,
				version BIGINT NOT NULL DEFAULT 1,
				created_by TEXT NOT NULL DEFAULT '',
				created_at TEXT NOT NULL,
				updated_at TEXT NOT NULL
			)`,
			`CREATE INDEX IF NOT EXISTS idx_policy_bans_created ON policy_bans(created_at, id)`,

			`CREATE TABLE IF NOT EXISTS policy_allowlist_meta (
				id INTEGER PRIMARY KEY CHECK (id = 1),
				mode TEXT NOT NULL DEFAULT 'off',
				version BIGINT NOT NULL DEFAULT 1,
				updated_at TEXT NOT NULL
			)`,

			`CREATE TABLE IF NOT EXISTS policy_allowlist_entries (
				identity_key TEXT PRIMARY KEY,
				identity TEXT NOT NULL,
				note TEXT NOT NULL DEFAULT '',
				version BIGINT NOT NULL DEFAULT 1,
				created_by TEXT NOT NULL DEFAULT '',
				created_at TEXT NOT NULL,
				updated_at TEXT NOT NULL
			)`,

			`CREATE TABLE IF NOT EXISTS audit_entries (
				seq BIGSERIAL PRIMARY KEY,
				id TEXT NOT NULL UNIQUE,
				timestamp TEXT NOT NULL,
				actor TEXT NOT NULL DEFAULT '',
				role TEXT NOT NULL DEFAULT '',
				action TEXT NOT NULL DEFAULT '',
				target TEXT NOT NULL DEFAULT '',
				reason TEXT NOT NULL DEFAULT '',
				client_ip TEXT NOT NULL DEFAULT '',
				outcome TEXT NOT NULL DEFAULT 'success',
				metadata_json TEXT NOT NULL DEFAULT ''
			)`,
			`CREATE INDEX IF NOT EXISTS idx_audit_entries_actor ON audit_entries(actor)`,
			`CREATE INDEX IF NOT EXISTS idx_audit_entries_action ON audit_entries(action)`,
			`CREATE INDEX IF NOT EXISTS idx_audit_entries_timestamp ON audit_entries(timestamp)`,

			`CREATE TABLE IF NOT EXISTS admin_sessions (
				token_hash TEXT PRIMARY KEY,
				subject TEXT NOT NULL,
				role TEXT NOT NULL,
				csrf_token TEXT NOT NULL,
				auth_method TEXT NOT NULL,
				created_at TEXT NOT NULL,
				expires_at TEXT NOT NULL
			)`,
			`CREATE INDEX IF NOT EXISTS idx_admin_sessions_expires_at ON admin_sessions(expires_at)`,

			`CREATE TABLE IF NOT EXISTS channel_acls (
				channel_id TEXT PRIMARY KEY,
				inherit_parent_acl BOOLEAN NOT NULL DEFAULT TRUE,
				rules_json TEXT NOT NULL DEFAULT '[]',
				version BIGINT NOT NULL DEFAULT 1,
				updated_at TEXT NOT NULL
			)`,

			`CREATE TABLE IF NOT EXISTS messages (
				seq BIGINT PRIMARY KEY,
				id TEXT NOT NULL UNIQUE,
				client_msg_id TEXT NOT NULL,
				scope TEXT NOT NULL,
				channel_id TEXT NOT NULL DEFAULT '',
				sender_identity TEXT NOT NULL,
				sender_display_name TEXT NOT NULL DEFAULT '',
				recipient_identity TEXT NOT NULL DEFAULT '',
				body TEXT NOT NULL,
				format TEXT NOT NULL DEFAULT 'plain',
				reply_to_id TEXT NOT NULL DEFAULT '',
				tree_root_id TEXT NOT NULL DEFAULT '',
				attachment_ids_json TEXT NOT NULL DEFAULT '',
				created_at TEXT NOT NULL
			)`,
			`CREATE INDEX IF NOT EXISTS idx_messages_channel_seq ON messages(channel_id, seq DESC)`,
			`CREATE INDEX IF NOT EXISTS idx_messages_client_msg_id ON messages(client_msg_id)`,
			`CREATE INDEX IF NOT EXISTS idx_messages_direct_pair ON messages(sender_identity, recipient_identity, seq DESC)`,

			`CREATE TABLE IF NOT EXISTS message_read_cursors (
				identity TEXT NOT NULL,
				channel_id TEXT NOT NULL,
				last_read_message_id TEXT NOT NULL,
				updated_at TEXT NOT NULL,
				PRIMARY KEY (identity, channel_id)
			)`,

			`CREATE TABLE IF NOT EXISTS legacy_imports (
				source_key TEXT PRIMARY KEY,
				imported_at TEXT NOT NULL
			)`,
		},
	},
	{
		version: 2,
		name:    "add_dm_read_cursors",
		sqlite: []string{
			`CREATE TABLE IF NOT EXISTS dm_read_cursors (
				identity TEXT NOT NULL,
				peer_identity TEXT NOT NULL,
				last_read_message_id TEXT NOT NULL,
				updated_at TEXT NOT NULL,
				PRIMARY KEY (identity, peer_identity)
			)`,
			`CREATE INDEX IF NOT EXISTS idx_dm_read_cursors_peer ON dm_read_cursors(peer_identity, identity)`,
		},
		postgres: []string{
			`CREATE TABLE IF NOT EXISTS dm_read_cursors (
				identity TEXT NOT NULL,
				peer_identity TEXT NOT NULL,
				last_read_message_id TEXT NOT NULL,
				updated_at TEXT NOT NULL,
				PRIMARY KEY (identity, peer_identity)
			)`,
			`CREATE INDEX IF NOT EXISTS idx_dm_read_cursors_peer ON dm_read_cursors(peer_identity, identity)`,
		},
	},
	{
		version: 3,
		name:    "add_message_mentions",
		sqlite: []string{
			`ALTER TABLE messages ADD COLUMN mention_identities_json TEXT NOT NULL DEFAULT ''`,
			`ALTER TABLE messages ADD COLUMN mention_all INTEGER NOT NULL DEFAULT 0`,
		},
		postgres: []string{
			`ALTER TABLE messages ADD COLUMN IF NOT EXISTS mention_identities_json TEXT NOT NULL DEFAULT ''`,
			`ALTER TABLE messages ADD COLUMN IF NOT EXISTS mention_all BOOLEAN NOT NULL DEFAULT FALSE`,
		},
	},
	{
		version: 4,
		name:    "add_retention_policy_and_cursor_seq",
		sqlite: []string{
			`CREATE TABLE IF NOT EXISTS retention_policy (
				id INTEGER PRIMARY KEY CHECK (id = 1),
				message_retention_seconds BIGINT NOT NULL,
				attachment_retention_seconds BIGINT NOT NULL,
				updated_by TEXT NOT NULL DEFAULT '',
				updated_at TEXT NOT NULL
			)`,
			`ALTER TABLE message_read_cursors ADD COLUMN last_read_seq INTEGER NOT NULL DEFAULT 0`,
			`ALTER TABLE dm_read_cursors ADD COLUMN last_read_seq INTEGER NOT NULL DEFAULT 0`,
		},
		postgres: []string{
			`CREATE TABLE IF NOT EXISTS retention_policy (
				id INTEGER PRIMARY KEY CHECK (id = 1),
				message_retention_seconds BIGINT NOT NULL,
				attachment_retention_seconds BIGINT NOT NULL,
				updated_by TEXT NOT NULL DEFAULT '',
				updated_at TEXT NOT NULL
			)`,
			`ALTER TABLE message_read_cursors ADD COLUMN IF NOT EXISTS last_read_seq BIGINT NOT NULL DEFAULT 0`,
			`ALTER TABLE dm_read_cursors ADD COLUMN IF NOT EXISTS last_read_seq BIGINT NOT NULL DEFAULT 0`,
		},
	},
	{
		version: 5,
		name:    "add_message_edit_and_delete",
		sqlite: []string{
			`ALTER TABLE messages ADD COLUMN edited_at TEXT NULL`,
			`ALTER TABLE messages ADD COLUMN deleted_at TEXT NULL`,
		},
		postgres: []string{
			`ALTER TABLE messages ADD COLUMN IF NOT EXISTS edited_at TEXT NULL`,
			`ALTER TABLE messages ADD COLUMN IF NOT EXISTS deleted_at TEXT NULL`,
		},
	},
	{
		version: 6,
		name:    "add_message_reactions",
		sqlite: []string{
			`CREATE TABLE IF NOT EXISTS message_reactions (
				message_id TEXT NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
				emoji TEXT NOT NULL,
				identity TEXT NOT NULL,
				created_at TEXT NOT NULL,
				PRIMARY KEY (message_id, emoji, identity)
			)`,
			`CREATE INDEX IF NOT EXISTS idx_message_reactions_message_id ON message_reactions(message_id)`,
		},
		postgres: []string{
			`CREATE TABLE IF NOT EXISTS message_reactions (
				message_id TEXT NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
				emoji TEXT NOT NULL,
				identity TEXT NOT NULL,
				created_at TEXT NOT NULL,
				PRIMARY KEY (message_id, emoji, identity)
			)`,
			`CREATE INDEX IF NOT EXISTS idx_message_reactions_message_id ON message_reactions(message_id)`,
		},
	},
	{
		version: 7,
		name:    "add_media_nodes_and_channel_routing",
		sqlite: []string{
			`CREATE TABLE IF NOT EXISTS media_nodes (
				id TEXT PRIMARY KEY,
				name TEXT NOT NULL,
				region TEXT NOT NULL DEFAULT '',
				ws_url TEXT NOT NULL,
				api_url TEXT NOT NULL DEFAULT '',
				public_whip_url TEXT NOT NULL DEFAULT '',
				api_key TEXT NOT NULL DEFAULT '',
				api_secret TEXT NOT NULL DEFAULT '',
				capabilities_json TEXT NOT NULL DEFAULT '["voice","stream"]',
				enabled INTEGER NOT NULL DEFAULT 1,
				is_default INTEGER NOT NULL DEFAULT 0,
				priority INTEGER NOT NULL DEFAULT 0,
				max_rooms INTEGER NOT NULL DEFAULT 0,
				health_status TEXT NOT NULL DEFAULT 'unknown',
				health_latency_ms INTEGER NOT NULL DEFAULT 0,
				last_probe_at TEXT NULL,
				created_at TEXT NOT NULL,
				updated_at TEXT NOT NULL
			)`,
			`CREATE UNIQUE INDEX IF NOT EXISTS idx_media_nodes_api_key ON media_nodes(api_key) WHERE api_key <> ''`,
			`ALTER TABLE channels ADD COLUMN voice_node_id TEXT NULL`,
			`ALTER TABLE channels ADD COLUMN stream_node_id TEXT NULL`,
		},
		postgres: []string{
			`CREATE TABLE IF NOT EXISTS media_nodes (
				id TEXT PRIMARY KEY,
				name TEXT NOT NULL,
				region TEXT NOT NULL DEFAULT '',
				ws_url TEXT NOT NULL,
				api_url TEXT NOT NULL DEFAULT '',
				public_whip_url TEXT NOT NULL DEFAULT '',
				api_key TEXT NOT NULL DEFAULT '',
				api_secret TEXT NOT NULL DEFAULT '',
				capabilities_json TEXT NOT NULL DEFAULT '["voice","stream"]',
				enabled BOOLEAN NOT NULL DEFAULT TRUE,
				is_default BOOLEAN NOT NULL DEFAULT FALSE,
				priority INTEGER NOT NULL DEFAULT 0,
				max_rooms INTEGER NOT NULL DEFAULT 0,
				health_status TEXT NOT NULL DEFAULT 'unknown',
				health_latency_ms INTEGER NOT NULL DEFAULT 0,
				last_probe_at TEXT NULL,
				created_at TEXT NOT NULL,
				updated_at TEXT NOT NULL
			)`,
			`CREATE UNIQUE INDEX IF NOT EXISTS idx_media_nodes_api_key ON media_nodes(api_key) WHERE api_key <> ''`,
			`ALTER TABLE channels ADD COLUMN IF NOT EXISTS voice_node_id TEXT NULL`,
			`ALTER TABLE channels ADD COLUMN IF NOT EXISTS stream_node_id TEXT NULL`,
		},
	},
}

// CurrentVersion returns the highest schema migration version defined in code.
func CurrentVersion() int {
	if len(migrations) == 0 {
		return 0
	}
	return migrations[len(migrations)-1].version
}

// Up executes all unapplied schema migrations idempotently in version order.
func Up(ctx context.Context, db *sql.DB, dialect sqlstore.Dialect) error {
	if db == nil {
		return fmt.Errorf("migrate: db must not be nil")
	}
	if !dialect.Valid() {
		return fmt.Errorf("migrate: unsupported dialect %q", dialect)
	}

	if _, err := db.ExecContext(ctx, `
		CREATE TABLE IF NOT EXISTS schema_migrations (
			version INTEGER PRIMARY KEY,
			name TEXT NOT NULL,
			applied_at TEXT NOT NULL
		)
	`); err != nil {
		return fmt.Errorf("migrate: ensure schema_migrations table: %w", err)
	}

	for _, m := range migrations {
		var exists int
		err := db.QueryRowContext(ctx, dialect.Rebind(`SELECT 1 FROM schema_migrations WHERE version = ?`), m.version).Scan(&exists)
		if err == nil {
			continue
		}
		if err != sql.ErrNoRows {
			return fmt.Errorf("migrate: check migration %d: %w", m.version, err)
		}

		stmts := m.sqlite
		if dialect == sqlstore.DialectPostgres {
			stmts = m.postgres
		}

		tx, err := db.BeginTx(ctx, nil)
		if err != nil {
			return fmt.Errorf("migrate: begin tx for version %d (%s): %w", m.version, m.name, err)
		}

		for idx, stmt := range stmts {
			if _, err := tx.ExecContext(ctx, stmt); err != nil {
				_ = tx.Rollback()
				return fmt.Errorf("migrate: apply version %d (%s) stmt %d: %w", m.version, m.name, idx+1, err)
			}
		}

		if _, err := tx.ExecContext(ctx, dialect.Rebind(`
			INSERT INTO schema_migrations (version, name, applied_at)
			VALUES (?, ?, ?)
		`), m.version, m.name, time.Now().UTC().Format(time.RFC3339Nano)); err != nil {
			_ = tx.Rollback()
			return fmt.Errorf("migrate: record version %d (%s): %w", m.version, m.name, err)
		}

		if err := tx.Commit(); err != nil {
			return fmt.Errorf("migrate: commit version %d (%s): %w", m.version, m.name, err)
		}
	}

	return nil
}

// AppliedVersion returns the highest applied migration version recorded in schema_migrations.
func AppliedVersion(ctx context.Context, db *sql.DB) (int, error) {
	var version int
	if err := db.QueryRowContext(ctx, `SELECT COALESCE(MAX(version), 0) FROM schema_migrations`).Scan(&version); err != nil {
		return 0, fmt.Errorf("migrate: query applied version: %w", err)
	}
	return version, nil
}
