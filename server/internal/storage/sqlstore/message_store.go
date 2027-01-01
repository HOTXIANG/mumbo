package sqlstore

import (
	"context"
	"crypto/rand"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/mumbo-org/mumbo/server/internal/message"
)

// MessageStore implements message.MessageStore backed by SQLite or PostgreSQL.
type MessageStore struct {
	db      *sql.DB
	dialect Dialect
	now     func() time.Time
}

// NewMessageStore constructs a SQL-backed message.MessageStore.
func NewMessageStore(db *sql.DB, dialect Dialect, now func() time.Time) *MessageStore {
	if now == nil {
		now = func() time.Time { return time.Now().UTC() }
	}
	return &MessageStore{
		db:      db,
		dialect: dialect,
		now:     func() time.Time { return now().UTC() },
	}
}

// Compile-time interface check.
var _ message.MessageStore = (*MessageStore)(nil)

func validateMsgIdentity(name, raw string, required bool) (string, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		if required {
			return "", fmt.Errorf("%w: %s is required", message.ErrInvalidInput, name)
		}
		return "", nil
	}
	if !utf8.ValidString(trimmed) || msgContainsControl(trimmed) {
		return "", fmt.Errorf("%w: %s contains invalid control characters", message.ErrInvalidInput, name)
	}
	if utf8.RuneCountInString(trimmed) > message.MaxIdentityLength {
		return "", fmt.Errorf("%w: %s exceeds maximum length of %d", message.ErrInvalidInput, name, message.MaxIdentityLength)
	}
	return trimmed, nil
}

func sanitizeMsgDisplayName(raw string) (string, error) {
	if raw == "" {
		return "", nil
	}
	if !utf8.ValidString(raw) {
		return "", fmt.Errorf("%w: sender_display_name must be valid UTF-8", message.ErrInvalidInput)
	}
	var b strings.Builder
	b.Grow(len(raw))
	for _, r := range raw {
		if unicode.IsControl(r) {
			continue
		}
		b.WriteRune(r)
	}
	cleaned := strings.TrimSpace(b.String())
	if utf8.RuneCountInString(cleaned) > message.MaxDisplayNameLength {
		return "", fmt.Errorf("%w: sender_display_name exceeds maximum length of %d", message.ErrInvalidInput, message.MaxDisplayNameLength)
	}
	return cleaned, nil
}

func validateMsgOptionalID(name, raw string) (string, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "", nil
	}
	if !utf8.ValidString(trimmed) || msgContainsControl(trimmed) {
		return "", fmt.Errorf("%w: %s contains invalid characters", message.ErrInvalidInput, name)
	}
	if utf8.RuneCountInString(trimmed) > message.MaxReplyToIDLength {
		return "", fmt.Errorf("%w: %s exceeds maximum length of %d", message.ErrInvalidInput, name, message.MaxReplyToIDLength)
	}
	return trimmed, nil
}

func msgContainsControl(s string) bool {
	for _, r := range s {
		if unicode.IsControl(r) {
			return true
		}
	}
	return false
}

func makeMsgID(seq uint64) string {
	var buf [4]byte
	_, _ = rand.Read(buf[:])
	return fmt.Sprintf("msg-%012d-%s", seq, hex.EncodeToString(buf[:]))
}

func normalizeMsgListLimit(limit int) (int, error) {
	if limit == 0 {
		return message.DefaultListLimit, nil
	}
	if limit < 0 || limit > message.MaxListLimit {
		return 0, fmt.Errorf("%w: limit must be between 1 and %d", message.ErrInvalidInput, message.MaxListLimit)
	}
	return limit, nil
}

func validateMsgAttachmentIDs(raw []string) ([]string, error) {
	if len(raw) == 0 {
		return nil, nil
	}
	if len(raw) > message.MaxAttachmentsPerMessage {
		return nil, fmt.Errorf("%w: attachment_ids exceeds maximum of %d", message.ErrInvalidInput, message.MaxAttachmentsPerMessage)
	}
	seen := make(map[string]struct{}, len(raw))
	out := make([]string, 0, len(raw))
	for _, item := range raw {
		id, err := validateMsgOptionalID("attachment_id", item)
		if err != nil {
			return nil, err
		}
		if id == "" {
			return nil, fmt.Errorf("%w: attachment_ids must not contain empty values", message.ErrInvalidInput)
		}
		if _, dup := seen[id]; dup {
			continue
		}
		seen[id] = struct{}{}
		out = append(out, id)
	}
	return out, nil
}

func encodeAttachmentIDs(ids []string) (string, error) {
	if len(ids) == 0 {
		return "", nil
	}
	raw, err := json.Marshal(ids)
	if err != nil {
		return "", err
	}
	return string(raw), nil
}

func encodeMentionIdentities(ids []string) (string, error) {
	if len(ids) == 0 {
		return "", nil
	}
	raw, err := json.Marshal(ids)
	if err != nil {
		return "", err
	}
	return string(raw), nil
}

func scanMessage(scanner interface {
	Scan(dest ...any) error
}) (message.Message, error) {
	var (
		m              message.Message
		scopeStr       string
		formatStr      string
		attachmentsRaw string
		mentionsRaw    string
		mentionAll     bool
		createdRaw     string
		editedRaw      sql.NullString
		deletedRaw     sql.NullString
	)
	if err := scanner.Scan(
		&m.Seq,
		&m.ID,
		&m.ClientMsgID,
		&scopeStr,
		&m.ChannelID,
		&m.SenderIdentity,
		&m.SenderDisplayName,
		&m.RecipientIdentity,
		&m.Body,
		&formatStr,
		&m.ReplyToID,
		&m.TreeRootID,
		&attachmentsRaw,
		&mentionsRaw,
		&mentionAll,
		&createdRaw,
		&editedRaw,
		&deletedRaw,
	); err != nil {
		return message.Message{}, err
	}
	m.Scope = message.Scope(scopeStr)
	m.Format = message.Format(formatStr)
	if strings.TrimSpace(attachmentsRaw) != "" {
		if err := json.Unmarshal([]byte(attachmentsRaw), &m.AttachmentIDs); err != nil {
			return message.Message{}, fmt.Errorf("parse message %q attachment_ids: %w", m.ID, err)
		}
		if len(m.AttachmentIDs) == 0 {
			m.AttachmentIDs = nil
		}
	}
	if strings.TrimSpace(mentionsRaw) != "" {
		if err := json.Unmarshal([]byte(mentionsRaw), &m.MentionIdentities); err != nil {
			return message.Message{}, fmt.Errorf("parse message %q mention_identities: %w", m.ID, err)
		}
		if len(m.MentionIdentities) == 0 {
			m.MentionIdentities = nil
		}
	}
	m.MentionAll = mentionAll
	ts, err := parseTime(createdRaw)
	if err != nil {
		return message.Message{}, fmt.Errorf("parse message %q created_at: %w", m.ID, err)
	}
	m.CreatedAt = ts
	if editedRaw.Valid && strings.TrimSpace(editedRaw.String) != "" {
		ets, err := parseTime(editedRaw.String)
		if err != nil {
			return message.Message{}, fmt.Errorf("parse message %q edited_at: %w", m.ID, err)
		}
		m.EditedAt = &ets
	}
	if deletedRaw.Valid && strings.TrimSpace(deletedRaw.String) != "" {
		dts, err := parseTime(deletedRaw.String)
		if err != nil {
			return message.Message{}, fmt.Errorf("parse message %q deleted_at: %w", m.ID, err)
		}
		m.DeletedAt = &dts
	}
	return m, nil
}

// Create persists a single channel or direct message idempotently by client_msg_id.
func (s *MessageStore) Create(in message.CreateInput) (message.Message, bool, error) {
	clientMsgID, err := message.ValidateClientMsgID(in.ClientMsgID)
	if err != nil {
		return message.Message{}, false, err
	}
	if in.Scope != message.ScopeChannel && in.Scope != message.ScopeDirect {
		return message.Message{}, false, fmt.Errorf("%w: scope must be %q or %q", message.ErrInvalidInput, message.ScopeChannel, message.ScopeDirect)
	}
	senderID, err := validateMsgIdentity("sender_identity", in.SenderIdentity, true)
	if err != nil {
		return message.Message{}, false, err
	}
	displayName, err := sanitizeMsgDisplayName(in.SenderDisplayName)
	if err != nil {
		return message.Message{}, false, err
	}
	format, err := message.NormalizeFormat(in.Format)
	if err != nil {
		return message.Message{}, false, err
	}
	attachmentIDs, err := validateMsgAttachmentIDs(in.AttachmentIDs)
	if err != nil {
		return message.Message{}, false, err
	}
	mentionIdentities, err := message.ValidateMentionIdentities(in.MentionIdentities)
	if err != nil {
		return message.Message{}, false, err
	}
	if in.Scope == message.ScopeDirect && in.MentionAll {
		return message.Message{}, false, fmt.Errorf("%w: mention_all is not allowed on direct messages", message.ErrInvalidInput)
	}
	var body string
	if strings.TrimSpace(in.Body) != "" || len(attachmentIDs) == 0 {
		body, err = message.SanitizeAndValidateBody(in.Body)
		if err != nil {
			return message.Message{}, false, err
		}
	}
	replyToID, err := validateMsgOptionalID("reply_to_id", in.ReplyToID)
	if err != nil {
		return message.Message{}, false, err
	}

	var channelID, recipientID string
	if in.Scope == message.ScopeChannel {
		channelID, err = validateMsgIdentity("channel_id", in.ChannelID, true)
		if err != nil {
			return message.Message{}, false, err
		}
		if strings.TrimSpace(in.RecipientIdentity) != "" {
			return message.Message{}, false, fmt.Errorf("%w: recipient_identity must be empty for channel messages", message.ErrInvalidInput)
		}
	} else {
		recipientID, err = validateMsgIdentity("recipient_identity", in.RecipientIdentity, true)
		if err != nil {
			return message.Message{}, false, err
		}
		if strings.TrimSpace(in.ChannelID) != "" {
			return message.Message{}, false, fmt.Errorf("%w: channel_id must be empty for direct messages", message.ErrInvalidInput)
		}
	}

	ctx := context.Background()
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return message.Message{}, false, fmt.Errorf("begin create message tx: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	// Check idempotency by client_msg_id.
	existing, err := scanMessage(tx.QueryRowContext(ctx, s.dialect.Rebind(`
		SELECT seq, id, client_msg_id, scope, channel_id, sender_identity, sender_display_name,
		       recipient_identity, body, format, reply_to_id, tree_root_id, attachment_ids_json, mention_identities_json, mention_all, created_at, edited_at, deleted_at
		FROM messages
		WHERE client_msg_id = ?
		ORDER BY seq ASC
		LIMIT 1
	`), clientMsgID))
	if err == nil {
		if existing.Scope != in.Scope ||
			existing.SenderIdentity != senderID ||
			existing.ChannelID != channelID ||
			existing.RecipientIdentity != recipientID {
			return message.Message{}, false, message.ErrIdempotencyConflict
		}
		return existing, true, nil
	} else if !errors.Is(err, sql.ErrNoRows) {
		return message.Message{}, false, fmt.Errorf("check message idempotency: %w", err)
	}

	var maxSeq uint64
	if err := tx.QueryRowContext(ctx, `SELECT COALESCE(MAX(seq), 0) FROM messages`).Scan(&maxSeq); err != nil {
		return message.Message{}, false, fmt.Errorf("query max message seq: %w", err)
	}
	attachmentsJSON, err := encodeAttachmentIDs(attachmentIDs)
	if err != nil {
		return message.Message{}, false, fmt.Errorf("encode attachment_ids: %w", err)
	}
	mentionsJSON, err := encodeMentionIdentities(mentionIdentities)
	if err != nil {
		return message.Message{}, false, fmt.Errorf("encode mention_identities: %w", err)
	}
	seq := maxSeq + 1
	msg := message.Message{
		ID:                makeMsgID(seq),
		Seq:               seq,
		ClientMsgID:       clientMsgID,
		Scope:             in.Scope,
		ChannelID:         channelID,
		SenderIdentity:    senderID,
		SenderDisplayName: displayName,
		RecipientIdentity: recipientID,
		Body:              body,
		Format:            format,
		ReplyToID:         replyToID,
		AttachmentIDs:     attachmentIDs,
		MentionIdentities: mentionIdentities,
		MentionAll:        in.MentionAll,
		CreatedAt:         s.now(),
	}

	if _, err := tx.ExecContext(ctx, s.dialect.Rebind(`
		INSERT INTO messages (
			seq, id, client_msg_id, scope, channel_id, sender_identity, sender_display_name,
			recipient_identity, body, format, reply_to_id, tree_root_id, attachment_ids_json, mention_identities_json, mention_all, created_at
		) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
	`),
		msg.Seq,
		msg.ID,
		msg.ClientMsgID,
		string(msg.Scope),
		msg.ChannelID,
		msg.SenderIdentity,
		msg.SenderDisplayName,
		msg.RecipientIdentity,
		msg.Body,
		string(msg.Format),
		msg.ReplyToID,
		msg.TreeRootID,
		attachmentsJSON,
		mentionsJSON,
		msg.MentionAll,
		formatTime(msg.CreatedAt),
	); err != nil {
		return message.Message{}, false, fmt.Errorf("insert message: %w", err)
	}

	if err := tx.Commit(); err != nil {
		return message.Message{}, false, fmt.Errorf("commit create message tx: %w", err)
	}
	return msg, false, nil
}

// CreateTreeBroadcast atomically persists a tree broadcast across TargetChannelIDs.
func (s *MessageStore) CreateTreeBroadcast(in message.TreeBroadcastInput) ([]message.Message, bool, error) {
	clientMsgID, err := message.ValidateClientMsgID(in.ClientMsgID)
	if err != nil {
		return nil, false, err
	}
	rootID, err := validateMsgIdentity("root_channel_id", in.RootChannelID, true)
	if err != nil {
		return nil, false, err
	}
	senderID, err := validateMsgIdentity("sender_identity", in.SenderIdentity, true)
	if err != nil {
		return nil, false, err
	}
	displayName, err := sanitizeMsgDisplayName(in.SenderDisplayName)
	if err != nil {
		return nil, false, err
	}
	format, err := message.NormalizeFormat(in.Format)
	if err != nil {
		return nil, false, err
	}
	attachmentIDs, err := validateMsgAttachmentIDs(in.AttachmentIDs)
	if err != nil {
		return nil, false, err
	}
	mentionIdentities, err := message.ValidateMentionIdentities(in.MentionIdentities)
	if err != nil {
		return nil, false, err
	}
	var body string
	if strings.TrimSpace(in.Body) != "" || len(attachmentIDs) == 0 {
		body, err = message.SanitizeAndValidateBody(in.Body)
		if err != nil {
			return nil, false, err
		}
	}
	replyToID, err := validateMsgOptionalID("reply_to_id", in.ReplyToID)
	if err != nil {
		return nil, false, err
	}

	if len(in.TargetChannelIDs) == 0 {
		return nil, false, fmt.Errorf("%w: at least one target channel is required", message.ErrInvalidInput)
	}
	seenTargets := make(map[string]struct{}, len(in.TargetChannelIDs))
	targets := make([]string, 0, len(in.TargetChannelIDs))
	for _, raw := range in.TargetChannelIDs {
		tid, err := validateMsgIdentity("target_channel_id", raw, true)
		if err != nil {
			return nil, false, err
		}
		if _, dup := seenTargets[tid]; dup {
			continue
		}
		seenTargets[tid] = struct{}{}
		targets = append(targets, tid)
	}
	if len(targets) > message.MaxTreeBroadcastChannels {
		return nil, false, fmt.Errorf("%w: tree broadcast target count %d exceeds limit %d", message.ErrBodyTooLarge, len(targets), message.MaxTreeBroadcastChannels)
	}

	ctx := context.Background()
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return nil, false, fmt.Errorf("begin tree broadcast tx: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	// Check existing tree broadcast with same (sender_identity, root_channel_id, client_msg_id).
	rows, err := tx.QueryContext(ctx, s.dialect.Rebind(`
		SELECT seq, id, client_msg_id, scope, channel_id, sender_identity, sender_display_name,
		       recipient_identity, body, format, reply_to_id, tree_root_id, attachment_ids_json, mention_identities_json, mention_all, created_at, edited_at, deleted_at
		FROM messages
		WHERE client_msg_id = ?
		ORDER BY seq ASC
	`), clientMsgID)
	if err != nil {
		return nil, false, fmt.Errorf("check tree broadcast idempotency: %w", err)
	}
	var existing []message.Message
	for rows.Next() {
		m, err := scanMessage(rows)
		if err != nil {
			_ = rows.Close()
			return nil, false, err
		}
		existing = append(existing, m)
	}
	if err := rows.Close(); err != nil {
		return nil, false, err
	}
	if err := rows.Err(); err != nil {
		return nil, false, err
	}

	if len(existing) > 0 {
		var matched []message.Message
		for _, m := range existing {
			if m.Scope != message.ScopeTree {
				return nil, false, message.ErrIdempotencyConflict
			}
			if m.SenderIdentity == senderID && m.TreeRootID == rootID {
				matched = append(matched, m)
			}
		}
		if len(matched) > 0 {
			return matched, true, nil
		}
	}

	var maxSeq uint64
	if err := tx.QueryRowContext(ctx, `SELECT COALESCE(MAX(seq), 0) FROM messages`).Scan(&maxSeq); err != nil {
		return nil, false, fmt.Errorf("query max message seq: %w", err)
	}

	attachmentsJSON, err := encodeAttachmentIDs(attachmentIDs)
	if err != nil {
		return nil, false, fmt.Errorf("encode attachment_ids: %w", err)
	}
	mentionsJSON, err := encodeMentionIdentities(mentionIdentities)
	if err != nil {
		return nil, false, fmt.Errorf("encode mention_identities: %w", err)
	}
	now := s.now()
	created := make([]message.Message, 0, len(targets))
	insertSQL := s.dialect.Rebind(`
		INSERT INTO messages (
			seq, id, client_msg_id, scope, channel_id, sender_identity, sender_display_name,
			recipient_identity, body, format, reply_to_id, tree_root_id, attachment_ids_json, mention_identities_json, mention_all, created_at
		) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
	`)
	for _, tid := range targets {
		maxSeq++
		msg := message.Message{
			ID:                makeMsgID(maxSeq),
			Seq:               maxSeq,
			ClientMsgID:       clientMsgID,
			Scope:             message.ScopeTree,
			ChannelID:         tid,
			SenderIdentity:    senderID,
			SenderDisplayName: displayName,
			Body:              body,
			Format:            format,
			ReplyToID:         replyToID,
			TreeRootID:        rootID,
			AttachmentIDs:     attachmentIDs,
			MentionIdentities: slices.Clone(mentionIdentities),
			MentionAll:        in.MentionAll,
			CreatedAt:         now,
		}
		if _, err := tx.ExecContext(ctx, insertSQL,
			msg.Seq,
			msg.ID,
			msg.ClientMsgID,
			string(msg.Scope),
			msg.ChannelID,
			msg.SenderIdentity,
			msg.SenderDisplayName,
			msg.RecipientIdentity,
			msg.Body,
			string(msg.Format),
			msg.ReplyToID,
			msg.TreeRootID,
			attachmentsJSON,
			mentionsJSON,
			msg.MentionAll,
			formatTime(msg.CreatedAt),
		); err != nil {
			return nil, false, fmt.Errorf("insert tree broadcast message: %w", err)
		}
		created = append(created, msg)
	}

	if err := tx.Commit(); err != nil {
		return nil, false, fmt.Errorf("commit tree broadcast tx: %w", err)
	}
	return created, false, nil
}

func (s *MessageStore) resolveBeforeSeq(ctx context.Context, raw string, matches func(message.Message) bool) (uint64, bool, error) {
	cursor := strings.TrimSpace(raw)
	if cursor == "" {
		return 0, false, nil
	}
	m, err := scanMessage(s.db.QueryRowContext(ctx, s.dialect.Rebind(`
		SELECT seq, id, client_msg_id, scope, channel_id, sender_identity, sender_display_name,
		       recipient_identity, body, format, reply_to_id, tree_root_id, attachment_ids_json, mention_identities_json, mention_all, created_at, edited_at, deleted_at
		FROM messages
		WHERE id = ?
	`), cursor))
	if err == nil {
		if matches != nil && !matches(m) {
			return 0, false, fmt.Errorf("%w: unknown cursor %q", message.ErrInvalidCursor, cursor)
		}
		return m.Seq, true, nil
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return 0, false, fmt.Errorf("resolve message cursor: %w", err)
	}
	if seq, err := strconv.ParseUint(cursor, 10, 64); err == nil && seq > 0 {
		return seq, true, nil
	}
	return 0, false, fmt.Errorf("%w: unknown cursor %q", message.ErrInvalidCursor, cursor)
}

func buildMsgListResult(matched []message.Message, limit int) message.ListResult {
	hasMore := len(matched) > limit
	if hasMore {
		matched = matched[:limit]
	}
	if matched == nil {
		matched = []message.Message{}
	}
	nextCursor := ""
	if hasMore && len(matched) > 0 {
		nextCursor = matched[len(matched)-1].ID
	}
	return message.ListResult{
		Messages:   matched,
		NextCursor: nextCursor,
		HasMore:    hasMore,
	}
}

// ListChannelMessages returns newest-first paginated history for channelID.
func (s *MessageStore) ListChannelMessages(channelID string, opts message.ListOptions) (message.ListResult, error) {
	cid, err := validateMsgIdentity("channel_id", channelID, true)
	if err != nil {
		return message.ListResult{}, err
	}
	limit, err := normalizeMsgListLimit(opts.Limit)
	if err != nil {
		return message.ListResult{}, err
	}

	ctx := context.Background()
	beforeSeq, hasBefore, err := s.resolveBeforeSeq(ctx, opts.Before, func(m message.Message) bool {
		return (m.Scope == message.ScopeChannel || m.Scope == message.ScopeTree) && m.ChannelID == cid
	})
	if err != nil {
		return message.ListResult{}, err
	}

	query := `
		SELECT seq, id, client_msg_id, scope, channel_id, sender_identity, sender_display_name,
		       recipient_identity, body, format, reply_to_id, tree_root_id, attachment_ids_json, mention_identities_json, mention_all, created_at, edited_at, deleted_at
		FROM messages
		WHERE scope IN ('channel', 'tree') AND channel_id = ?
	`
	args := []any{cid}
	if hasBefore {
		query += ` AND seq < ?`
		args = append(args, beforeSeq)
	}
	query += ` ORDER BY seq DESC LIMIT ?`
	args = append(args, limit+1)

	rows, err := s.db.QueryContext(ctx, s.dialect.Rebind(query), args...)
	if err != nil {
		return message.ListResult{}, fmt.Errorf("list channel messages: %w", err)
	}
	defer func() { _ = rows.Close() }()

	matched := make([]message.Message, 0, limit+1)
	for rows.Next() {
		m, err := scanMessage(rows)
		if err != nil {
			return message.ListResult{}, err
		}
		matched = append(matched, m)
	}
	if err := rows.Err(); err != nil {
		return message.ListResult{}, fmt.Errorf("iterate channel messages: %w", err)
	}
	return buildMsgListResult(matched, limit), nil
}

// ListDirectMessages returns newest-first paginated history for the symmetric
// conversation between identityA and identityB.
func (s *MessageStore) ListDirectMessages(identityA, identityB string, opts message.ListOptions) (message.ListResult, error) {
	a, err := validateMsgIdentity("identity", identityA, true)
	if err != nil {
		return message.ListResult{}, err
	}
	b, err := validateMsgIdentity("peer_identity", identityB, true)
	if err != nil {
		return message.ListResult{}, err
	}
	limit, err := normalizeMsgListLimit(opts.Limit)
	if err != nil {
		return message.ListResult{}, err
	}

	ctx := context.Background()
	beforeSeq, hasBefore, err := s.resolveBeforeSeq(ctx, opts.Before, func(m message.Message) bool {
		return m.Scope == message.ScopeDirect &&
			((m.SenderIdentity == a && m.RecipientIdentity == b) ||
				(m.SenderIdentity == b && m.RecipientIdentity == a))
	})
	if err != nil {
		return message.ListResult{}, err
	}

	query := `
		SELECT seq, id, client_msg_id, scope, channel_id, sender_identity, sender_display_name,
		       recipient_identity, body, format, reply_to_id, tree_root_id, attachment_ids_json, mention_identities_json, mention_all, created_at, edited_at, deleted_at
		FROM messages
		WHERE scope = 'direct'
		  AND ((sender_identity = ? AND recipient_identity = ?) OR (sender_identity = ? AND recipient_identity = ?))
	`
	args := []any{a, b, b, a}
	if hasBefore {
		query += ` AND seq < ?`
		args = append(args, beforeSeq)
	}
	query += ` ORDER BY seq DESC LIMIT ?`
	args = append(args, limit+1)

	rows, err := s.db.QueryContext(ctx, s.dialect.Rebind(query), args...)
	if err != nil {
		return message.ListResult{}, fmt.Errorf("list direct messages: %w", err)
	}
	defer func() { _ = rows.Close() }()

	matched := make([]message.Message, 0, limit+1)
	for rows.Next() {
		m, err := scanMessage(rows)
		if err != nil {
			return message.ListResult{}, err
		}
		matched = append(matched, m)
	}
	if err := rows.Err(); err != nil {
		return message.ListResult{}, fmt.Errorf("iterate direct messages: %w", err)
	}
	return buildMsgListResult(matched, limit), nil
}

// escapeLikePattern wraps q with SQL LIKE wildcards while escaping literal '\', '%', and '_'.
func escapeLikePattern(q string) string {
	var b strings.Builder
	b.Grow(len(q) + 8)
	b.WriteByte('%')
	for i := 0; i < len(q); i++ {
		switch q[i] {
		case '\\', '%', '_':
			b.WriteByte('\\')
		}
		b.WriteByte(q[i])
	}
	b.WriteByte('%')
	return b.String()
}

func (s *MessageStore) likeOperator() string {
	if s.dialect == DialectPostgres {
		return "ILIKE"
	}
	return "LIKE"
}

// SearchChannelMessages searches non-deleted, non-expired messages inside channelID
// using escaped, case-insensitive substring matching ordered newest-first (descending Seq).
func (s *MessageStore) SearchChannelMessages(channelID string, opts message.SearchOptions) (message.ListResult, error) {
	cid, err := validateMsgIdentity("channel_id", channelID, true)
	if err != nil {
		return message.ListResult{}, err
	}
	queryText, err := message.NormalizeSearchQuery(opts.Query)
	if err != nil {
		return message.ListResult{}, err
	}
	from, err := validateMsgIdentity("from", opts.From, false)
	if err != nil {
		return message.ListResult{}, err
	}
	has, err := message.NormalizeSearchHas(opts.Has)
	if err != nil {
		return message.ListResult{}, err
	}
	limit, err := normalizeMsgListLimit(opts.Limit)
	if err != nil {
		return message.ListResult{}, err
	}

	ctx := context.Background()
	beforeSeq, hasBefore, err := s.resolveBeforeSeq(ctx, opts.Before, func(m message.Message) bool {
		return (m.Scope == message.ScopeChannel || m.Scope == message.ScopeTree) && m.ChannelID == cid
	})
	if err != nil {
		return message.ListResult{}, err
	}

	query := `
		SELECT seq, id, client_msg_id, scope, channel_id, sender_identity, sender_display_name,
		       recipient_identity, body, format, reply_to_id, tree_root_id, attachment_ids_json, mention_identities_json, mention_all, created_at, edited_at, deleted_at
		FROM messages
		WHERE scope IN ('channel', 'tree') AND channel_id = ? AND deleted_at IS NULL
	`
	args := []any{cid}
	if hasBefore {
		query += ` AND seq < ?`
		args = append(args, beforeSeq)
	}
	if from != "" {
		query += ` AND sender_identity = ?`
		args = append(args, from)
	}
	if has == "image" {
		query += ` AND attachment_ids_json <> '' AND attachment_ids_json <> '[]'`
	}
	hasNotBefore := !opts.NotBefore.IsZero()
	notBefore := opts.NotBefore.UTC()
	if hasNotBefore {
		// Conservative whole-second prefix bound so RFC3339Nano timestamps with
		// fractional seconds in the boundary second are never excluded prematurely;
		// exact UTC comparison is enforced below while scanning rows.
		lowerBound := notBefore.Truncate(time.Second).Format("2006-01-02T15:04:05")
		query += ` AND created_at >= ?`
		args = append(args, lowerBound)
	}
	query += ` AND body ` + s.likeOperator() + ` ? ESCAPE '\' ORDER BY seq DESC`
	args = append(args, escapeLikePattern(queryText))
	if !hasNotBefore {
		query += ` LIMIT ?`
		args = append(args, limit+1)
	}

	rows, err := s.db.QueryContext(ctx, s.dialect.Rebind(query), args...)
	if err != nil {
		return message.ListResult{}, fmt.Errorf("search channel messages: %w", err)
	}
	defer func() { _ = rows.Close() }()

	matched := make([]message.Message, 0, min(limit+1, 64))
	for rows.Next() {
		m, err := scanMessage(rows)
		if err != nil {
			return message.ListResult{}, err
		}
		if m.DeletedAt != nil {
			continue
		}
		if hasNotBefore && m.CreatedAt.UTC().Before(notBefore) {
			continue
		}
		matched = append(matched, m)
		if len(matched) == limit+1 {
			break
		}
	}
	if len(matched) < limit+1 {
		if err := rows.Err(); err != nil {
			return message.ListResult{}, fmt.Errorf("iterate channel search results: %w", err)
		}
	}
	return buildMsgListResult(matched, limit), nil
}

// SearchDirectMessages searches non-deleted, non-expired messages inside the symmetric
// conversation between identityA and identityB using escaped, case-insensitive substring
// matching ordered newest-first (descending Seq).
func (s *MessageStore) SearchDirectMessages(identityA, identityB string, opts message.SearchOptions) (message.ListResult, error) {
	a, err := validateMsgIdentity("identity", identityA, true)
	if err != nil {
		return message.ListResult{}, err
	}
	b, err := validateMsgIdentity("peer_identity", identityB, true)
	if err != nil {
		return message.ListResult{}, err
	}
	queryText, err := message.NormalizeSearchQuery(opts.Query)
	if err != nil {
		return message.ListResult{}, err
	}
	from, err := validateMsgIdentity("from", opts.From, false)
	if err != nil {
		return message.ListResult{}, err
	}
	has, err := message.NormalizeSearchHas(opts.Has)
	if err != nil {
		return message.ListResult{}, err
	}
	limit, err := normalizeMsgListLimit(opts.Limit)
	if err != nil {
		return message.ListResult{}, err
	}

	ctx := context.Background()
	beforeSeq, hasBefore, err := s.resolveBeforeSeq(ctx, opts.Before, func(m message.Message) bool {
		return m.Scope == message.ScopeDirect &&
			((m.SenderIdentity == a && m.RecipientIdentity == b) ||
				(m.SenderIdentity == b && m.RecipientIdentity == a))
	})
	if err != nil {
		return message.ListResult{}, err
	}

	if from != "" && from != a && from != b {
		return buildMsgListResult(nil, limit), nil
	}

	query := `
		SELECT seq, id, client_msg_id, scope, channel_id, sender_identity, sender_display_name,
		       recipient_identity, body, format, reply_to_id, tree_root_id, attachment_ids_json, mention_identities_json, mention_all, created_at, edited_at, deleted_at
		FROM messages
		WHERE scope = 'direct'
		  AND ((sender_identity = ? AND recipient_identity = ?) OR (sender_identity = ? AND recipient_identity = ?))
		  AND deleted_at IS NULL
	`
	args := []any{a, b, b, a}
	if hasBefore {
		query += ` AND seq < ?`
		args = append(args, beforeSeq)
	}
	if from != "" {
		query += ` AND sender_identity = ?`
		args = append(args, from)
	}
	if has == "image" {
		query += ` AND attachment_ids_json <> '' AND attachment_ids_json <> '[]'`
	}
	hasNotBefore := !opts.NotBefore.IsZero()
	notBefore := opts.NotBefore.UTC()
	if hasNotBefore {
		lowerBound := notBefore.Truncate(time.Second).Format("2006-01-02T15:04:05")
		query += ` AND created_at >= ?`
		args = append(args, lowerBound)
	}
	query += ` AND body ` + s.likeOperator() + ` ? ESCAPE '\' ORDER BY seq DESC`
	args = append(args, escapeLikePattern(queryText))
	if !hasNotBefore {
		query += ` LIMIT ?`
		args = append(args, limit+1)
	}

	rows, err := s.db.QueryContext(ctx, s.dialect.Rebind(query), args...)
	if err != nil {
		return message.ListResult{}, fmt.Errorf("search direct messages: %w", err)
	}
	defer func() { _ = rows.Close() }()

	matched := make([]message.Message, 0, min(limit+1, 64))
	for rows.Next() {
		m, err := scanMessage(rows)
		if err != nil {
			return message.ListResult{}, err
		}
		if m.DeletedAt != nil {
			continue
		}
		if hasNotBefore && m.CreatedAt.UTC().Before(notBefore) {
			continue
		}
		matched = append(matched, m)
		if len(matched) == limit+1 {
			break
		}
	}
	if len(matched) < limit+1 {
		if err := rows.Err(); err != nil {
			return message.ListResult{}, fmt.Errorf("iterate direct search results: %w", err)
		}
	}
	return buildMsgListResult(matched, limit), nil
}

// SetReadCursor persists (identity, channelID) -> lastReadMessageID monotonically
// and returns the cursor with recomputed UnreadCount.
func (s *MessageStore) SetReadCursor(identity, channelID, lastReadMessageID string) (message.ReadCursor, error) {
	id, err := validateMsgIdentity("identity", identity, true)
	if err != nil {
		return message.ReadCursor{}, err
	}
	if message.IsReservedReaderIdentity(id) {
		return message.ReadCursor{}, fmt.Errorf("%w: identity is reserved and cannot hold read cursors", message.ErrInvalidInput)
	}
	cid, err := validateMsgIdentity("channel_id", channelID, true)
	if err != nil {
		return message.ReadCursor{}, err
	}
	msgID, err := validateMsgOptionalID("last_read_message_id", lastReadMessageID)
	if err != nil {
		return message.ReadCursor{}, err
	}
	if msgID == "" {
		return message.ReadCursor{}, fmt.Errorf("%w: last_read_message_id is required", message.ErrInvalidInput)
	}

	ctx := context.Background()
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return message.ReadCursor{}, fmt.Errorf("begin set read cursor tx: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	var msgSeq uint64
	err = tx.QueryRowContext(ctx, s.dialect.Rebind(`
		SELECT seq
		FROM messages
		WHERE id = ? AND scope IN ('channel', 'tree') AND channel_id = ?
	`), msgID, cid).Scan(&msgSeq)
	if errors.Is(err, sql.ErrNoRows) {
		return message.ReadCursor{}, fmt.Errorf("%w: message %q not found in channel %q", message.ErrNotFound, msgID, cid)
	}
	if err != nil {
		return message.ReadCursor{}, fmt.Errorf("lookup read cursor message: %w", err)
	}

	var (
		prevMsgID   string
		prevSeq     uint64
		prevUpdated string
	)
	prevErr := tx.QueryRowContext(ctx, s.dialect.Rebind(`
		SELECT last_read_message_id, last_read_seq, updated_at
		FROM message_read_cursors
		WHERE identity = ? AND channel_id = ?
	`), id, cid).Scan(&prevMsgID, &prevSeq, &prevUpdated)
	if prevErr != nil && !errors.Is(prevErr, sql.ErrNoRows) {
		return message.ReadCursor{}, fmt.Errorf("query existing read cursor: %w", prevErr)
	}
	if prevErr == nil {
		var resolvedSeq uint64
		seqErr := tx.QueryRowContext(ctx, s.dialect.Rebind(`
			SELECT seq
			FROM messages
			WHERE id = ? AND scope IN ('channel', 'tree') AND channel_id = ?
		`), prevMsgID, cid).Scan(&resolvedSeq)
		if seqErr != nil && !errors.Is(seqErr, sql.ErrNoRows) {
			return message.ReadCursor{}, fmt.Errorf("resolve existing read cursor seq: %w", seqErr)
		}
		if resolvedSeq > prevSeq {
			prevSeq = resolvedSeq
		}
		if prevSeq > msgSeq {
			updatedAt, err := parseTime(prevUpdated)
			if err != nil {
				return message.ReadCursor{}, err
			}
			unread, err := s.countUnreadTx(ctx, tx, cid, prevSeq)
			if err != nil {
				return message.ReadCursor{}, err
			}
			return message.ReadCursor{
				Identity:          id,
				ChannelID:         cid,
				LastReadMessageID: prevMsgID,
				LastReadSeq:       prevSeq,
				UnreadCount:       unread,
				UpdatedAt:         updatedAt,
			}, nil
		}
	}

	now := s.now()
	if _, err := tx.ExecContext(ctx, s.dialect.Rebind(`
		INSERT INTO message_read_cursors (identity, channel_id, last_read_message_id, last_read_seq, updated_at)
		VALUES (?, ?, ?, ?, ?)
		ON CONFLICT(identity, channel_id) DO UPDATE SET
			last_read_message_id = excluded.last_read_message_id,
			last_read_seq = excluded.last_read_seq,
			updated_at = excluded.updated_at
	`), id, cid, msgID, msgSeq, formatTime(now)); err != nil {
		return message.ReadCursor{}, fmt.Errorf("upsert read cursor: %w", err)
	}

	unread, err := s.countUnreadTx(ctx, tx, cid, msgSeq)
	if err != nil {
		return message.ReadCursor{}, err
	}
	if err := tx.Commit(); err != nil {
		return message.ReadCursor{}, fmt.Errorf("commit set read cursor tx: %w", err)
	}
	return message.ReadCursor{
		Identity:          id,
		ChannelID:         cid,
		LastReadMessageID: msgID,
		LastReadSeq:       msgSeq,
		UnreadCount:       unread,
		UpdatedAt:         now,
	}, nil
}

// GetReadCursor returns the read cursor and current unread count for (identity, channelID).
func (s *MessageStore) GetReadCursor(identity, channelID string) (message.ReadCursor, error) {
	id, err := validateMsgIdentity("identity", identity, true)
	if err != nil {
		return message.ReadCursor{}, err
	}
	if message.IsReservedReaderIdentity(id) {
		return message.ReadCursor{}, fmt.Errorf("%w: identity is reserved and cannot hold read cursors", message.ErrInvalidInput)
	}
	cid, err := validateMsgIdentity("channel_id", channelID, true)
	if err != nil {
		return message.ReadCursor{}, err
	}

	ctx := context.Background()
	var (
		lastReadMsgID string
		storedSeq     uint64
		updatedRaw    string
	)
	err = s.db.QueryRowContext(ctx, s.dialect.Rebind(`
		SELECT last_read_message_id, last_read_seq, updated_at
		FROM message_read_cursors
		WHERE identity = ? AND channel_id = ?
	`), id, cid).Scan(&lastReadMsgID, &storedSeq, &updatedRaw)
	if errors.Is(err, sql.ErrNoRows) {
		unread, err := s.countUnread(ctx, cid, 0)
		if err != nil {
			return message.ReadCursor{}, err
		}
		return message.ReadCursor{
			Identity:    id,
			ChannelID:   cid,
			UnreadCount: unread,
		}, nil
	}
	if err != nil {
		return message.ReadCursor{}, fmt.Errorf("query read cursor: %w", err)
	}

	updatedAt, err := parseTime(updatedRaw)
	if err != nil {
		return message.ReadCursor{}, err
	}

	afterSeq := storedSeq
	var resolvedSeq uint64
	err = s.db.QueryRowContext(ctx, s.dialect.Rebind(`
		SELECT seq
		FROM messages
		WHERE id = ? AND scope IN ('channel', 'tree') AND channel_id = ?
	`), lastReadMsgID, cid).Scan(&resolvedSeq)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return message.ReadCursor{}, fmt.Errorf("resolve read cursor seq: %w", err)
	}
	if resolvedSeq > afterSeq {
		afterSeq = resolvedSeq
	}

	unread, err := s.countUnread(ctx, cid, afterSeq)
	if err != nil {
		return message.ReadCursor{}, err
	}
	return message.ReadCursor{
		Identity:          id,
		ChannelID:         cid,
		LastReadMessageID: lastReadMsgID,
		LastReadSeq:       afterSeq,
		UnreadCount:       unread,
		UpdatedAt:         updatedAt,
	}, nil
}

// ListChannelReadCursors returns all persisted non-empty cursors for channelID,
// sorted deterministically by updated_at DESC, identity ASC.
func (s *MessageStore) ListChannelReadCursors(channelID string) ([]message.ReadCursor, error) {
	cid, err := validateMsgIdentity("channel_id", channelID, true)
	if err != nil {
		return nil, err
	}

	ctx := context.Background()
	rows, err := s.db.QueryContext(ctx, s.dialect.Rebind(`
		SELECT c.identity, c.last_read_message_id, c.updated_at,
		       CASE WHEN c.last_read_seq > COALESCE(m.seq, 0) THEN c.last_read_seq ELSE COALESCE(m.seq, 0) END
		FROM message_read_cursors c
		LEFT JOIN messages m
		  ON m.id = c.last_read_message_id
		 AND m.scope IN ('channel', 'tree')
		 AND m.channel_id = c.channel_id
		WHERE c.channel_id = ? AND c.last_read_message_id <> ''
	`), cid)
	if err != nil {
		return nil, fmt.Errorf("list channel read cursors: %w", err)
	}
	type rawRow struct {
		identity   string
		msgID      string
		updatedRaw string
		seq        uint64
	}
	var rawRows []rawRow
	for rows.Next() {
		var rr rawRow
		if err := rows.Scan(&rr.identity, &rr.msgID, &rr.updatedRaw, &rr.seq); err != nil {
			_ = rows.Close()
			return nil, fmt.Errorf("scan channel read cursor: %w", err)
		}
		if message.IsReservedReaderIdentity(rr.identity) {
			continue
		}
		rawRows = append(rawRows, rr)
	}
	if err := rows.Close(); err != nil {
		return nil, err
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("iterate channel read cursors: %w", err)
	}

	out := make([]message.ReadCursor, 0, len(rawRows))
	for _, rr := range rawRows {
		updatedAt, err := parseTime(rr.updatedRaw)
		if err != nil {
			return nil, err
		}
		unread, err := s.countUnread(ctx, cid, rr.seq)
		if err != nil {
			return nil, err
		}
		out = append(out, message.ReadCursor{
			Identity:          rr.identity,
			ChannelID:         cid,
			LastReadMessageID: rr.msgID,
			LastReadSeq:       rr.seq,
			UnreadCount:       unread,
			UpdatedAt:         updatedAt,
		})
	}
	sort.Slice(out, func(i, j int) bool {
		if !out[i].UpdatedAt.Equal(out[j].UpdatedAt) {
			return out[i].UpdatedAt.After(out[j].UpdatedAt)
		}
		return out[i].Identity < out[j].Identity
	})
	return out, nil
}

// SetDirectReadCursor persists (identity, peerIdentity) -> lastReadMessageID monotonically
// and returns the cursor, whether it advanced, and any error.
func (s *MessageStore) SetDirectReadCursor(identity, peerIdentity, lastReadMessageID string) (message.DirectReadCursor, bool, error) {
	id, err := validateMsgIdentity("identity", identity, true)
	if err != nil {
		return message.DirectReadCursor{}, false, err
	}
	peerID, err := validateMsgIdentity("peer_identity", peerIdentity, true)
	if err != nil {
		return message.DirectReadCursor{}, false, err
	}
	msgID, err := validateMsgOptionalID("last_read_message_id", lastReadMessageID)
	if err != nil {
		return message.DirectReadCursor{}, false, err
	}
	if msgID == "" {
		return message.DirectReadCursor{}, false, fmt.Errorf("%w: last_read_message_id is required", message.ErrInvalidInput)
	}

	ctx := context.Background()
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return message.DirectReadCursor{}, false, fmt.Errorf("begin set direct read cursor tx: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	var msgSeq uint64
	err = tx.QueryRowContext(ctx, s.dialect.Rebind(`
		SELECT seq
		FROM messages
		WHERE id = ?
		  AND scope = 'direct'
		  AND ((sender_identity = ? AND recipient_identity = ?) OR (sender_identity = ? AND recipient_identity = ?))
	`), msgID, id, peerID, peerID, id).Scan(&msgSeq)
	if errors.Is(err, sql.ErrNoRows) {
		return message.DirectReadCursor{}, false, fmt.Errorf("%w: direct message %q not found for conversation", message.ErrNotFound, msgID)
	}
	if err != nil {
		return message.DirectReadCursor{}, false, fmt.Errorf("lookup direct read cursor message: %w", err)
	}

	var (
		prevMsgID   string
		prevUpdated string
		existingSeq uint64
		hadPrev     bool
	)
	prevErr := tx.QueryRowContext(ctx, s.dialect.Rebind(`
		SELECT last_read_message_id, last_read_seq, updated_at
		FROM dm_read_cursors
		WHERE identity = ? AND peer_identity = ?
	`), id, peerID).Scan(&prevMsgID, &existingSeq, &prevUpdated)
	if prevErr != nil && !errors.Is(prevErr, sql.ErrNoRows) {
		return message.DirectReadCursor{}, false, fmt.Errorf("query existing direct read cursor: %w", prevErr)
	}
	if prevErr == nil {
		hadPrev = true
		var resolvedSeq uint64
		seqErr := tx.QueryRowContext(ctx, s.dialect.Rebind(`
			SELECT seq
			FROM messages
			WHERE id = ?
			  AND scope = 'direct'
			  AND ((sender_identity = ? AND recipient_identity = ?) OR (sender_identity = ? AND recipient_identity = ?))
		`), prevMsgID, id, peerID, peerID, id).Scan(&resolvedSeq)
		if seqErr != nil && !errors.Is(seqErr, sql.ErrNoRows) {
			return message.DirectReadCursor{}, false, fmt.Errorf("resolve existing direct read cursor seq: %w", seqErr)
		}
		if resolvedSeq > existingSeq {
			existingSeq = resolvedSeq
		}
		if existingSeq > msgSeq {
			updatedAt, err := parseTime(prevUpdated)
			if err != nil {
				return message.DirectReadCursor{}, false, err
			}
			unread, err := s.countDirectUnreadTx(ctx, tx, id, peerID, existingSeq)
			if err != nil {
				return message.DirectReadCursor{}, false, err
			}
			return message.DirectReadCursor{
				Identity:          id,
				PeerIdentity:      peerID,
				LastReadMessageID: prevMsgID,
				LastReadSeq:       existingSeq,
				UnreadCount:       unread,
				UpdatedAt:         updatedAt,
			}, false, nil
		}
	}

	now := s.now()
	if _, err := tx.ExecContext(ctx, s.dialect.Rebind(`
		INSERT INTO dm_read_cursors (identity, peer_identity, last_read_message_id, last_read_seq, updated_at)
		VALUES (?, ?, ?, ?, ?)
		ON CONFLICT(identity, peer_identity) DO UPDATE SET
			last_read_message_id = excluded.last_read_message_id,
			last_read_seq = excluded.last_read_seq,
			updated_at = excluded.updated_at
	`), id, peerID, msgID, msgSeq, formatTime(now)); err != nil {
		return message.DirectReadCursor{}, false, fmt.Errorf("upsert direct read cursor: %w", err)
	}

	unread, err := s.countDirectUnreadTx(ctx, tx, id, peerID, msgSeq)
	if err != nil {
		return message.DirectReadCursor{}, false, err
	}
	if err := tx.Commit(); err != nil {
		return message.DirectReadCursor{}, false, fmt.Errorf("commit set direct read cursor tx: %w", err)
	}

	advanced := !hadPrev || msgSeq > existingSeq
	return message.DirectReadCursor{
		Identity:          id,
		PeerIdentity:      peerID,
		LastReadMessageID: msgID,
		LastReadSeq:       msgSeq,
		UnreadCount:       unread,
		UpdatedAt:         now,
	}, advanced, nil
}

// GetDirectReadCursor returns the reader's DM cursor and incoming unread count from peerIdentity.
func (s *MessageStore) GetDirectReadCursor(identity, peerIdentity string) (message.DirectReadCursor, error) {
	id, err := validateMsgIdentity("identity", identity, true)
	if err != nil {
		return message.DirectReadCursor{}, err
	}
	peerID, err := validateMsgIdentity("peer_identity", peerIdentity, true)
	if err != nil {
		return message.DirectReadCursor{}, err
	}

	ctx := context.Background()
	var (
		lastReadMsgID string
		storedSeq     uint64
		updatedRaw    string
	)
	err = s.db.QueryRowContext(ctx, s.dialect.Rebind(`
		SELECT last_read_message_id, last_read_seq, updated_at
		FROM dm_read_cursors
		WHERE identity = ? AND peer_identity = ?
	`), id, peerID).Scan(&lastReadMsgID, &storedSeq, &updatedRaw)
	if errors.Is(err, sql.ErrNoRows) {
		unread, err := s.countDirectUnread(ctx, id, peerID, 0)
		if err != nil {
			return message.DirectReadCursor{}, err
		}
		return message.DirectReadCursor{
			Identity:     id,
			PeerIdentity: peerID,
			UnreadCount:  unread,
		}, nil
	}
	if err != nil {
		return message.DirectReadCursor{}, fmt.Errorf("query direct read cursor: %w", err)
	}

	updatedAt, err := parseTime(updatedRaw)
	if err != nil {
		return message.DirectReadCursor{}, err
	}

	afterSeq := storedSeq
	var resolvedSeq uint64
	err = s.db.QueryRowContext(ctx, s.dialect.Rebind(`
		SELECT seq
		FROM messages
		WHERE id = ?
		  AND scope = 'direct'
		  AND ((sender_identity = ? AND recipient_identity = ?) OR (sender_identity = ? AND recipient_identity = ?))
	`), lastReadMsgID, id, peerID, peerID, id).Scan(&resolvedSeq)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return message.DirectReadCursor{}, fmt.Errorf("resolve direct read cursor seq: %w", err)
	}
	if resolvedSeq > afterSeq {
		afterSeq = resolvedSeq
	}

	unread, err := s.countDirectUnread(ctx, id, peerID, afterSeq)
	if err != nil {
		return message.DirectReadCursor{}, err
	}
	return message.DirectReadCursor{
		Identity:          id,
		PeerIdentity:      peerID,
		LastReadMessageID: lastReadMsgID,
		LastReadSeq:       afterSeq,
		UnreadCount:       unread,
		UpdatedAt:         updatedAt,
	}, nil
}

// ListDirectConversations returns the caller's direct-message conversation
// summaries sorted by last_message_at DESC, peer_identity ASC.
func (s *MessageStore) ListDirectConversations(identity string, limit int) ([]message.DirectConversation, error) {
	id, err := validateMsgIdentity("identity", identity, true)
	if err != nil {
		return nil, err
	}
	normLimit, err := normalizeMsgListLimit(limit)
	if err != nil {
		return nil, err
	}

	ctx := context.Background()
	cursorSeqByPeer := make(map[string]uint64)
	curRows, err := s.db.QueryContext(ctx, s.dialect.Rebind(`
		SELECT c.peer_identity,
		       CASE WHEN c.last_read_seq > COALESCE(m.seq, 0) THEN c.last_read_seq ELSE COALESCE(m.seq, 0) END
		FROM dm_read_cursors c
		LEFT JOIN messages m
		  ON m.id = c.last_read_message_id
		 AND m.scope = 'direct'
		 AND ((m.sender_identity = c.identity AND m.recipient_identity = c.peer_identity)
		   OR (m.sender_identity = c.peer_identity AND m.recipient_identity = c.identity))
		WHERE c.identity = ?
	`), id)
	if err != nil {
		return nil, fmt.Errorf("query direct read cursors: %w", err)
	}
	for curRows.Next() {
		var (
			peer string
			seq  uint64
		)
		if err := curRows.Scan(&peer, &seq); err != nil {
			_ = curRows.Close()
			return nil, fmt.Errorf("scan direct read cursor: %w", err)
		}
		cursorSeqByPeer[peer] = seq
	}
	if err := curRows.Close(); err != nil {
		return nil, err
	}
	if err := curRows.Err(); err != nil {
		return nil, fmt.Errorf("iterate direct read cursors: %w", err)
	}

	msgRows, err := s.db.QueryContext(ctx, s.dialect.Rebind(`
		SELECT seq, id, client_msg_id, scope, channel_id, sender_identity, sender_display_name,
		       recipient_identity, body, format, reply_to_id, tree_root_id, attachment_ids_json, mention_identities_json, mention_all, created_at, edited_at, deleted_at
		FROM messages
		WHERE scope = 'direct'
		  AND (sender_identity = ? OR recipient_identity = ?)
		ORDER BY seq DESC
	`), id, id)
	if err != nil {
		return nil, fmt.Errorf("list direct conversations: %w", err)
	}

	latestByPeer := make(map[string]message.Message)
	unreadByPeer := make(map[string]int)
	for msgRows.Next() {
		m, err := scanMessage(msgRows)
		if err != nil {
			_ = msgRows.Close()
			return nil, err
		}
		var peer string
		if m.SenderIdentity == id {
			peer = m.RecipientIdentity
		} else {
			peer = m.SenderIdentity
		}
		if _, exists := latestByPeer[peer]; !exists {
			latestByPeer[peer] = m
		}
		if m.SenderIdentity == peer && m.RecipientIdentity == id && m.Seq > cursorSeqByPeer[peer] {
			unreadByPeer[peer]++
		}
	}
	if err := msgRows.Close(); err != nil {
		return nil, err
	}
	if err := msgRows.Err(); err != nil {
		return nil, fmt.Errorf("iterate direct conversations: %w", err)
	}

	out := make([]message.DirectConversation, 0, len(latestByPeer))
	for peer, lastMsg := range latestByPeer {
		out = append(out, message.DirectConversation{
			PeerIdentity:              peer,
			LastMessageID:             lastMsg.ID,
			LastMessageSeq:            lastMsg.Seq,
			LastMessagePreview:        message.FormatDirectMessagePreview(lastMsg),
			LastMessageSenderIdentity: lastMsg.SenderIdentity,
			LastMessageAt:             lastMsg.CreatedAt,
			UnreadCount:               unreadByPeer[peer],
		})
	}

	sort.Slice(out, func(i, j int) bool {
		ti, tj := out[i].LastMessageAt.UTC(), out[j].LastMessageAt.UTC()
		if !ti.Equal(tj) {
			return ti.After(tj)
		}
		return out[i].PeerIdentity < out[j].PeerIdentity
	})
	if len(out) > normLimit {
		out = out[:normLimit]
	}
	return out, nil
}

func sqlMessageMatchesTarget(m message.Message, scope message.Scope, channelID, identityA, identityB string) bool {
	if scope == "" {
		return true
	}
	if scope == message.ScopeChannel || scope == message.ScopeTree {
		if m.Scope != message.ScopeChannel && m.Scope != message.ScopeTree {
			return false
		}
		return channelID != "" && m.ChannelID == channelID
	}
	if scope == message.ScopeDirect {
		if m.Scope != message.ScopeDirect {
			return false
		}
		if identityA == "" || identityB == "" {
			return false
		}
		return (m.SenderIdentity == identityA && m.RecipientIdentity == identityB) ||
			(m.SenderIdentity == identityB && m.RecipientIdentity == identityA)
	}
	return false
}

// Get returns a single message by ID or message.ErrNotFound.
func (s *MessageStore) Get(id string) (message.Message, error) {
	msgID, err := validateMsgOptionalID("message_id", id)
	if err != nil {
		return message.Message{}, err
	}
	if msgID == "" {
		return message.Message{}, message.ErrNotFound
	}
	ctx := context.Background()
	m, err := scanMessage(s.db.QueryRowContext(ctx, s.dialect.Rebind(`
		SELECT seq, id, client_msg_id, scope, channel_id, sender_identity, sender_display_name,
		       recipient_identity, body, format, reply_to_id, tree_root_id, attachment_ids_json, mention_identities_json, mention_all, created_at, edited_at, deleted_at
		FROM messages
		WHERE id = ?
	`), msgID))
	if errors.Is(err, sql.ErrNoRows) {
		return message.Message{}, message.ErrNotFound
	}
	if err != nil {
		return message.Message{}, fmt.Errorf("get message: %w", err)
	}
	return m, nil
}

// Update edits an existing non-deleted message's body, format, and/or mentions.
func (s *MessageStore) Update(in message.UpdateInput) (message.Message, error) {
	msgID, err := validateMsgOptionalID("message_id", in.ID)
	if err != nil {
		return message.Message{}, err
	}
	if msgID == "" {
		return message.Message{}, message.ErrNotFound
	}

	var (
		hasFormat    bool
		nextFormat   message.Format
		hasMentions  bool
		nextMentions []string
	)
	if in.Format != nil {
		f, err := message.NormalizeFormat(*in.Format)
		if err != nil {
			return message.Message{}, err
		}
		nextFormat = f
		hasFormat = true
	}
	if in.MentionIdentities != nil {
		mentions, err := message.ValidateMentionIdentities(*in.MentionIdentities)
		if err != nil {
			return message.Message{}, err
		}
		nextMentions = mentions
		hasMentions = true
	}

	ctx := context.Background()
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return message.Message{}, fmt.Errorf("begin update message tx: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	existing, err := scanMessage(tx.QueryRowContext(ctx, s.dialect.Rebind(`
		SELECT seq, id, client_msg_id, scope, channel_id, sender_identity, sender_display_name,
		       recipient_identity, body, format, reply_to_id, tree_root_id, attachment_ids_json, mention_identities_json, mention_all, created_at, edited_at, deleted_at
		FROM messages
		WHERE id = ?
	`), msgID))
	if errors.Is(err, sql.ErrNoRows) {
		return message.Message{}, message.ErrNotFound
	}
	if err != nil {
		return message.Message{}, fmt.Errorf("lookup message for update: %w", err)
	}
	if !sqlMessageMatchesTarget(existing, in.Scope, strings.TrimSpace(in.ChannelID), strings.TrimSpace(in.IdentityA), strings.TrimSpace(in.IdentityB)) {
		return message.Message{}, message.ErrNotFound
	}
	if existing.DeletedAt != nil {
		return message.Message{}, message.ErrMessageDeleted
	}
	if existing.Scope == message.ScopeDirect && in.MentionAll != nil && *in.MentionAll {
		return message.Message{}, fmt.Errorf("%w: mention_all is not allowed on direct messages", message.ErrInvalidInput)
	}

	var body string
	if strings.TrimSpace(in.Body) != "" || len(existing.AttachmentIDs) == 0 {
		body, err = message.SanitizeAndValidateBody(in.Body)
		if err != nil {
			return message.Message{}, err
		}
	}

	updated := existing
	updated.Body = body
	if hasFormat {
		updated.Format = nextFormat
	}
	if hasMentions {
		updated.MentionIdentities = slices.Clone(nextMentions)
	}
	if in.MentionAll != nil {
		updated.MentionAll = *in.MentionAll
	}
	now := s.now()
	updated.EditedAt = &now

	mentionsJSON, err := encodeMentionIdentities(updated.MentionIdentities)
	if err != nil {
		return message.Message{}, fmt.Errorf("encode updated mention_identities: %w", err)
	}

	res, err := tx.ExecContext(ctx, s.dialect.Rebind(`
		UPDATE messages
		SET body = ?, format = ?, mention_identities_json = ?, mention_all = ?, edited_at = ?
		WHERE id = ? AND deleted_at IS NULL
	`), updated.Body, string(updated.Format), mentionsJSON, updated.MentionAll, formatTime(now), msgID)
	if err != nil {
		return message.Message{}, fmt.Errorf("update message: %w", err)
	}
	affected, err := res.RowsAffected()
	if err != nil {
		return message.Message{}, fmt.Errorf("check updated message rows: %w", err)
	}
	if affected == 0 {
		return message.Message{}, message.ErrMessageDeleted
	}

	if err := tx.Commit(); err != nil {
		return message.Message{}, fmt.Errorf("commit update message tx: %w", err)
	}
	return updated, nil
}

// Delete converts a message into a tombstone (keeping ID and seq) and clears
// body, mentions, and attachment references. Repeated deletes are idempotent.
func (s *MessageStore) Delete(in message.DeleteInput) (message.DeleteResult, error) {
	msgID, err := validateMsgOptionalID("message_id", in.ID)
	if err != nil {
		return message.DeleteResult{}, err
	}
	if msgID == "" {
		return message.DeleteResult{}, message.ErrNotFound
	}

	ctx := context.Background()
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return message.DeleteResult{}, fmt.Errorf("begin delete message tx: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	existing, err := scanMessage(tx.QueryRowContext(ctx, s.messageByIDForUpdateSQL(), msgID))
	if errors.Is(err, sql.ErrNoRows) {
		return message.DeleteResult{}, message.ErrNotFound
	}
	if err != nil {
		return message.DeleteResult{}, fmt.Errorf("lookup message for delete: %w", err)
	}
	if !sqlMessageMatchesTarget(existing, in.Scope, strings.TrimSpace(in.ChannelID), strings.TrimSpace(in.IdentityA), strings.TrimSpace(in.IdentityB)) {
		return message.DeleteResult{}, message.ErrNotFound
	}
	if existing.DeletedAt != nil {
		return message.DeleteResult{
			Message:        existing,
			AlreadyDeleted: true,
		}, nil
	}

	clearedAttachments := slices.Clone(existing.AttachmentIDs)
	tombstone := existing
	tombstone.Body = ""
	tombstone.MentionIdentities = nil
	tombstone.MentionAll = false
	tombstone.AttachmentIDs = nil
	tombstone.EditedAt = nil
	now := s.now()
	tombstone.DeletedAt = &now

	res, err := tx.ExecContext(ctx, s.dialect.Rebind(`
		UPDATE messages
		SET body = '', attachment_ids_json = '', mention_identities_json = '', mention_all = ?, edited_at = NULL, deleted_at = ?
		WHERE id = ? AND deleted_at IS NULL
	`), false, formatTime(now), msgID)
	if err != nil {
		return message.DeleteResult{}, fmt.Errorf("delete message tombstone update: %w", err)
	}
	affected, err := res.RowsAffected()
	if err != nil {
		return message.DeleteResult{}, fmt.Errorf("check deleted message rows: %w", err)
	}
	if affected == 0 {
		// A concurrent delete committed first (e.g. under PostgreSQL READ COMMITTED).
		// Re-read the committed tombstone and return idempotently with no cleared attachments.
		current, err := scanMessage(tx.QueryRowContext(ctx, s.dialect.Rebind(`
			SELECT seq, id, client_msg_id, scope, channel_id, sender_identity, sender_display_name,
			       recipient_identity, body, format, reply_to_id, tree_root_id, attachment_ids_json, mention_identities_json, mention_all, created_at, edited_at, deleted_at
			FROM messages
			WHERE id = ?
		`), msgID))
		if errors.Is(err, sql.ErrNoRows) {
			return message.DeleteResult{}, message.ErrNotFound
		}
		if err != nil {
			return message.DeleteResult{}, fmt.Errorf("reload tombstoned message after concurrent delete: %w", err)
		}
		if !sqlMessageMatchesTarget(current, in.Scope, strings.TrimSpace(in.ChannelID), strings.TrimSpace(in.IdentityA), strings.TrimSpace(in.IdentityB)) {
			return message.DeleteResult{}, message.ErrNotFound
		}
		return message.DeleteResult{
			Message:        current,
			AlreadyDeleted: true,
		}, nil
	}

	if _, err := tx.ExecContext(ctx, s.dialect.Rebind(`
		DELETE FROM message_reactions
		WHERE message_id = ?
	`), msgID); err != nil {
		return message.DeleteResult{}, fmt.Errorf("delete message reactions on tombstone: %w", err)
	}

	if err := tx.Commit(); err != nil {
		return message.DeleteResult{}, fmt.Errorf("commit delete message tx: %w", err)
	}
	return message.DeleteResult{
		Message:              tombstone,
		ClearedAttachmentIDs: clearedAttachments,
		AlreadyDeleted:       false,
	}, nil
}

// HasAttachmentReference reports whether any non-deleted message still references attachmentID.
func (s *MessageStore) HasAttachmentReference(attachmentID string) (bool, error) {
	target := strings.TrimSpace(attachmentID)
	if target == "" {
		return false, nil
	}
	ctx := context.Background()
	rows, err := s.db.QueryContext(ctx, `
		SELECT attachment_ids_json
		FROM messages
		WHERE deleted_at IS NULL AND attachment_ids_json <> ''
	`)
	if err != nil {
		return false, fmt.Errorf("query attachment references: %w", err)
	}
	defer func() { _ = rows.Close() }()

	for rows.Next() {
		var raw string
		if err := rows.Scan(&raw); err != nil {
			return false, fmt.Errorf("scan attachment_ids_json: %w", err)
		}
		var ids []string
		if err := json.Unmarshal([]byte(raw), &ids); err != nil {
			return false, fmt.Errorf("decode attachment_ids_json: %w", err)
		}
		if slices.Contains(ids, target) {
			return true, nil
		}
	}
	if err := rows.Err(); err != nil {
		return false, fmt.Errorf("iterate attachment references: %w", err)
	}
	return false, nil
}

// PruneExpired atomically deletes all channel, tree, and direct messages created
// strictly before the cutoff timestamp. It parses RFC3339Nano created_at values
// accurately (avoiding naive string comparison issues where 'Z' > '.') and
// persists last_read_seq on affected cursors before deletion so unread counts
// never regress.
func (s *MessageStore) PruneExpired(before time.Time) (int, error) {
	cutoff := before.UTC()
	// Conservative SQL upper bound: RFC3339Nano strips trailing fractional zeros,
	// so rows in the same whole second as cutoff can sort lexicographically after
	// fractional strings. Selecting < (cutoff truncated to whole second + 1s)
	// captures every possible expired row in UTC RFC3339/RFC3339Nano format.
	upperBound := cutoff.Truncate(time.Second).Add(time.Second).Format(time.RFC3339)

	ctx := context.Background()
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return 0, fmt.Errorf("begin prune expired messages tx: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	rows, err := tx.QueryContext(ctx, s.dialect.Rebind(`
		SELECT seq, id, created_at
		FROM messages
		WHERE created_at < ?
	`), upperBound)
	if err != nil {
		return 0, fmt.Errorf("query expired message candidates: %w", err)
	}

	type expiredRef struct {
		seq uint64
		id  string
	}
	var expired []expiredRef
	for rows.Next() {
		var (
			seq        uint64
			id         string
			createdRaw string
		)
		if err := rows.Scan(&seq, &id, &createdRaw); err != nil {
			_ = rows.Close()
			return 0, fmt.Errorf("scan expired message candidate: %w", err)
		}
		ts, err := parseTime(createdRaw)
		if err != nil {
			_ = rows.Close()
			return 0, fmt.Errorf("parse candidate created_at: %w", err)
		}
		if ts.Before(cutoff) {
			expired = append(expired, expiredRef{seq: seq, id: id})
		}
	}
	if err := rows.Close(); err != nil {
		return 0, err
	}
	if err := rows.Err(); err != nil {
		return 0, fmt.Errorf("iterate expired message candidates: %w", err)
	}
	if len(expired) == 0 {
		return 0, nil
	}

	// Preserve resolved sequence numbers on affected channel and DM read cursors
	// before deleting referenced message rows.
	updateChanCursorSQL := s.dialect.Rebind(`
		UPDATE message_read_cursors
		SET last_read_seq = CASE WHEN last_read_seq > ? THEN last_read_seq ELSE ? END
		WHERE last_read_message_id = ?
	`)
	updateDMCursorSQL := s.dialect.Rebind(`
		UPDATE dm_read_cursors
		SET last_read_seq = CASE WHEN last_read_seq > ? THEN last_read_seq ELSE ? END
		WHERE last_read_message_id = ?
	`)
	for _, ref := range expired {
		if _, err := tx.ExecContext(ctx, updateChanCursorSQL, ref.seq, ref.seq, ref.id); err != nil {
			return 0, fmt.Errorf("preserve channel read cursor seq: %w", err)
		}
		if _, err := tx.ExecContext(ctx, updateDMCursorSQL, ref.seq, ref.seq, ref.id); err != nil {
			return 0, fmt.Errorf("preserve direct read cursor seq: %w", err)
		}
	}

	const batchSize = 500
	for start := 0; start < len(expired); start += batchSize {
		end := min(start+batchSize, len(expired))
		placeholders := make([]string, end-start)
		args := make([]any, end-start)
		for i := start; i < end; i++ {
			placeholders[i-start] = "?"
			args[i-start] = expired[i].seq
		}
		delReactionsQuery := `DELETE FROM message_reactions WHERE message_id IN (` + strings.Join(placeholders, ",") + `)`
		rxArgs := make([]any, end-start)
		for i := start; i < end; i++ {
			rxArgs[i-start] = expired[i].id
		}
		if _, err := tx.ExecContext(ctx, s.dialect.Rebind(delReactionsQuery), rxArgs...); err != nil {
			return 0, fmt.Errorf("delete expired message reactions: %w", err)
		}
		delQuery := `DELETE FROM messages WHERE seq IN (` + strings.Join(placeholders, ",") + `)`
		if _, err := tx.ExecContext(ctx, s.dialect.Rebind(delQuery), args...); err != nil {
			return 0, fmt.Errorf("delete expired messages: %w", err)
		}
	}

	if err := tx.Commit(); err != nil {
		return 0, fmt.Errorf("commit prune expired messages tx: %w", err)
	}
	return len(expired), nil
}

func (s *MessageStore) messageByIDForUpdateSQL() string {
	query := `
		SELECT seq, id, client_msg_id, scope, channel_id, sender_identity, sender_display_name,
		       recipient_identity, body, format, reply_to_id, tree_root_id, attachment_ids_json, mention_identities_json, mention_all, created_at, edited_at, deleted_at
		FROM messages
		WHERE id = ?`
	if s.dialect == DialectPostgres {
		query += ` FOR UPDATE`
	}
	return s.dialect.Rebind(query)
}

// AddReaction idempotently records identity's emoji reaction on the target message.
func (s *MessageStore) AddReaction(in message.ReactionInput) (message.ReactionResult, error) {
	msgID, err := validateMsgOptionalID("message_id", in.MessageID)
	if err != nil {
		return message.ReactionResult{}, err
	}
	if msgID == "" {
		return message.ReactionResult{}, message.ErrNotFound
	}
	identity, err := validateMsgIdentity("identity", in.Identity, true)
	if err != nil {
		return message.ReactionResult{}, err
	}
	emoji, err := message.ValidateReactionEmoji(in.Emoji)
	if err != nil {
		return message.ReactionResult{}, err
	}

	ctx := context.Background()
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return message.ReactionResult{}, fmt.Errorf("begin add reaction tx: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	existing, err := scanMessage(tx.QueryRowContext(ctx, s.messageByIDForUpdateSQL(), msgID))
	if errors.Is(err, sql.ErrNoRows) {
		return message.ReactionResult{}, message.ErrNotFound
	}
	if err != nil {
		return message.ReactionResult{}, fmt.Errorf("lookup message for add reaction: %w", err)
	}
	if !sqlMessageMatchesTarget(existing, in.Scope, strings.TrimSpace(in.ChannelID), strings.TrimSpace(in.IdentityA), strings.TrimSpace(in.IdentityB)) {
		return message.ReactionResult{}, message.ErrNotFound
	}
	if existing.DeletedAt != nil {
		return message.ReactionResult{}, message.ErrNotFound
	}

	// Check distinct emoji cap before inserting a new distinct emoji.
	rows, err := tx.QueryContext(ctx, s.dialect.Rebind(`
		SELECT DISTINCT emoji
		FROM message_reactions
		WHERE message_id = ?
	`), msgID)
	if err != nil {
		return message.ReactionResult{}, fmt.Errorf("query distinct reactions: %w", err)
	}
	distinctCount := 0
	emojiExists := false
	for rows.Next() {
		var existingEmoji string
		if err := rows.Scan(&existingEmoji); err != nil {
			_ = rows.Close()
			return message.ReactionResult{}, fmt.Errorf("scan distinct reaction emoji: %w", err)
		}
		distinctCount++
		if existingEmoji == emoji {
			emojiExists = true
		}
	}
	if err := rows.Close(); err != nil {
		return message.ReactionResult{}, err
	}
	if err := rows.Err(); err != nil {
		return message.ReactionResult{}, fmt.Errorf("iterate distinct reactions: %w", err)
	}
	if !emojiExists && distinctCount >= message.MaxDistinctReactionsPerMessage {
		return message.ReactionResult{}, fmt.Errorf("%w: limit is %d distinct emoji", message.ErrReactionLimitExceeded, message.MaxDistinctReactionsPerMessage)
	}

	res, err := tx.ExecContext(ctx, s.dialect.Rebind(`
		INSERT INTO message_reactions (message_id, emoji, identity, created_at)
		VALUES (?, ?, ?, ?)
		ON CONFLICT (message_id, emoji, identity) DO NOTHING
	`), msgID, emoji, identity, formatTime(s.now()))
	if err != nil {
		return message.ReactionResult{}, fmt.Errorf("insert reaction: %w", err)
	}
	affected, err := res.RowsAffected()
	if err != nil {
		return message.ReactionResult{}, fmt.Errorf("check inserted reaction rows: %w", err)
	}

	var count int
	if err := tx.QueryRowContext(ctx, s.dialect.Rebind(`
		SELECT COUNT(*)
		FROM message_reactions
		WHERE message_id = ? AND emoji = ?
	`), msgID, emoji).Scan(&count); err != nil {
		return message.ReactionResult{}, fmt.Errorf("count reactions: %w", err)
	}

	if err := tx.Commit(); err != nil {
		return message.ReactionResult{}, fmt.Errorf("commit add reaction tx: %w", err)
	}
	return message.ReactionResult{
		Message: existing,
		Emoji:   emoji,
		Count:   count,
		Changed: affected > 0,
	}, nil
}

// RemoveReaction idempotently removes identity's emoji reaction on the target message.
func (s *MessageStore) RemoveReaction(in message.ReactionInput) (message.ReactionResult, error) {
	msgID, err := validateMsgOptionalID("message_id", in.MessageID)
	if err != nil {
		return message.ReactionResult{}, err
	}
	if msgID == "" {
		return message.ReactionResult{}, message.ErrNotFound
	}
	identity, err := validateMsgIdentity("identity", in.Identity, true)
	if err != nil {
		return message.ReactionResult{}, err
	}
	emoji, err := message.ValidateReactionEmoji(in.Emoji)
	if err != nil {
		return message.ReactionResult{}, err
	}

	ctx := context.Background()
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return message.ReactionResult{}, fmt.Errorf("begin remove reaction tx: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	existing, err := scanMessage(tx.QueryRowContext(ctx, s.messageByIDForUpdateSQL(), msgID))
	if errors.Is(err, sql.ErrNoRows) {
		return message.ReactionResult{}, message.ErrNotFound
	}
	if err != nil {
		return message.ReactionResult{}, fmt.Errorf("lookup message for remove reaction: %w", err)
	}
	if !sqlMessageMatchesTarget(existing, in.Scope, strings.TrimSpace(in.ChannelID), strings.TrimSpace(in.IdentityA), strings.TrimSpace(in.IdentityB)) {
		return message.ReactionResult{}, message.ErrNotFound
	}
	if existing.DeletedAt != nil {
		return message.ReactionResult{}, message.ErrNotFound
	}

	res, err := tx.ExecContext(ctx, s.dialect.Rebind(`
		DELETE FROM message_reactions
		WHERE message_id = ? AND emoji = ? AND identity = ?
	`), msgID, emoji, identity)
	if err != nil {
		return message.ReactionResult{}, fmt.Errorf("delete reaction: %w", err)
	}
	affected, err := res.RowsAffected()
	if err != nil {
		return message.ReactionResult{}, fmt.Errorf("check deleted reaction rows: %w", err)
	}

	var count int
	if err := tx.QueryRowContext(ctx, s.dialect.Rebind(`
		SELECT COUNT(*)
		FROM message_reactions
		WHERE message_id = ? AND emoji = ?
	`), msgID, emoji).Scan(&count); err != nil {
		return message.ReactionResult{}, fmt.Errorf("count reactions after remove: %w", err)
	}

	if err := tx.Commit(); err != nil {
		return message.ReactionResult{}, fmt.Errorf("commit remove reaction tx: %w", err)
	}
	return message.ReactionResult{
		Message: existing,
		Emoji:   emoji,
		Count:   count,
		Changed: affected > 0,
	}, nil
}

// GetReactionsBatch loads aggregated reaction summaries for the requested message IDs
// in batched IN-clause queries (a single query for typical pages <= 500 IDs), sorted
// deterministically by first-added timestamp ASC then emoji ASC.
func (s *MessageStore) GetReactionsBatch(messageIDs []string, viewerIdentity string) (map[string][]message.ReactionSummary, error) {
	out := make(map[string][]message.ReactionSummary)
	if len(messageIDs) == 0 {
		return out, nil
	}
	viewer := strings.TrimSpace(viewerIdentity)

	seen := make(map[string]struct{}, len(messageIDs))
	unique := make([]string, 0, len(messageIDs))
	for _, rawID := range messageIDs {
		id := strings.TrimSpace(rawID)
		if id == "" {
			continue
		}
		if _, dup := seen[id]; dup {
			continue
		}
		seen[id] = struct{}{}
		unique = append(unique, id)
	}
	if len(unique) == 0 {
		return out, nil
	}

	type aggItem struct {
		emoji      string
		count      int
		reacted    bool
		firstAdded time.Time
	}
	agg := make(map[string]map[string]*aggItem)

	ctx := context.Background()
	const batchSize = 500
	for start := 0; start < len(unique); start += batchSize {
		end := min(start+batchSize, len(unique))
		placeholders := make([]string, end-start)
		args := make([]any, end-start)
		for i := start; i < end; i++ {
			placeholders[i-start] = "?"
			args[i-start] = unique[i]
		}
		query := `
			SELECT message_id, emoji, identity, created_at
			FROM message_reactions
			WHERE message_id IN (` + strings.Join(placeholders, ",") + `)
		`
		rows, err := s.db.QueryContext(ctx, s.dialect.Rebind(query), args...)
		if err != nil {
			return nil, fmt.Errorf("batch query message reactions: %w", err)
		}
		for rows.Next() {
			var (
				msgID      string
				emoji      string
				identity   string
				createdRaw string
			)
			if err := rows.Scan(&msgID, &emoji, &identity, &createdRaw); err != nil {
				_ = rows.Close()
				return nil, fmt.Errorf("scan message reaction: %w", err)
			}
			ts, err := parseTime(createdRaw)
			if err != nil {
				_ = rows.Close()
				return nil, fmt.Errorf("parse reaction created_at: %w", err)
			}
			byEmoji := agg[msgID]
			if byEmoji == nil {
				byEmoji = make(map[string]*aggItem)
				agg[msgID] = byEmoji
			}
			item := byEmoji[emoji]
			if item == nil {
				item = &aggItem{
					emoji:      emoji,
					firstAdded: ts,
				}
				byEmoji[emoji] = item
			} else if ts.Before(item.firstAdded) {
				item.firstAdded = ts
			}
			item.count++
			if viewer != "" && identity == viewer {
				item.reacted = true
			}
		}
		if err := rows.Close(); err != nil {
			return nil, err
		}
		if err := rows.Err(); err != nil {
			return nil, fmt.Errorf("iterate message reactions: %w", err)
		}
	}

	for msgID, byEmoji := range agg {
		items := make([]*aggItem, 0, len(byEmoji))
		for _, item := range byEmoji {
			items = append(items, item)
		}
		sort.Slice(items, func(i, j int) bool {
			ti, tj := items[i].firstAdded.UTC(), items[j].firstAdded.UTC()
			if !ti.Equal(tj) {
				return ti.Before(tj)
			}
			return items[i].emoji < items[j].emoji
		})
		summaries := make([]message.ReactionSummary, len(items))
		for i, item := range items {
			summaries[i] = message.ReactionSummary{
				Emoji:       item.emoji,
				Count:       item.count,
				ReactedByMe: item.reacted,
			}
		}
		out[msgID] = summaries
	}
	return out, nil
}

type queryRower interface {
	QueryRowContext(ctx context.Context, query string, args ...any) *sql.Row
}

func (s *MessageStore) countUnread(ctx context.Context, channelID string, afterSeq uint64) (int, error) {
	return s.countUnreadTx(ctx, s.db, channelID, afterSeq)
}

func (s *MessageStore) countUnreadTx(ctx context.Context, q queryRower, channelID string, afterSeq uint64) (int, error) {
	var count int
	err := q.QueryRowContext(ctx, s.dialect.Rebind(`
		SELECT COUNT(*)
		FROM messages
		WHERE scope IN ('channel', 'tree') AND channel_id = ? AND seq > ?
	`), channelID, afterSeq).Scan(&count)
	if err != nil {
		return 0, fmt.Errorf("count unread messages: %w", err)
	}
	return count, nil
}

func (s *MessageStore) countDirectUnread(ctx context.Context, identity, peerIdentity string, afterSeq uint64) (int, error) {
	return s.countDirectUnreadTx(ctx, s.db, identity, peerIdentity, afterSeq)
}

func (s *MessageStore) countDirectUnreadTx(ctx context.Context, q queryRower, identity, peerIdentity string, afterSeq uint64) (int, error) {
	var count int
	err := q.QueryRowContext(ctx, s.dialect.Rebind(`
		SELECT COUNT(*)
		FROM messages
		WHERE scope = 'direct' AND sender_identity = ? AND recipient_identity = ? AND seq > ?
	`), peerIdentity, identity, afterSeq).Scan(&count)
	if err != nil {
		return 0, fmt.Errorf("count direct unread messages: %w", err)
	}
	return count, nil
}
