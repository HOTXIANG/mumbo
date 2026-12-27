package sqlstore

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"strings"

	"github.com/mumbo-org/mumbo/server/internal/nodes"
)

// MediaNodePersistence implements nodes.Persistence backed by SQLite or PostgreSQL.
type MediaNodePersistence struct {
	db      *sql.DB
	dialect Dialect
}

// NewMediaNodePersistence constructs a SQL-backed nodes.Persistence adapter.
func NewMediaNodePersistence(db *sql.DB, dialect Dialect) *MediaNodePersistence {
	return &MediaNodePersistence{db: db, dialect: dialect}
}

var _ nodes.Persistence = (*MediaNodePersistence)(nil)

// Load reads all persisted media nodes from the media_nodes table.
func (p *MediaNodePersistence) Load() ([]nodes.MediaNode, error) {
	rows, err := p.db.Query(p.dialect.Rebind(`
		SELECT
			id, name, region, ws_url, api_url, public_whip_url,
			api_key, api_secret, capabilities_json, enabled, is_default,
			priority, max_rooms, health_status, health_latency_ms,
			last_probe_at, created_at, updated_at
		FROM media_nodes
		ORDER BY is_default DESC, priority ASC, id ASC
	`))
	if err != nil {
		return nil, fmt.Errorf("query media_nodes: %w", err)
	}
	defer func() { _ = rows.Close() }()

	var out []nodes.MediaNode
	for rows.Next() {
		var (
			n            nodes.MediaNode
			capsRaw      string
			lastProbeRaw sql.NullString
			createdAtRaw string
			updatedAtRaw string
		)
		if err := rows.Scan(
			&n.ID,
			&n.Name,
			&n.Region,
			&n.WSURL,
			&n.APIURL,
			&n.PublicWHIPURL,
			&n.APIKey,
			&n.APISecret,
			&capsRaw,
			&n.Enabled,
			&n.IsDefault,
			&n.Priority,
			&n.MaxRooms,
			&n.HealthStatus,
			&n.HealthLatencyMs,
			&lastProbeRaw,
			&createdAtRaw,
			&updatedAtRaw,
		); err != nil {
			return nil, fmt.Errorf("scan media_node row: %w", err)
		}
		if strings.TrimSpace(capsRaw) != "" {
			if err := json.Unmarshal([]byte(capsRaw), &n.Capabilities); err != nil {
				return nil, fmt.Errorf("decode media_node %q capabilities_json: %w", n.ID, err)
			}
		}
		if lastProbeRaw.Valid && strings.TrimSpace(lastProbeRaw.String) != "" {
			ts, err := parseTime(lastProbeRaw.String)
			if err != nil {
				return nil, fmt.Errorf("parse media_node %q last_probe_at: %w", n.ID, err)
			}
			n.LastProbeAt = &ts
		}
		createdAt, err := parseTime(createdAtRaw)
		if err != nil {
			return nil, fmt.Errorf("parse media_node %q created_at: %w", n.ID, err)
		}
		n.CreatedAt = createdAt
		updatedAt, err := parseTime(updatedAtRaw)
		if err != nil {
			return nil, fmt.Errorf("parse media_node %q updated_at: %w", n.ID, err)
		}
		n.UpdatedAt = updatedAt
		out = append(out, n)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("iterate media_nodes: %w", err)
	}
	return out, nil
}

// Save atomically replaces the media_nodes snapshot inside a single transaction.
func (p *MediaNodePersistence) Save(items []nodes.MediaNode) error {
	ctx := context.Background()
	tx, err := p.db.BeginTx(ctx, nil)
	if err != nil {
		return fmt.Errorf("begin media_nodes save tx: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	if _, err := tx.ExecContext(ctx, `DELETE FROM media_nodes`); err != nil {
		return fmt.Errorf("clear media_nodes: %w", err)
	}

	insertSQL := p.dialect.Rebind(`
		INSERT INTO media_nodes (
			id, name, region, ws_url, api_url, public_whip_url,
			api_key, api_secret, capabilities_json, enabled, is_default,
			priority, max_rooms, health_status, health_latency_ms,
			last_probe_at, created_at, updated_at
		) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
	`)

	for _, n := range items {
		id := strings.TrimSpace(n.ID)
		if id == "" {
			return errors.New("media node id must not be empty")
		}
		capsJSON, err := json.Marshal(n.Capabilities)
		if err != nil {
			return fmt.Errorf("encode capabilities for media node %q: %w", id, err)
		}
		var lastProbe sql.NullString
		if n.LastProbeAt != nil && !n.LastProbeAt.IsZero() {
			lastProbe = sql.NullString{String: formatTime(*n.LastProbeAt), Valid: true}
		}
		if _, err := tx.ExecContext(ctx, insertSQL,
			id,
			n.Name,
			n.Region,
			n.WSURL,
			n.APIURL,
			n.PublicWHIPURL,
			n.APIKey,
			n.APISecret,
			string(capsJSON),
			n.Enabled,
			n.IsDefault,
			n.Priority,
			n.MaxRooms,
			n.HealthStatus,
			n.HealthLatencyMs,
			lastProbe,
			formatTime(n.CreatedAt),
			formatTime(n.UpdatedAt),
		); err != nil {
			return fmt.Errorf("insert media node %q: %w", id, err)
		}
	}

	if err := tx.Commit(); err != nil {
		return fmt.Errorf("commit media_nodes save tx: %w", err)
	}
	return nil
}
