package migrate

import (
	"bufio"
	"bytes"
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/acl"
	"github.com/mumbo-org/mumbo/server/internal/audit"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/message"
	"github.com/mumbo-org/mumbo/server/internal/policy"
	"github.com/mumbo-org/mumbo/server/internal/storage/sqlstore"
)

// LegacyImportOptions specifies optional paths to legacy JSON/JSONL files
// for one-shot idempotent import into SQL storage.
type LegacyImportOptions struct {
	DataPath    string
	PolicyPath  string
	AuditPath   string
	ACLPath     string
	MessagePath string
}

// LegacyImportResult summarizes the records imported during ImportLegacyJSON.
type LegacyImportResult struct {
	Channels         int
	Bans             int
	AllowlistEntries int
	AuditEntries     int
	ACLs             int
	Messages         int
	ReadCursors      int
}

// TotalImported returns the total number of records imported across all domains.
func (r LegacyImportResult) TotalImported() int {
	return r.Channels + r.Bans + r.AllowlistEntries + r.AuditEntries + r.ACLs + r.Messages + r.ReadCursors
}

// ImportLegacyJSON performs an idempotent, one-shot import from legacy JSON/JSONL
// files into the migrated SQL database. Missing files are skipped; corrupt files
// fail fast before mutating the database. Re-running ImportLegacyJSON after a
// successful import is a no-op.
func ImportLegacyJSON(ctx context.Context, db *sql.DB, dialect sqlstore.Dialect, opts LegacyImportOptions) (LegacyImportResult, error) {
	if db == nil {
		return LegacyImportResult{}, errors.New("import legacy json: db must not be nil")
	}
	if !dialect.Valid() {
		return LegacyImportResult{}, fmt.Errorf("import legacy json: unsupported dialect %q", dialect)
	}

	var res LegacyImportResult

	if path := strings.TrimSpace(opts.DataPath); path != "" {
		n, err := importChannels(ctx, db, dialect, path)
		if err != nil {
			return res, err
		}
		res.Channels = n
	}

	if path := strings.TrimSpace(opts.PolicyPath); path != "" {
		bans, entries, err := importPolicy(ctx, db, dialect, path)
		if err != nil {
			return res, err
		}
		res.Bans = bans
		res.AllowlistEntries = entries
	}

	if path := strings.TrimSpace(opts.AuditPath); path != "" {
		n, err := importAudit(ctx, db, dialect, path)
		if err != nil {
			return res, err
		}
		res.AuditEntries = n
	}

	aclPath := strings.TrimSpace(opts.ACLPath)
	if aclPath == "" && strings.TrimSpace(opts.DataPath) != "" {
		aclPath = filepath.Join(filepath.Dir(strings.TrimSpace(opts.DataPath)), "acls.json")
	}
	if aclPath != "" {
		n, err := importACLs(ctx, db, dialect, aclPath)
		if err != nil {
			return res, err
		}
		res.ACLs = n
	}

	msgPath := strings.TrimSpace(opts.MessagePath)
	if msgPath == "" && strings.TrimSpace(opts.DataPath) != "" {
		msgPath = filepath.Join(filepath.Dir(strings.TrimSpace(opts.DataPath)), "messages.json")
	}
	if msgPath != "" {
		msgs, cursors, err := importMessages(ctx, db, dialect, msgPath)
		if err != nil {
			return res, err
		}
		res.Messages = msgs
		res.ReadCursors = cursors
	}

	return res, nil
}

func isAlreadyImported(ctx context.Context, db *sql.DB, dialect sqlstore.Dialect, sourceKey string) (bool, error) {
	var exists int
	err := db.QueryRowContext(ctx, dialect.Rebind(`SELECT 1 FROM legacy_imports WHERE source_key = ?`), sourceKey).Scan(&exists)
	if errors.Is(err, sql.ErrNoRows) {
		return false, nil
	}
	if err != nil {
		return false, fmt.Errorf("check legacy_imports %q: %w", sourceKey, err)
	}
	return true, nil
}

func markImportedTx(ctx context.Context, tx *sql.Tx, dialect sqlstore.Dialect, sourceKey string) error {
	_, err := tx.ExecContext(ctx, dialect.Rebind(`
		INSERT INTO legacy_imports (source_key, imported_at)
		VALUES (?, ?)
		ON CONFLICT(source_key) DO NOTHING
	`), sourceKey, time.Now().UTC().Format(time.RFC3339Nano))
	return err
}

func fileExists(path string) (bool, error) {
	info, err := os.Stat(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return false, nil
		}
		return false, err
	}
	if info.IsDir() {
		return false, fmt.Errorf("legacy path %q is a directory", path)
	}
	return true, nil
}

func importChannels(ctx context.Context, db *sql.DB, dialect sqlstore.Dialect, path string) (int, error) {
	done, err := isAlreadyImported(ctx, db, dialect, "channels")
	if err != nil || done {
		return 0, err
	}
	exists, err := fileExists(path)
	if err != nil || !exists {
		return 0, err
	}

	// Validate strictly via existing JSONFilePersistence + NewPersistentStore before writing.
	fp, err := channel.NewJSONFilePersistence(path)
	if err != nil {
		return 0, fmt.Errorf("import channels: %w", err)
	}
	loaded, err := fp.Load()
	if err != nil {
		return 0, fmt.Errorf("import channels: %w", err)
	}
	if _, err := channel.NewPersistentStore(fp); err != nil {
		return 0, fmt.Errorf("import channels validation: %w", err)
	}

	// Also verify parent references exist within the imported set (or root).
	idSet := make(map[string]struct{}, len(loaded)+1)
	idSet[channel.RootChannelID] = struct{}{}
	for _, ch := range loaded {
		idSet[strings.TrimSpace(ch.ID)] = struct{}{}
	}
	for _, ch := range loaded {
		if ch.ParentID != nil && strings.TrimSpace(*ch.ParentID) != "" {
			if _, ok := idSet[strings.TrimSpace(*ch.ParentID)]; !ok {
				return 0, fmt.Errorf("import channels: channel %q references missing parent %q", ch.ID, *ch.ParentID)
			}
		}
	}

	// Persist via ChannelPersistence if channels table is currently empty.
	var existingCount int
	if err := db.QueryRowContext(ctx, `SELECT COUNT(*) FROM channels`).Scan(&existingCount); err != nil {
		return 0, fmt.Errorf("import channels count existing: %w", err)
	}
	if existingCount == 0 && len(loaded) > 0 {
		sqlPersist := sqlstore.NewChannelPersistence(db, dialect)
		if err := sqlPersist.Save(loaded); err != nil {
			return 0, fmt.Errorf("import channels save: %w", err)
		}
	}

	tx, err := db.BeginTx(ctx, nil)
	if err != nil {
		return 0, err
	}
	defer func() { _ = tx.Rollback() }()
	if err := markImportedTx(ctx, tx, dialect, "channels"); err != nil {
		return 0, fmt.Errorf("mark channels imported: %w", err)
	}
	if err := tx.Commit(); err != nil {
		return 0, err
	}
	if existingCount > 0 {
		return 0, nil
	}
	return len(loaded), nil
}

func importPolicy(ctx context.Context, db *sql.DB, dialect sqlstore.Dialect, path string) (int, int, error) {
	done, err := isAlreadyImported(ctx, db, dialect, "policy")
	if err != nil || done {
		return 0, 0, err
	}
	exists, err := fileExists(path)
	if err != nil || !exists {
		return 0, 0, err
	}

	// Strict validation via policy.NewFileStore (rejects corrupt JSON, bad CIDRs, etc.).
	fileStore, err := policy.NewFileStore(path)
	if err != nil {
		return 0, 0, fmt.Errorf("import policy: %w", err)
	}
	bans, err := fileStore.ListBans(ctx, true)
	if err != nil {
		return 0, 0, fmt.Errorf("import policy list bans: %w", err)
	}
	allowlist, err := fileStore.GetAllowlist(ctx)
	if err != nil {
		return 0, 0, fmt.Errorf("import policy get allowlist: %w", err)
	}

	tx, err := db.BeginTx(ctx, nil)
	if err != nil {
		return 0, 0, err
	}
	defer func() { _ = tx.Rollback() }()

	for _, b := range bans {
		var expiresDB sql.NullString
		if b.ExpiresAt != nil {
			expiresDB = sql.NullString{String: b.ExpiresAt.UTC().Format(time.RFC3339Nano), Valid: true}
		}
		if _, err := tx.ExecContext(ctx, dialect.Rebind(`
			INSERT INTO policy_bans (
				id, identity, ip_cidr, reason, expires_at, version, created_by, created_at, updated_at
			) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
			ON CONFLICT(id) DO NOTHING
		`),
			b.ID,
			b.Identity,
			b.IPCIDR,
			b.Reason,
			expiresDB,
			b.Version,
			b.CreatedBy,
			b.CreatedAt.UTC().Format(time.RFC3339Nano),
			b.UpdatedAt.UTC().Format(time.RFC3339Nano),
		); err != nil {
			return 0, 0, fmt.Errorf("import policy ban %q: %w", b.ID, err)
		}
	}

	if _, err := tx.ExecContext(ctx, dialect.Rebind(`
		INSERT INTO policy_allowlist_meta (id, mode, version, updated_at)
		VALUES (1, ?, ?, ?)
		ON CONFLICT(id) DO NOTHING
	`), string(allowlist.Mode), allowlist.Version, allowlist.UpdatedAt.UTC().Format(time.RFC3339Nano)); err != nil {
		return 0, 0, fmt.Errorf("import policy allowlist meta: %w", err)
	}

	for _, e := range allowlist.Entries {
		key := strings.ToLower(strings.TrimSpace(e.Identity))
		if _, err := tx.ExecContext(ctx, dialect.Rebind(`
			INSERT INTO policy_allowlist_entries (
				identity_key, identity, note, version, created_by, created_at, updated_at
			) VALUES (?, ?, ?, ?, ?, ?, ?)
			ON CONFLICT(identity_key) DO NOTHING
		`),
			key,
			e.Identity,
			e.Note,
			e.Version,
			e.CreatedBy,
			e.CreatedAt.UTC().Format(time.RFC3339Nano),
			e.UpdatedAt.UTC().Format(time.RFC3339Nano),
		); err != nil {
			return 0, 0, fmt.Errorf("import policy allowlist entry %q: %w", e.Identity, err)
		}
	}

	if err := markImportedTx(ctx, tx, dialect, "policy"); err != nil {
		return 0, 0, fmt.Errorf("mark policy imported: %w", err)
	}
	if err := tx.Commit(); err != nil {
		return 0, 0, err
	}
	return len(bans), len(allowlist.Entries), nil
}

func importAudit(ctx context.Context, db *sql.DB, dialect sqlstore.Dialect, path string) (int, error) {
	done, err := isAlreadyImported(ctx, db, dialect, "audit")
	if err != nil || done {
		return 0, err
	}
	exists, err := fileExists(path)
	if err != nil || !exists {
		return 0, err
	}

	entries, err := parseAuditJSONLFile(path)
	if err != nil {
		return 0, fmt.Errorf("import audit: %w", err)
	}

	tx, err := db.BeginTx(ctx, nil)
	if err != nil {
		return 0, err
	}
	defer func() { _ = tx.Rollback() }()

	for i, entry := range entries {
		id := strings.TrimSpace(entry.ID)
		if id == "" {
			id = fmt.Sprintf("legacy-%d", i+1)
		}
		ts := entry.Timestamp
		if ts.IsZero() {
			ts = time.Now().UTC()
		} else {
			ts = ts.UTC()
		}
		outcome := events.RedactString(strings.TrimSpace(entry.Outcome))
		if outcome == "" {
			outcome = "success"
		}
		meta := events.RedactMap(entry.Metadata)
		var metaJSON string
		if len(meta) > 0 {
			raw, err := json.Marshal(meta)
			if err != nil {
				return 0, fmt.Errorf("encode imported audit metadata: %w", err)
			}
			metaJSON = string(raw)
		}

		if _, err := tx.ExecContext(ctx, dialect.Rebind(`
			INSERT INTO audit_entries (
				id, timestamp, actor, role, action, target, reason, client_ip, outcome, metadata_json
			) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
			ON CONFLICT(id) DO NOTHING
		`),
			id,
			ts.Format(time.RFC3339Nano),
			events.RedactString(strings.TrimSpace(entry.Actor)),
			events.RedactString(strings.TrimSpace(entry.Role)),
			events.RedactString(strings.TrimSpace(entry.Action)),
			events.RedactString(strings.TrimSpace(entry.Target)),
			events.RedactString(strings.TrimSpace(entry.Reason)),
			events.RedactString(strings.TrimSpace(entry.ClientIP)),
			outcome,
			metaJSON,
		); err != nil {
			return 0, fmt.Errorf("import audit entry %q: %w", id, err)
		}
	}

	if err := markImportedTx(ctx, tx, dialect, "audit"); err != nil {
		return 0, fmt.Errorf("mark audit imported: %w", err)
	}
	if err := tx.Commit(); err != nil {
		return 0, err
	}
	return len(entries), nil
}

func parseAuditJSONLFile(path string) ([]audit.Entry, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer func() { _ = f.Close() }()

	reader := bufio.NewReaderSize(f, 64*1024)
	var entries []audit.Entry
	lineNum := 0
	for {
		line, err := reader.ReadBytes('\n')
		if errors.Is(err, io.EOF) && len(line) == 0 {
			break
		}
		if err != nil && !errors.Is(err, io.EOF) {
			return nil, fmt.Errorf("read audit line %d: %w", lineNum+1, err)
		}
		lineNum++
		trimmed := bytes.TrimSpace(line)
		if len(trimmed) == 0 {
			if errors.Is(err, io.EOF) {
				break
			}
			continue
		}
		var entry audit.Entry
		if err := json.Unmarshal(trimmed, &entry); err != nil {
			return nil, fmt.Errorf("parse audit line %d: %w", lineNum, err)
		}
		entries = append(entries, entry)
		if errors.Is(err, io.EOF) {
			break
		}
	}
	return entries, nil
}

func importACLs(ctx context.Context, db *sql.DB, dialect sqlstore.Dialect, path string) (int, error) {
	done, err := isAlreadyImported(ctx, db, dialect, "acls")
	if err != nil || done {
		return 0, err
	}
	exists, err := fileExists(path)
	if err != nil || !exists {
		return 0, err
	}

	fileStore, err := acl.NewFileStore(path)
	if err != nil {
		return 0, fmt.Errorf("import acls: %w", err)
	}
	all, err := fileStore.List(ctx)
	if err != nil {
		return 0, fmt.Errorf("import acls list: %w", err)
	}

	tx, err := db.BeginTx(ctx, nil)
	if err != nil {
		return 0, err
	}
	defer func() { _ = tx.Rollback() }()

	for _, item := range all {
		rules := item.Rules
		if rules == nil {
			rules = []acl.Rule{}
		}
		rulesBytes, err := json.Marshal(rules)
		if err != nil {
			return 0, fmt.Errorf("encode imported acl rules %q: %w", item.ChannelID, err)
		}
		if _, err := tx.ExecContext(ctx, dialect.Rebind(`
			INSERT INTO channel_acls (channel_id, inherit_parent_acl, rules_json, version, updated_at)
			VALUES (?, ?, ?, ?, ?)
			ON CONFLICT(channel_id) DO NOTHING
		`), item.ChannelID, item.InheritParentACL, string(rulesBytes), item.Version, item.UpdatedAt.UTC().Format(time.RFC3339Nano)); err != nil {
			return 0, fmt.Errorf("import acl %q: %w", item.ChannelID, err)
		}
	}

	if err := markImportedTx(ctx, tx, dialect, "acls"); err != nil {
		return 0, fmt.Errorf("mark acls imported: %w", err)
	}
	if err := tx.Commit(); err != nil {
		return 0, err
	}
	return len(all), nil
}

type legacyMessageReadCursor struct {
	Identity          string    `json:"identity"`
	ChannelID         string    `json:"channel_id"`
	LastReadMessageID string    `json:"last_read_message_id"`
	UpdatedAt         time.Time `json:"updated_at"`
}

type legacyMessagesSnapshot struct {
	SchemaVersion int                       `json:"schema_version"`
	NextSeq       uint64                    `json:"next_seq"`
	Messages      []message.Message         `json:"messages"`
	ReadCursors   []legacyMessageReadCursor `json:"read_cursors,omitempty"`
}

func importMessages(ctx context.Context, db *sql.DB, dialect sqlstore.Dialect, path string) (int, int, error) {
	done, err := isAlreadyImported(ctx, db, dialect, "messages")
	if err != nil || done {
		return 0, 0, err
	}
	exists, err := fileExists(path)
	if err != nil || !exists {
		return 0, 0, err
	}

	data, err := os.ReadFile(path)
	if err != nil {
		return 0, 0, fmt.Errorf("import messages read: %w", err)
	}
	var snap legacyMessagesSnapshot
	if len(bytes.TrimSpace(data)) > 0 {
		if err := json.Unmarshal(data, &snap); err != nil {
			return 0, 0, fmt.Errorf("import messages decode %q: %w", path, err)
		}
		if snap.SchemaVersion != 0 && snap.SchemaVersion != 1 {
			return 0, 0, fmt.Errorf("import messages unsupported schema_version %d", snap.SchemaVersion)
		}
	}

	sort.Slice(snap.Messages, func(i, j int) bool {
		return snap.Messages[i].Seq < snap.Messages[j].Seq
	})

	tx, err := db.BeginTx(ctx, nil)
	if err != nil {
		return 0, 0, err
	}
	defer func() { _ = tx.Rollback() }()

	for i, m := range snap.Messages {
		seq := m.Seq
		if seq == 0 {
			seq = uint64(i + 1)
		}
		var attachmentsJSON string
		if len(m.AttachmentIDs) > 0 {
			raw, err := json.Marshal(m.AttachmentIDs)
			if err != nil {
				return 0, 0, fmt.Errorf("encode imported message %q attachment_ids: %w", m.ID, err)
			}
			attachmentsJSON = string(raw)
		}
		if _, err := tx.ExecContext(ctx, dialect.Rebind(`
			INSERT INTO messages (
				seq, id, client_msg_id, scope, channel_id, sender_identity, sender_display_name,
				recipient_identity, body, format, reply_to_id, tree_root_id, attachment_ids_json, created_at
			) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
			ON CONFLICT(id) DO NOTHING
		`),
			seq,
			m.ID,
			m.ClientMsgID,
			string(m.Scope),
			m.ChannelID,
			m.SenderIdentity,
			m.SenderDisplayName,
			m.RecipientIdentity,
			m.Body,
			string(m.Format),
			m.ReplyToID,
			m.TreeRootID,
			attachmentsJSON,
			m.CreatedAt.UTC().Format(time.RFC3339Nano),
		); err != nil {
			return 0, 0, fmt.Errorf("import message %q: %w", m.ID, err)
		}
	}

	cursorCount := 0
	for _, rc := range snap.ReadCursors {
		if strings.TrimSpace(rc.Identity) == "" || strings.TrimSpace(rc.ChannelID) == "" {
			continue
		}
		if _, err := tx.ExecContext(ctx, dialect.Rebind(`
			INSERT INTO message_read_cursors (identity, channel_id, last_read_message_id, updated_at)
			VALUES (?, ?, ?, ?)
			ON CONFLICT(identity, channel_id) DO NOTHING
		`), rc.Identity, rc.ChannelID, rc.LastReadMessageID, rc.UpdatedAt.UTC().Format(time.RFC3339Nano)); err != nil {
			return 0, 0, fmt.Errorf("import message read cursor: %w", err)
		}
		cursorCount++
	}

	if err := markImportedTx(ctx, tx, dialect, "messages"); err != nil {
		return 0, 0, fmt.Errorf("mark messages imported: %w", err)
	}
	if err := tx.Commit(); err != nil {
		return 0, 0, err
	}
	return len(snap.Messages), cursorCount, nil
}
