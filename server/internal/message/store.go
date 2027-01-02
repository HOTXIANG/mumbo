package message

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode"
	"unicode/utf8"
)

const (
	// MaxBodyBytes is the maximum permitted UTF-8 byte length of a message body.
	MaxBodyBytes = 4096
	// DefaultListLimit is the default page size for message history queries.
	DefaultListLimit = 50
	// MaxListLimit is the maximum page size for message history queries.
	MaxListLimit = 100
	// MaxIdentityLength is the maximum rune length of sender/recipient identities.
	MaxIdentityLength = 128
	// MaxDisplayNameLength is the maximum rune length of sender display names.
	MaxDisplayNameLength = 128
	// MaxReplyToIDLength is the maximum rune length of reply_to_id.
	MaxReplyToIDLength = 128
	// MaxTreeBroadcastChannels bounds tree broadcast fan-out to prevent amplification attacks.
	MaxTreeBroadcastChannels = 64
	// MaxAttachmentsPerMessage caps how many attachment IDs a single message may reference.
	MaxAttachmentsPerMessage = 10
	// MaxMentionsPerMessage caps how many structured @user mentions a single message may reference.
	MaxMentionsPerMessage = 50
	// MaxDirectPreviewRunes caps the UTF-8 rune length of DM inbox message previews.
	MaxDirectPreviewRunes = 120
	// MaxDistinctReactionsPerMessage caps how many distinct emoji reactions a single message may hold.
	MaxDistinctReactionsPerMessage = 20
	// MaxSearchQueryRunes caps the UTF-8 rune length of message search queries.
	MaxSearchQueryRunes = 100

	snapshotSchemaVersion = 1
)

// Scope identifies the delivery and visibility scope of a message.
type Scope string

const (
	// ScopeChannel is a public message posted to a single channel.
	ScopeChannel Scope = "channel"
	// ScopeDirect is a private message visible strictly to sender and recipient.
	ScopeDirect Scope = "direct"
	// ScopeTree is a message broadcast to a root channel and its descendants.
	ScopeTree Scope = "tree"
)

// Valid reports whether s is a supported message scope.
func (s Scope) Valid() bool {
	return s == ScopeChannel || s == ScopeDirect || s == ScopeTree
}

// Format identifies the safe text rendering format of a message body.
type Format string

const (
	// FormatPlain renders the message as plain text (with optional client link detection).
	FormatPlain Format = "plain"
	// FormatMarkdown renders the message as sanitized markdown without raw HTML.
	FormatMarkdown Format = "markdown"
)

// Valid reports whether f is a supported message format.
func (f Format) Valid() bool {
	return f == FormatPlain || f == FormatMarkdown
}

var (
	// ErrInvalidInput indicates malformed or disallowed message fields.
	ErrInvalidInput = errors.New("invalid message input")
	// ErrBodyTooLarge indicates the message body exceeds MaxBodyBytes.
	ErrBodyTooLarge = errors.New("message body exceeds maximum length")
	// ErrInvalidCursor indicates an unknown or malformed pagination cursor.
	ErrInvalidCursor = errors.New("invalid pagination cursor")
	// ErrNotFound indicates the requested message or read cursor target was not found.
	ErrNotFound = errors.New("message not found")
	// ErrIdempotencyConflict indicates client_msg_id was reused with a different sender, scope, or target.
	ErrIdempotencyConflict = errors.New("client_msg_id already used for a different message")
	// ErrMessageDeleted indicates an edit was attempted on a deleted message tombstone.
	ErrMessageDeleted = errors.New("message has been deleted")
	// ErrReactionLimitExceeded indicates a message already has MaxDistinctReactionsPerMessage distinct emoji.
	ErrReactionLimitExceeded = errors.New("message already has maximum distinct emoji reactions")
)

var (
	uuidPattern          = regexp.MustCompile(`^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$`)
	rawHTMLTagPattern    = regexp.MustCompile(`(?i)</?[a-z][a-z0-9-]*(?:\s[^>]*)?/?>|<!--|<!doctype\b`)
	dangerousSchemeRegex = regexp.MustCompile(`(?i)\b(?:javascript|vbscript)\s*:|\bdata\s*:\s*text/html\b`)
)

// ReactionSummary represents aggregated reaction state for one emoji on a message.
type ReactionSummary struct {
	Emoji       string `json:"emoji"`
	Count       int    `json:"count"`
	ReactedByMe bool   `json:"reacted_by_me"`
}

// ReactionInput describes adding or removing a user's emoji reaction on a message.
type ReactionInput struct {
	MessageID string
	Scope     Scope
	ChannelID string
	IdentityA string
	IdentityB string
	Identity  string
	Emoji     string
}

// ReactionResult captures the outcome of an idempotent add/remove reaction operation.
type ReactionResult struct {
	Message Message
	Emoji   string
	Count   int
	Changed bool
}

// Message represents a persisted control-plane text message.
type Message struct {
	ID                string            `json:"id"`
	Seq               uint64            `json:"seq"`
	ClientMsgID       string            `json:"client_msg_id"`
	Scope             Scope             `json:"scope"`
	ChannelID         string            `json:"channel_id,omitempty"`
	SenderIdentity    string            `json:"sender_identity"`
	SenderDisplayName string            `json:"sender_display_name,omitempty"`
	RecipientIdentity string            `json:"recipient_identity,omitempty"`
	Body              string            `json:"body"`
	Format            Format            `json:"format"`
	ReplyToID         string            `json:"reply_to_id,omitempty"`
	TreeRootID        string            `json:"tree_root_id,omitempty"`
	AttachmentIDs     []string          `json:"attachment_ids,omitempty"`
	MentionIdentities []string          `json:"mention_identities,omitempty"`
	MentionAll        bool              `json:"mention_all,omitempty"`
	CreatedAt         time.Time         `json:"created_at"`
	EditedAt          *time.Time        `json:"edited_at,omitempty"`
	DeletedAt         *time.Time        `json:"deleted_at,omitempty"`
	Reactions         []ReactionSummary `json:"reactions,omitempty"`
}

// UpdateInput describes parameters for editing an existing message body, format, or mentions.
// Target scope fields (Scope + ChannelID or IdentityA/IdentityB) are checked atomically so
// cross-channel and cross-conversation edits fail with ErrNotFound.
type UpdateInput struct {
	ID                string
	Scope             Scope
	ChannelID         string
	IdentityA         string
	IdentityB         string
	Body              string
	Format            *Format
	MentionIdentities *[]string
	MentionAll        *bool
}

// DeleteInput identifies the message to tombstone and optional scope target constraints.
type DeleteInput struct {
	ID        string
	Scope     Scope
	ChannelID string
	IdentityA string
	IdentityB string
}

// DeleteResult captures the resulting tombstone message, any attachment references
// cleared by this delete, and whether the message had already been deleted previously.
type DeleteResult struct {
	Message              Message
	ClearedAttachmentIDs []string
	AlreadyDeleted       bool
}

// CreateInput describes parameters for creating a channel or direct message.
type CreateInput struct {
	ClientMsgID       string
	Scope             Scope
	ChannelID         string
	SenderIdentity    string
	SenderDisplayName string
	RecipientIdentity string
	Body              string
	Format            Format
	ReplyToID         string
	TreeRootID        string
	AttachmentIDs     []string
	MentionIdentities []string
	MentionAll        bool
}

// TreeBroadcastInput describes parameters for broadcasting a message to a channel
// and all of its descendants.
type TreeBroadcastInput struct {
	ClientMsgID       string
	RootChannelID     string
	TargetChannelIDs  []string
	SenderIdentity    string
	SenderDisplayName string
	Body              string
	Format            Format
	ReplyToID         string
	AttachmentIDs     []string
	MentionIdentities []string
	MentionAll        bool
}

// ListOptions configures cursor-based message history pagination.
// Results are returned newest-first (descending Seq).
type ListOptions struct {
	Before string
	Limit  int
}

// SearchOptions configures case-insensitive literal substring search within a
// single conversation. Results are returned newest-first (descending Seq).
type SearchOptions struct {
	Query     string
	From      string
	Has       string
	Before    string
	Limit     int
	NotBefore time.Time
}

// ListResult holds a page of message history and pagination metadata.
type ListResult struct {
	Messages   []Message `json:"messages"`
	NextCursor string    `json:"next_cursor,omitempty"`
	HasMore    bool      `json:"has_more"`
}

// ReadCursor tracks the last read message for (identity, channel_id) and its unread count.
type ReadCursor struct {
	Identity          string    `json:"identity"`
	ChannelID         string    `json:"channel_id"`
	LastReadMessageID string    `json:"last_read_message_id"`
	LastReadSeq       uint64    `json:"last_read_seq,omitempty"`
	UnreadCount       int       `json:"unread_count"`
	UpdatedAt         time.Time `json:"updated_at"`
	DisplayName       string    `json:"display_name,omitempty"`
	HasAvatar         bool      `json:"has_avatar,omitempty"`
	AvatarETag        string    `json:"avatar_etag,omitempty"`
}

// DirectReadCursor tracks the last read message for a participant inside a
// symmetric direct-message pair along with their incoming unread count.
type DirectReadCursor struct {
	Identity          string    `json:"identity"`
	PeerIdentity      string    `json:"peer_identity"`
	LastReadMessageID string    `json:"last_read_message_id"`
	LastReadSeq       uint64    `json:"last_read_seq,omitempty"`
	UnreadCount       int       `json:"unread_count"`
	UpdatedAt         time.Time `json:"updated_at,omitzero"`
}

// PeerReadReceipt exposes a DM peer's last read position without leaking their unread count.
type PeerReadReceipt struct {
	Identity          string    `json:"identity"`
	LastReadMessageID string    `json:"last_read_message_id"`
	LastReadSeq       uint64    `json:"last_read_seq,omitempty"`
	UpdatedAt         time.Time `json:"updated_at,omitzero"`
	DisplayName       string    `json:"display_name,omitempty"`
	HasAvatar         bool      `json:"has_avatar,omitempty"`
	AvatarETag        string    `json:"avatar_etag,omitempty"`
}

// DirectConversation summarizes a caller's active direct-message thread with a peer.
type DirectConversation struct {
	PeerIdentity              string    `json:"peer_identity"`
	PeerDisplayName           string    `json:"peer_display_name,omitempty"`
	PeerHasAvatar             bool      `json:"peer_has_avatar,omitempty"`
	PeerAvatarETag            string    `json:"peer_avatar_etag,omitempty"`
	LastMessageID             string    `json:"last_message_id"`
	LastMessageSeq            uint64    `json:"last_message_seq"`
	LastMessagePreview        string    `json:"last_message_preview"`
	LastMessageSenderIdentity string    `json:"last_message_sender_identity"`
	LastMessageAt             time.Time `json:"last_message_at"`
	UnreadCount               int       `json:"unread_count"`
}

// FormatDirectMessagePreview builds a single-line, UTF-8-safe preview snippet for a
// direct-message conversation summary. Attachment-only messages fall back to "[Image]".
func FormatDirectMessagePreview(msg Message) string {
	if msg.DeletedAt != nil {
		return ""
	}
	collapsed := strings.Join(strings.Fields(strings.TrimSpace(msg.Body)), " ")
	if collapsed != "" {
		runes := []rune(collapsed)
		if len(runes) > MaxDirectPreviewRunes {
			return string(runes[:MaxDirectPreviewRunes])
		}
		return collapsed
	}
	if len(msg.AttachmentIDs) > 0 {
		return "[Image]"
	}
	return ""
}

// MessageStore defines the pluggable persistence contract for control-plane messaging.
// Alternative backends (e.g., SQLite or PostgreSQL) can implement this interface
// without changing HTTP handlers or MCP tooling.
type MessageStore interface {
	// Create persists a single channel or direct message idempotently by client_msg_id.
	// Returns deduplicated=true when an identical prior submission is matched.
	Create(in CreateInput) (msg Message, deduplicated bool, err error)

	// CreateTreeBroadcast atomically persists a broadcast across TargetChannelIDs,
	// idempotently keyed by (sender_identity, root_channel_id, client_msg_id).
	CreateTreeBroadcast(in TreeBroadcastInput) (msgs []Message, deduplicated bool, err error)

	// ListChannelMessages returns newest-first paginated history for channelID
	// (including both ScopeChannel and ScopeTree messages targeting channelID).
	ListChannelMessages(channelID string, opts ListOptions) (ListResult, error)

	// ListDirectMessages returns newest-first paginated history for the symmetric
	// conversation between identityA and identityB.
	ListDirectMessages(identityA, identityB string, opts ListOptions) (ListResult, error)

	// SearchChannelMessages searches non-deleted, non-expired messages inside channelID
	// (including ScopeChannel and ScopeTree messages targeting channelID), returning
	// newest-first paginated matches (descending Seq).
	SearchChannelMessages(channelID string, opts SearchOptions) (ListResult, error)

	// SearchDirectMessages searches non-deleted, non-expired messages inside the
	// symmetric conversation between identityA and identityB, returning newest-first
	// paginated matches (descending Seq).
	SearchDirectMessages(identityA, identityB string, opts SearchOptions) (ListResult, error)

	// SetReadCursor persists (identity, channelID) -> lastReadMessageID and returns
	// the updated cursor with recomputed UnreadCount. Advances monotonically.
	SetReadCursor(identity, channelID, lastReadMessageID string) (ReadCursor, error)

	// GetReadCursor returns the persisted cursor (or empty LastReadMessageID when unset)
	// along with the current UnreadCount for (identity, channelID).
	GetReadCursor(identity, channelID string) (ReadCursor, error)

	// ListChannelReadCursors returns all persisted non-empty cursors for channelID,
	// sorted deterministically by updated_at DESC, identity ASC.
	ListChannelReadCursors(channelID string) ([]ReadCursor, error)

	// SetDirectReadCursor persists (identity, peerIdentity) -> lastReadMessageID
	// monotonically and returns the updated cursor, whether it advanced, and any error.
	SetDirectReadCursor(identity, peerIdentity, lastReadMessageID string) (DirectReadCursor, bool, error)

	// GetDirectReadCursor returns the reader's DM cursor (empty LastReadMessageID when unset)
	// along with their incoming unread count from peerIdentity.
	GetDirectReadCursor(identity, peerIdentity string) (DirectReadCursor, error)

	// ListDirectConversations returns the caller's direct-message conversation
	// summaries sorted by last_message_at DESC, peer_identity ASC.
	ListDirectConversations(identity string, limit int) ([]DirectConversation, error)

	// Get returns a single message by ID or ErrNotFound.
	Get(id string) (Message, error)

	// Update edits an existing non-deleted message's body, format, and/or mentions
	// without changing its ID, seq, created_at, or attachment references.
	Update(in UpdateInput) (Message, error)

	// Delete converts a message into a tombstone (keeping ID and seq) and clears
	// body, mentions, and attachment references. Repeated deletes are idempotent
	// and return AlreadyDeleted=true without modifying deleted_at.
	Delete(in DeleteInput) (DeleteResult, error)

	// HasAttachmentReference reports whether any non-deleted message still references attachmentID.
	HasAttachmentReference(attachmentID string) (bool, error)

	// PruneExpired removes all channel, tree, and direct messages created strictly
	// before the cutoff timestamp while preserving read-cursor sequence monotonicity
	// and unread counts. Returns the number of removed messages.
	PruneExpired(before time.Time) (int, error)

	// AddReaction idempotently records identity's emoji reaction on the target message.
	// Changed is true only when a new reaction row was inserted.
	// Returns ErrNotFound if missing, wrong scope, or deleted; ErrInvalidInput for
	// invalid emoji; or ErrReactionLimitExceeded if adding a new distinct emoji exceeds
	// MaxDistinctReactionsPerMessage.
	AddReaction(in ReactionInput) (ReactionResult, error)

	// RemoveReaction idempotently removes identity's emoji reaction on the target message.
	// Changed is true only when an existing reaction row was removed.
	// Returns ErrNotFound if missing, wrong scope, or deleted; ErrInvalidInput for invalid emoji.
	RemoveReaction(in ReactionInput) (ReactionResult, error)

	// GetReactionsBatch loads aggregated reaction summaries for the given message IDs
	// in a single batched query (zero N+1), sorted deterministically by first-added
	// timestamp ASC then emoji ASC. viewerIdentity controls reacted_by_me.
	GetReactionsBatch(messageIDs []string, viewerIdentity string) (map[string][]ReactionSummary, error)
}

// ValidateClientMsgID validates that id is a UUID and returns its lowercase canonical form.
func ValidateClientMsgID(id string) (string, error) {
	trimmed := strings.TrimSpace(id)
	if !uuidPattern.MatchString(trimmed) {
		return "", fmt.Errorf("%w: client_msg_id must be a valid UUID", ErrInvalidInput)
	}
	return strings.ToLower(trimmed), nil
}

// NormalizeFormat validates format (defaulting empty to FormatPlain).
func NormalizeFormat(raw Format) (Format, error) {
	cleaned := Format(strings.ToLower(strings.TrimSpace(string(raw))))
	if cleaned == "" {
		return FormatPlain, nil
	}
	if !cleaned.Valid() {
		return "", fmt.Errorf("%w: format must be %q or %q", ErrInvalidInput, FormatPlain, FormatMarkdown)
	}
	return cleaned, nil
}

// NormalizeSearchQuery trims surrounding whitespace, validates UTF-8, rejects NUL
// bytes, and bounds length to 1..MaxSearchQueryRunes runes. Error messages never
// echo the raw query string.
func NormalizeSearchQuery(raw string) (string, error) {
	if !utf8.ValidString(raw) {
		return "", fmt.Errorf("%w: search query q must be valid UTF-8", ErrInvalidInput)
	}
	if strings.ContainsRune(raw, 0) {
		return "", fmt.Errorf("%w: search query q contains invalid NUL byte", ErrInvalidInput)
	}
	trimmed := strings.TrimSpace(raw)
	runes := utf8.RuneCountInString(trimmed)
	if runes == 0 {
		return "", fmt.Errorf("%w: search query q must not be empty", ErrInvalidInput)
	}
	if runes > MaxSearchQueryRunes {
		return "", fmt.Errorf("%w: search query q exceeds maximum length of %d characters", ErrInvalidInput, MaxSearchQueryRunes)
	}
	return trimmed, nil
}

// NormalizeSearchHas validates the optional "has" search filter.
// Only empty and "image" are accepted.
func NormalizeSearchHas(raw string) (string, error) {
	cleaned := strings.ToLower(strings.TrimSpace(raw))
	if cleaned == "" || cleaned == "image" {
		return cleaned, nil
	}
	return "", fmt.Errorf("%w: unsupported has filter (supported: image)", ErrInvalidInput)
}

// SanitizeAndValidateBody strips NUL and non-whitespace control characters,
// enforces valid UTF-8 and MaxBodyBytes, rejects empty bodies, and rejects raw
// HTML tags or dangerous script URI schemes.
func SanitizeAndValidateBody(raw string) (string, error) {
	if !utf8.ValidString(raw) {
		return "", fmt.Errorf("%w: body must be valid UTF-8", ErrInvalidInput)
	}
	if len(raw) > MaxBodyBytes {
		return "", fmt.Errorf("%w: limit is %d bytes", ErrBodyTooLarge, MaxBodyBytes)
	}

	var b strings.Builder
	b.Grow(len(raw))
	for _, r := range raw {
		if r == 0 || r == '\r' {
			continue
		}
		if unicode.IsControl(r) && r != '\n' && r != '\t' {
			continue
		}
		b.WriteRune(r)
	}
	cleaned := strings.TrimSpace(b.String())
	if cleaned == "" {
		return "", fmt.Errorf("%w: body must not be empty", ErrInvalidInput)
	}
	if len(cleaned) > MaxBodyBytes {
		return "", fmt.Errorf("%w: limit is %d bytes", ErrBodyTooLarge, MaxBodyBytes)
	}
	if rawHTMLTagPattern.MatchString(cleaned) {
		return "", fmt.Errorf("%w: raw HTML is not permitted in message body", ErrInvalidInput)
	}
	if dangerousSchemeRegex.MatchString(cleaned) {
		return "", fmt.Errorf("%w: unsafe URI scheme is not permitted in message body", ErrInvalidInput)
	}
	return cleaned, nil
}

func validateIdentityField(name, raw string, required bool) (string, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		if required {
			return "", fmt.Errorf("%w: %s is required", ErrInvalidInput, name)
		}
		return "", nil
	}
	if !utf8.ValidString(trimmed) || containsControl(trimmed) {
		return "", fmt.Errorf("%w: %s contains invalid control characters", ErrInvalidInput, name)
	}
	if utf8.RuneCountInString(trimmed) > MaxIdentityLength {
		return "", fmt.Errorf("%w: %s exceeds maximum length of %d", ErrInvalidInput, name, MaxIdentityLength)
	}
	return trimmed, nil
}

func sanitizeDisplayName(raw string) (string, error) {
	if raw == "" {
		return "", nil
	}
	if !utf8.ValidString(raw) {
		return "", fmt.Errorf("%w: sender_display_name must be valid UTF-8", ErrInvalidInput)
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
	if utf8.RuneCountInString(cleaned) > MaxDisplayNameLength {
		return "", fmt.Errorf("%w: sender_display_name exceeds maximum length of %d", ErrInvalidInput, MaxDisplayNameLength)
	}
	return cleaned, nil
}

func validateOptionalID(name, raw string) (string, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "", nil
	}
	if !utf8.ValidString(trimmed) || containsControl(trimmed) {
		return "", fmt.Errorf("%w: %s contains invalid characters", ErrInvalidInput, name)
	}
	if utf8.RuneCountInString(trimmed) > MaxReplyToIDLength {
		return "", fmt.Errorf("%w: %s exceeds maximum length of %d", ErrInvalidInput, name, MaxReplyToIDLength)
	}
	return trimmed, nil
}

func validateAttachmentIDs(raw []string) ([]string, error) {
	if len(raw) == 0 {
		return nil, nil
	}
	if len(raw) > MaxAttachmentsPerMessage {
		return nil, fmt.Errorf("%w: attachment_ids exceeds maximum of %d", ErrInvalidInput, MaxAttachmentsPerMessage)
	}
	seen := make(map[string]struct{}, len(raw))
	out := make([]string, 0, len(raw))
	for _, item := range raw {
		id, err := validateOptionalID("attachment_id", item)
		if err != nil {
			return nil, err
		}
		if id == "" {
			return nil, fmt.Errorf("%w: attachment_ids must not contain empty values", ErrInvalidInput)
		}
		if _, dup := seen[id]; dup {
			continue
		}
		seen[id] = struct{}{}
		out = append(out, id)
	}
	return out, nil
}

// ValidateMentionIdentities validates and normalizes structured mention identities.
// It enforces a raw input cap of MaxMentionsPerMessage before deduplication to avoid
// unbounded work, trims whitespace, rejects empty/invalid UTF-8/control/overlength
// entries with ErrInvalidInput, and deduplicates while preserving first-seen order.
func ValidateMentionIdentities(raw []string) ([]string, error) {
	if len(raw) == 0 {
		return nil, nil
	}
	if len(raw) > MaxMentionsPerMessage {
		return nil, fmt.Errorf("%w: mention_identities exceeds maximum of %d", ErrInvalidInput, MaxMentionsPerMessage)
	}
	seen := make(map[string]struct{}, len(raw))
	out := make([]string, 0, len(raw))
	for _, item := range raw {
		id, err := validateIdentityField("mention_identity", item, true)
		if err != nil {
			return nil, err
		}
		if _, dup := seen[id]; dup {
			continue
		}
		seen[id] = struct{}{}
		out = append(out, id)
	}
	return out, nil
}

func containsControl(s string) bool {
	for _, r := range s {
		if unicode.IsControl(r) {
			return true
		}
	}
	return false
}

func directConversationKey(a, b string) string {
	if a > b {
		a, b = b, a
	}
	return a + "\x00" + b
}

func readCursorKey(identity, channelID string) string {
	return identity + "\x00" + channelID
}

func directReadCursorKey(identity, peerIdentity string) string {
	return identity + "\x00" + peerIdentity
}

func makeMessageID(seq uint64) string {
	var buf [4]byte
	_, _ = rand.Read(buf[:])
	return fmt.Sprintf("msg-%012d-%s", seq, hex.EncodeToString(buf[:]))
}

func normalizeListLimit(limit int) (int, error) {
	if limit == 0 {
		return DefaultListLimit, nil
	}
	if limit < 0 || limit > MaxListLimit {
		return 0, fmt.Errorf("%w: limit must be between 1 and %d", ErrInvalidInput, MaxListLimit)
	}
	return limit, nil
}

type persistedReadCursor struct {
	Identity          string    `json:"identity"`
	ChannelID         string    `json:"channel_id"`
	LastReadMessageID string    `json:"last_read_message_id"`
	LastReadSeq       uint64    `json:"last_read_seq,omitempty"`
	UpdatedAt         time.Time `json:"updated_at"`
}

type persistedDirectReadCursor struct {
	Identity          string    `json:"identity"`
	PeerIdentity      string    `json:"peer_identity"`
	LastReadMessageID string    `json:"last_read_message_id"`
	LastReadSeq       uint64    `json:"last_read_seq,omitempty"`
	UpdatedAt         time.Time `json:"updated_at"`
}

type persistedReaction struct {
	MessageID string    `json:"message_id"`
	Emoji     string    `json:"emoji"`
	Identity  string    `json:"identity"`
	CreatedAt time.Time `json:"created_at"`
}

type snapshot struct {
	SchemaVersion int                         `json:"schema_version"`
	NextSeq       uint64                      `json:"next_seq"`
	Messages      []Message                   `json:"messages"`
	ReadCursors   []persistedReadCursor       `json:"read_cursors,omitempty"`
	DMReadCursors []persistedDirectReadCursor `json:"dm_read_cursors,omitempty"`
	Reactions     []persistedReaction         `json:"reactions,omitempty"`
}

type treeDedupKey struct {
	senderIdentity string
	rootChannelID  string
	clientMsgID    string
}

// MemoryStore is a thread-safe in-memory MessageStore implementation.
// When filePath is non-empty (via NewJSONFileStore), every mutation persists
// atomically using 0600 temp file -> Sync -> Close -> Rename.
type MemoryStore struct {
	mu            sync.RWMutex
	filePath      string
	now           func() time.Time
	nextSeq       uint64
	messages      []Message
	byID          map[string]Message
	byClientID    map[string]Message
	byTreeDedup   map[treeDedupKey][]string
	readCursors   map[string]persistedReadCursor
	dmReadCursors map[string]persistedDirectReadCursor
	reactions     map[string]map[string]map[string]time.Time // messageID -> emoji -> identity -> createdAt
}

// NewMemoryStore creates an empty in-memory MessageStore.
func NewMemoryStore() *MemoryStore {
	return &MemoryStore{
		now:           func() time.Time { return time.Now().UTC() },
		nextSeq:       1,
		byID:          make(map[string]Message),
		byClientID:    make(map[string]Message),
		byTreeDedup:   make(map[treeDedupKey][]string),
		readCursors:   make(map[string]persistedReadCursor),
		dmReadCursors: make(map[string]persistedDirectReadCursor),
		reactions:     make(map[string]map[string]map[string]time.Time),
	}
}

// NewJSONFileStore creates a MessageStore backed by an atomic 0600 JSON file.
// If path does not yet exist, it initializes empty and creates the file on first write.
func NewJSONFileStore(path string) (*MemoryStore, error) {
	cleaned := strings.TrimSpace(path)
	if cleaned == "" {
		return nil, errors.New("message store file path must not be empty")
	}
	s := NewMemoryStore()
	s.filePath = cleaned
	if err := s.loadLocked(); err != nil {
		return nil, err
	}
	return s, nil
}

// FilePath returns the configured JSON persistence path (empty for pure memory).
func (s *MemoryStore) FilePath() string {
	return s.filePath
}

func (s *MemoryStore) loadLocked() error {
	data, err := os.ReadFile(s.filePath)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return fmt.Errorf("read messages file %q: %w", s.filePath, err)
	}
	if len(strings.TrimSpace(string(data))) == 0 {
		return nil
	}
	var snap snapshot
	if err := json.Unmarshal(data, &snap); err != nil {
		return fmt.Errorf("decode messages file %q: %w", s.filePath, err)
	}
	if snap.SchemaVersion != 0 && snap.SchemaVersion != snapshotSchemaVersion {
		return fmt.Errorf("unsupported messages snapshot schema_version %d", snap.SchemaVersion)
	}

	sort.Slice(snap.Messages, func(i, j int) bool {
		return snap.Messages[i].Seq < snap.Messages[j].Seq
	})

	maxSeq := uint64(0)
	s.messages = make([]Message, 0, len(snap.Messages))
	for _, m := range snap.Messages {
		if m.Seq > maxSeq {
			maxSeq = m.Seq
		}
		s.messages = append(s.messages, m)
		s.byID[m.ID] = m
		if m.Scope == ScopeTree && m.TreeRootID != "" {
			tk := treeDedupKey{
				senderIdentity: m.SenderIdentity,
				rootChannelID:  m.TreeRootID,
				clientMsgID:    m.ClientMsgID,
			}
			s.byTreeDedup[tk] = append(s.byTreeDedup[tk], m.ID)
		} else {
			s.byClientID[m.ClientMsgID] = m
		}
	}
	if snap.NextSeq > maxSeq {
		s.nextSeq = snap.NextSeq
	} else {
		s.nextSeq = maxSeq + 1
	}
	if s.nextSeq == 0 {
		s.nextSeq = 1
	}
	for _, rc := range snap.ReadCursors {
		if rc.Identity == "" || rc.ChannelID == "" {
			continue
		}
		if m, found := s.byID[rc.LastReadMessageID]; found &&
			(m.Scope == ScopeChannel || m.Scope == ScopeTree) &&
			m.ChannelID == rc.ChannelID &&
			m.Seq > rc.LastReadSeq {
			rc.LastReadSeq = m.Seq
		}
		s.readCursors[readCursorKey(rc.Identity, rc.ChannelID)] = rc
	}
	for _, drc := range snap.DMReadCursors {
		if drc.Identity == "" || drc.PeerIdentity == "" || drc.LastReadMessageID == "" {
			continue
		}
		pairKey := directConversationKey(drc.Identity, drc.PeerIdentity)
		if m, found := s.byID[drc.LastReadMessageID]; found &&
			m.Scope == ScopeDirect &&
			directConversationKey(m.SenderIdentity, m.RecipientIdentity) == pairKey &&
			m.Seq > drc.LastReadSeq {
			drc.LastReadSeq = m.Seq
		}
		s.dmReadCursors[directReadCursorKey(drc.Identity, drc.PeerIdentity)] = drc
	}
	for _, rx := range snap.Reactions {
		if rx.MessageID == "" || rx.Emoji == "" || rx.Identity == "" {
			continue
		}
		m, found := s.byID[rx.MessageID]
		if !found || m.DeletedAt != nil {
			continue
		}
		byEmoji := s.reactions[rx.MessageID]
		if byEmoji == nil {
			byEmoji = make(map[string]map[string]time.Time)
			s.reactions[rx.MessageID] = byEmoji
		}
		byUser := byEmoji[rx.Emoji]
		if byUser == nil {
			byUser = make(map[string]time.Time)
			byEmoji[rx.Emoji] = byUser
		}
		byUser[rx.Identity] = rx.CreatedAt.UTC()
	}
	return nil
}

func (s *MemoryStore) persistLocked() error {
	if s.filePath == "" {
		return nil
	}
	cursors := make([]persistedReadCursor, 0, len(s.readCursors))
	for _, rc := range s.readCursors {
		cursors = append(cursors, rc)
	}
	sort.Slice(cursors, func(i, j int) bool {
		if cursors[i].Identity != cursors[j].Identity {
			return cursors[i].Identity < cursors[j].Identity
		}
		return cursors[i].ChannelID < cursors[j].ChannelID
	})

	dmCursors := make([]persistedDirectReadCursor, 0, len(s.dmReadCursors))
	for _, drc := range s.dmReadCursors {
		dmCursors = append(dmCursors, drc)
	}
	sort.Slice(dmCursors, func(i, j int) bool {
		if dmCursors[i].Identity != dmCursors[j].Identity {
			return dmCursors[i].Identity < dmCursors[j].Identity
		}
		return dmCursors[i].PeerIdentity < dmCursors[j].PeerIdentity
	})

	var reactions []persistedReaction
	for msgID, byEmoji := range s.reactions {
		for emoji, byUser := range byEmoji {
			for identity, createdAt := range byUser {
				reactions = append(reactions, persistedReaction{
					MessageID: msgID,
					Emoji:     emoji,
					Identity:  identity,
					CreatedAt: createdAt.UTC(),
				})
			}
		}
	}
	sort.Slice(reactions, func(i, j int) bool {
		if reactions[i].MessageID != reactions[j].MessageID {
			return reactions[i].MessageID < reactions[j].MessageID
		}
		if reactions[i].Emoji != reactions[j].Emoji {
			return reactions[i].Emoji < reactions[j].Emoji
		}
		return reactions[i].Identity < reactions[j].Identity
	})

	snap := snapshot{
		SchemaVersion: snapshotSchemaVersion,
		NextSeq:       s.nextSeq,
		Messages:      s.messages,
		ReadCursors:   cursors,
		DMReadCursors: dmCursors,
		Reactions:     reactions,
	}
	if snap.Messages == nil {
		snap.Messages = []Message{}
	}
	payload, err := json.MarshalIndent(snap, "", "  ")
	if err != nil {
		return fmt.Errorf("encode messages snapshot: %w", err)
	}
	payload = append(payload, '\n')

	dir := filepath.Dir(s.filePath)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return fmt.Errorf("create messages directory %q: %w", dir, err)
	}

	tmp, err := os.CreateTemp(dir, ".messages-*.tmp")
	if err != nil {
		return fmt.Errorf("create temp messages file: %w", err)
	}
	tmpName := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpName)
		}
	}()

	if err := tmp.Chmod(0o600); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("chmod temp messages file: %w", err)
	}
	if _, err := tmp.Write(payload); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("write temp messages file: %w", err)
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("sync temp messages file: %w", err)
	}
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("close temp messages file: %w", err)
	}
	if err := os.Rename(tmpName, s.filePath); err != nil {
		return fmt.Errorf("rename temp messages file to %q: %w", s.filePath, err)
	}
	cleanup = false
	return nil
}

// Create persists a single channel or direct message idempotently by client_msg_id.
func (s *MemoryStore) Create(in CreateInput) (Message, bool, error) {
	clientMsgID, err := ValidateClientMsgID(in.ClientMsgID)
	if err != nil {
		return Message{}, false, err
	}
	if in.Scope != ScopeChannel && in.Scope != ScopeDirect {
		return Message{}, false, fmt.Errorf("%w: scope must be %q or %q", ErrInvalidInput, ScopeChannel, ScopeDirect)
	}
	senderID, err := validateIdentityField("sender_identity", in.SenderIdentity, true)
	if err != nil {
		return Message{}, false, err
	}
	displayName, err := sanitizeDisplayName(in.SenderDisplayName)
	if err != nil {
		return Message{}, false, err
	}
	format, err := NormalizeFormat(in.Format)
	if err != nil {
		return Message{}, false, err
	}
	attachmentIDs, err := validateAttachmentIDs(in.AttachmentIDs)
	if err != nil {
		return Message{}, false, err
	}
	mentionIdentities, err := ValidateMentionIdentities(in.MentionIdentities)
	if err != nil {
		return Message{}, false, err
	}
	if in.Scope == ScopeDirect && in.MentionAll {
		return Message{}, false, fmt.Errorf("%w: mention_all is not allowed on direct messages", ErrInvalidInput)
	}
	var body string
	if strings.TrimSpace(in.Body) != "" || len(attachmentIDs) == 0 {
		body, err = SanitizeAndValidateBody(in.Body)
		if err != nil {
			return Message{}, false, err
		}
	}
	replyToID, err := validateOptionalID("reply_to_id", in.ReplyToID)
	if err != nil {
		return Message{}, false, err
	}

	var channelID, recipientID string
	if in.Scope == ScopeChannel {
		channelID, err = validateIdentityField("channel_id", in.ChannelID, true)
		if err != nil {
			return Message{}, false, err
		}
		if strings.TrimSpace(in.RecipientIdentity) != "" {
			return Message{}, false, fmt.Errorf("%w: recipient_identity must be empty for channel messages", ErrInvalidInput)
		}
	} else {
		recipientID, err = validateIdentityField("recipient_identity", in.RecipientIdentity, true)
		if err != nil {
			return Message{}, false, err
		}
		if strings.TrimSpace(in.ChannelID) != "" {
			return Message{}, false, fmt.Errorf("%w: channel_id must be empty for direct messages", ErrInvalidInput)
		}
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	if existing, ok := s.byClientID[clientMsgID]; ok {
		if existing.Scope != in.Scope ||
			existing.SenderIdentity != senderID ||
			existing.ChannelID != channelID ||
			existing.RecipientIdentity != recipientID {
			return Message{}, false, ErrIdempotencyConflict
		}
		return existing, true, nil
	}

	seq := s.nextSeq
	msg := Message{
		ID:                makeMessageID(seq),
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

	prevNext := s.nextSeq
	s.nextSeq++
	s.messages = append(s.messages, msg)
	s.byID[msg.ID] = msg
	s.byClientID[clientMsgID] = msg

	if err := s.persistLocked(); err != nil {
		// Roll back in-memory state so memory and disk never diverge.
		s.messages = s.messages[:len(s.messages)-1]
		delete(s.byID, msg.ID)
		delete(s.byClientID, clientMsgID)
		s.nextSeq = prevNext
		return Message{}, false, err
	}
	return msg, false, nil
}

// CreateTreeBroadcast atomically persists a tree broadcast across TargetChannelIDs.
func (s *MemoryStore) CreateTreeBroadcast(in TreeBroadcastInput) ([]Message, bool, error) {
	clientMsgID, err := ValidateClientMsgID(in.ClientMsgID)
	if err != nil {
		return nil, false, err
	}
	rootID, err := validateIdentityField("root_channel_id", in.RootChannelID, true)
	if err != nil {
		return nil, false, err
	}
	senderID, err := validateIdentityField("sender_identity", in.SenderIdentity, true)
	if err != nil {
		return nil, false, err
	}
	displayName, err := sanitizeDisplayName(in.SenderDisplayName)
	if err != nil {
		return nil, false, err
	}
	format, err := NormalizeFormat(in.Format)
	if err != nil {
		return nil, false, err
	}
	attachmentIDs, err := validateAttachmentIDs(in.AttachmentIDs)
	if err != nil {
		return nil, false, err
	}
	mentionIdentities, err := ValidateMentionIdentities(in.MentionIdentities)
	if err != nil {
		return nil, false, err
	}
	var body string
	if strings.TrimSpace(in.Body) != "" || len(attachmentIDs) == 0 {
		body, err = SanitizeAndValidateBody(in.Body)
		if err != nil {
			return nil, false, err
		}
	}
	replyToID, err := validateOptionalID("reply_to_id", in.ReplyToID)
	if err != nil {
		return nil, false, err
	}

	if len(in.TargetChannelIDs) == 0 {
		return nil, false, fmt.Errorf("%w: at least one target channel is required", ErrInvalidInput)
	}
	seenTargets := make(map[string]struct{}, len(in.TargetChannelIDs))
	targets := make([]string, 0, len(in.TargetChannelIDs))
	for _, raw := range in.TargetChannelIDs {
		tid, err := validateIdentityField("target_channel_id", raw, true)
		if err != nil {
			return nil, false, err
		}
		if _, dup := seenTargets[tid]; dup {
			continue
		}
		seenTargets[tid] = struct{}{}
		targets = append(targets, tid)
	}
	if len(targets) > MaxTreeBroadcastChannels {
		return nil, false, fmt.Errorf("%w: tree broadcast target count %d exceeds limit %d", ErrBodyTooLarge, len(targets), MaxTreeBroadcastChannels)
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	tk := treeDedupKey{
		senderIdentity: senderID,
		rootChannelID:  rootID,
		clientMsgID:    clientMsgID,
	}
	if existingIDs, ok := s.byTreeDedup[tk]; ok && len(existingIDs) > 0 {
		out := make([]Message, 0, len(existingIDs))
		for _, id := range existingIDs {
			if m, found := s.byID[id]; found {
				out = append(out, m)
			}
		}
		return out, true, nil
	}

	if _, conflict := s.byClientID[clientMsgID]; conflict {
		return nil, false, ErrIdempotencyConflict
	}

	prevNext := s.nextSeq
	prevLen := len(s.messages)
	now := s.now()
	created := make([]Message, 0, len(targets))
	ids := make([]string, 0, len(targets))

	for _, tid := range targets {
		seq := s.nextSeq
		s.nextSeq++
		msg := Message{
			ID:                makeMessageID(seq),
			Seq:               seq,
			ClientMsgID:       clientMsgID,
			Scope:             ScopeTree,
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
		s.messages = append(s.messages, msg)
		s.byID[msg.ID] = msg
		created = append(created, msg)
		ids = append(ids, msg.ID)
	}
	s.byTreeDedup[tk] = ids

	if err := s.persistLocked(); err != nil {
		s.messages = s.messages[:prevLen]
		for _, id := range ids {
			delete(s.byID, id)
		}
		delete(s.byTreeDedup, tk)
		s.nextSeq = prevNext
		return nil, false, err
	}
	return created, false, nil
}

// ListChannelMessages returns newest-first paginated history for channelID.
func (s *MemoryStore) ListChannelMessages(channelID string, opts ListOptions) (ListResult, error) {
	cid, err := validateIdentityField("channel_id", channelID, true)
	if err != nil {
		return ListResult{}, err
	}
	limit, err := normalizeListLimit(opts.Limit)
	if err != nil {
		return ListResult{}, err
	}

	s.mu.RLock()
	defer s.mu.RUnlock()

	beforeSeq, hasBefore, err := s.resolveBeforeSeqLocked(opts.Before, func(m Message) bool {
		return (m.Scope == ScopeChannel || m.Scope == ScopeTree) && m.ChannelID == cid
	})
	if err != nil {
		return ListResult{}, err
	}

	matched := make([]Message, 0, limit+1)
	for i := len(s.messages) - 1; i >= 0; i-- {
		m := s.messages[i]
		if m.Scope != ScopeChannel && m.Scope != ScopeTree {
			continue
		}
		if m.ChannelID != cid {
			continue
		}
		if hasBefore && m.Seq >= beforeSeq {
			continue
		}
		matched = append(matched, cloneStoredMessage(m))
		if len(matched) == limit+1 {
			break
		}
	}

	return buildListResult(matched, limit), nil
}

// ListDirectMessages returns newest-first paginated history for the symmetric
// conversation between identityA and identityB.
func (s *MemoryStore) ListDirectMessages(identityA, identityB string, opts ListOptions) (ListResult, error) {
	a, err := validateIdentityField("identity", identityA, true)
	if err != nil {
		return ListResult{}, err
	}
	b, err := validateIdentityField("peer_identity", identityB, true)
	if err != nil {
		return ListResult{}, err
	}
	limit, err := normalizeListLimit(opts.Limit)
	if err != nil {
		return ListResult{}, err
	}

	pairKey := directConversationKey(a, b)

	s.mu.RLock()
	defer s.mu.RUnlock()

	beforeSeq, hasBefore, err := s.resolveBeforeSeqLocked(opts.Before, func(m Message) bool {
		return m.Scope == ScopeDirect && directConversationKey(m.SenderIdentity, m.RecipientIdentity) == pairKey
	})
	if err != nil {
		return ListResult{}, err
	}

	matched := make([]Message, 0, limit+1)
	for i := len(s.messages) - 1; i >= 0; i-- {
		m := s.messages[i]
		if m.Scope != ScopeDirect {
			continue
		}
		if directConversationKey(m.SenderIdentity, m.RecipientIdentity) != pairKey {
			continue
		}
		if hasBefore && m.Seq >= beforeSeq {
			continue
		}
		matched = append(matched, cloneStoredMessage(m))
		if len(matched) == limit+1 {
			break
		}
	}

	return buildListResult(matched, limit), nil
}

// SearchChannelMessages searches non-deleted, non-expired messages inside channelID
// using case-insensitive literal substring matching, ordered newest-first (descending Seq).
func (s *MemoryStore) SearchChannelMessages(channelID string, opts SearchOptions) (ListResult, error) {
	cid, err := validateIdentityField("channel_id", channelID, true)
	if err != nil {
		return ListResult{}, err
	}
	query, err := NormalizeSearchQuery(opts.Query)
	if err != nil {
		return ListResult{}, err
	}
	from, err := validateIdentityField("from", opts.From, false)
	if err != nil {
		return ListResult{}, err
	}
	has, err := NormalizeSearchHas(opts.Has)
	if err != nil {
		return ListResult{}, err
	}
	limit, err := normalizeListLimit(opts.Limit)
	if err != nil {
		return ListResult{}, err
	}

	lowerQuery := strings.ToLower(query)
	hasNotBefore := !opts.NotBefore.IsZero()
	notBefore := opts.NotBefore.UTC()

	s.mu.RLock()
	defer s.mu.RUnlock()

	beforeSeq, hasBefore, err := s.resolveBeforeSeqLocked(opts.Before, func(m Message) bool {
		return (m.Scope == ScopeChannel || m.Scope == ScopeTree) && m.ChannelID == cid
	})
	if err != nil {
		return ListResult{}, err
	}

	matched := make([]Message, 0, min(limit+1, 64))
	for i := len(s.messages) - 1; i >= 0; i-- {
		m := s.messages[i]
		if m.Scope != ScopeChannel && m.Scope != ScopeTree {
			continue
		}
		if m.ChannelID != cid {
			continue
		}
		if hasBefore && m.Seq >= beforeSeq {
			continue
		}
		if m.DeletedAt != nil {
			continue
		}
		if hasNotBefore && m.CreatedAt.UTC().Before(notBefore) {
			continue
		}
		if from != "" && m.SenderIdentity != from {
			continue
		}
		if has == "image" && len(m.AttachmentIDs) == 0 {
			continue
		}
		if !strings.Contains(strings.ToLower(m.Body), lowerQuery) {
			continue
		}
		matched = append(matched, cloneStoredMessage(m))
		if len(matched) == limit+1 {
			break
		}
	}

	return buildListResult(matched, limit), nil
}

// SearchDirectMessages searches non-deleted, non-expired messages inside the symmetric
// direct conversation between identityA and identityB using case-insensitive literal
// substring matching, ordered newest-first (descending Seq).
func (s *MemoryStore) SearchDirectMessages(identityA, identityB string, opts SearchOptions) (ListResult, error) {
	a, err := validateIdentityField("identity", identityA, true)
	if err != nil {
		return ListResult{}, err
	}
	b, err := validateIdentityField("peer_identity", identityB, true)
	if err != nil {
		return ListResult{}, err
	}
	query, err := NormalizeSearchQuery(opts.Query)
	if err != nil {
		return ListResult{}, err
	}
	from, err := validateIdentityField("from", opts.From, false)
	if err != nil {
		return ListResult{}, err
	}
	has, err := NormalizeSearchHas(opts.Has)
	if err != nil {
		return ListResult{}, err
	}
	limit, err := normalizeListLimit(opts.Limit)
	if err != nil {
		return ListResult{}, err
	}

	pairKey := directConversationKey(a, b)
	lowerQuery := strings.ToLower(query)
	hasNotBefore := !opts.NotBefore.IsZero()
	notBefore := opts.NotBefore.UTC()

	s.mu.RLock()
	defer s.mu.RUnlock()

	beforeSeq, hasBefore, err := s.resolveBeforeSeqLocked(opts.Before, func(m Message) bool {
		return m.Scope == ScopeDirect && directConversationKey(m.SenderIdentity, m.RecipientIdentity) == pairKey
	})
	if err != nil {
		return ListResult{}, err
	}

	if from != "" && from != a && from != b {
		return buildListResult(nil, limit), nil
	}

	matched := make([]Message, 0, min(limit+1, 64))
	for i := len(s.messages) - 1; i >= 0; i-- {
		m := s.messages[i]
		if m.Scope != ScopeDirect {
			continue
		}
		if directConversationKey(m.SenderIdentity, m.RecipientIdentity) != pairKey {
			continue
		}
		if hasBefore && m.Seq >= beforeSeq {
			continue
		}
		if m.DeletedAt != nil {
			continue
		}
		if hasNotBefore && m.CreatedAt.UTC().Before(notBefore) {
			continue
		}
		if from != "" && m.SenderIdentity != from {
			continue
		}
		if has == "image" && len(m.AttachmentIDs) == 0 {
			continue
		}
		if !strings.Contains(strings.ToLower(m.Body), lowerQuery) {
			continue
		}
		matched = append(matched, cloneStoredMessage(m))
		if len(matched) == limit+1 {
			break
		}
	}

	return buildListResult(matched, limit), nil
}

func (s *MemoryStore) resolveBeforeSeqLocked(raw string, matches func(Message) bool) (uint64, bool, error) {
	cursor := strings.TrimSpace(raw)
	if cursor == "" {
		return 0, false, nil
	}
	if m, ok := s.byID[cursor]; ok {
		if matches != nil && !matches(m) {
			return 0, false, fmt.Errorf("%w: unknown cursor %q", ErrInvalidCursor, cursor)
		}
		return m.Seq, true, nil
	}
	if seq, err := strconv.ParseUint(cursor, 10, 64); err == nil && seq > 0 {
		return seq, true, nil
	}
	return 0, false, fmt.Errorf("%w: unknown cursor %q", ErrInvalidCursor, cursor)
}

func buildListResult(matched []Message, limit int) ListResult {
	hasMore := len(matched) > limit
	if hasMore {
		matched = matched[:limit]
	}
	if matched == nil {
		matched = []Message{}
	}
	nextCursor := ""
	if hasMore && len(matched) > 0 {
		nextCursor = matched[len(matched)-1].ID
	}
	return ListResult{
		Messages:   matched,
		NextCursor: nextCursor,
		HasMore:    hasMore,
	}
}

// SetReadCursor persists (identity, channelID) -> lastReadMessageID monotonically
// and returns the cursor with recomputed UnreadCount.
func (s *MemoryStore) SetReadCursor(identity, channelID, lastReadMessageID string) (ReadCursor, error) {
	id, err := validateIdentityField("identity", identity, true)
	if err != nil {
		return ReadCursor{}, err
	}
	if err := rejectReservedReader(id); err != nil {
		return ReadCursor{}, err
	}
	cid, err := validateIdentityField("channel_id", channelID, true)
	if err != nil {
		return ReadCursor{}, err
	}
	msgID, err := validateOptionalID("last_read_message_id", lastReadMessageID)
	if err != nil {
		return ReadCursor{}, err
	}
	if msgID == "" {
		return ReadCursor{}, fmt.Errorf("%w: last_read_message_id is required", ErrInvalidInput)
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	msg, ok := s.byID[msgID]
	if !ok || (msg.Scope != ScopeChannel && msg.Scope != ScopeTree) || msg.ChannelID != cid {
		return ReadCursor{}, fmt.Errorf("%w: message %q not found in channel %q", ErrNotFound, msgID, cid)
	}

	key := readCursorKey(id, cid)
	prev, hadPrev := s.readCursors[key]
	if hadPrev {
		existingSeq := s.resolveChannelCursorSeqLocked(prev, cid)
		if existingSeq > msg.Seq {
			return ReadCursor{
				Identity:          prev.Identity,
				ChannelID:         prev.ChannelID,
				LastReadMessageID: prev.LastReadMessageID,
				LastReadSeq:       existingSeq,
				UnreadCount:       s.countUnreadLocked(cid, existingSeq),
				UpdatedAt:         prev.UpdatedAt,
			}, nil
		}
	}

	rc := persistedReadCursor{
		Identity:          id,
		ChannelID:         cid,
		LastReadMessageID: msgID,
		LastReadSeq:       msg.Seq,
		UpdatedAt:         s.now(),
	}
	s.readCursors[key] = rc

	if err := s.persistLocked(); err != nil {
		if hadPrev {
			s.readCursors[key] = prev
		} else {
			delete(s.readCursors, key)
		}
		return ReadCursor{}, err
	}

	unread := s.countUnreadLocked(cid, msg.Seq)
	return ReadCursor{
		Identity:          rc.Identity,
		ChannelID:         rc.ChannelID,
		LastReadMessageID: rc.LastReadMessageID,
		LastReadSeq:       msg.Seq,
		UnreadCount:       unread,
		UpdatedAt:         rc.UpdatedAt,
	}, nil
}

// GetReadCursor returns the read cursor and current unread count for (identity, channelID).
func (s *MemoryStore) GetReadCursor(identity, channelID string) (ReadCursor, error) {
	id, err := validateIdentityField("identity", identity, true)
	if err != nil {
		return ReadCursor{}, err
	}
	if err := rejectReservedReader(id); err != nil {
		return ReadCursor{}, err
	}
	cid, err := validateIdentityField("channel_id", channelID, true)
	if err != nil {
		return ReadCursor{}, err
	}

	s.mu.RLock()
	defer s.mu.RUnlock()

	rc, ok := s.readCursors[readCursorKey(id, cid)]
	if !ok {
		return ReadCursor{
			Identity:    id,
			ChannelID:   cid,
			UnreadCount: s.countUnreadLocked(cid, 0),
		}, nil
	}

	afterSeq := s.resolveChannelCursorSeqLocked(rc, cid)
	return ReadCursor{
		Identity:          rc.Identity,
		ChannelID:         rc.ChannelID,
		LastReadMessageID: rc.LastReadMessageID,
		LastReadSeq:       afterSeq,
		UnreadCount:       s.countUnreadLocked(cid, afterSeq),
		UpdatedAt:         rc.UpdatedAt,
	}, nil
}

// ListChannelReadCursors returns all persisted non-empty cursors for channelID,
// sorted deterministically by updated_at DESC, identity ASC.
func (s *MemoryStore) ListChannelReadCursors(channelID string) ([]ReadCursor, error) {
	cid, err := validateIdentityField("channel_id", channelID, true)
	if err != nil {
		return nil, err
	}

	s.mu.RLock()
	defer s.mu.RUnlock()

	out := make([]ReadCursor, 0)
	for _, rc := range s.readCursors {
		if rc.ChannelID != cid || rc.LastReadMessageID == "" || IsReservedReaderIdentity(rc.Identity) {
			continue
		}
		afterSeq := s.resolveChannelCursorSeqLocked(rc, cid)
		out = append(out, ReadCursor{
			Identity:          rc.Identity,
			ChannelID:         rc.ChannelID,
			LastReadMessageID: rc.LastReadMessageID,
			LastReadSeq:       afterSeq,
			UnreadCount:       s.countUnreadLocked(cid, afterSeq),
			UpdatedAt:         rc.UpdatedAt,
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
func (s *MemoryStore) SetDirectReadCursor(identity, peerIdentity, lastReadMessageID string) (DirectReadCursor, bool, error) {
	id, err := validateIdentityField("identity", identity, true)
	if err != nil {
		return DirectReadCursor{}, false, err
	}
	peerID, err := validateIdentityField("peer_identity", peerIdentity, true)
	if err != nil {
		return DirectReadCursor{}, false, err
	}
	msgID, err := validateOptionalID("last_read_message_id", lastReadMessageID)
	if err != nil {
		return DirectReadCursor{}, false, err
	}
	if msgID == "" {
		return DirectReadCursor{}, false, fmt.Errorf("%w: last_read_message_id is required", ErrInvalidInput)
	}

	pairKey := directConversationKey(id, peerID)

	s.mu.Lock()
	defer s.mu.Unlock()

	msg, ok := s.byID[msgID]
	if !ok || msg.Scope != ScopeDirect || directConversationKey(msg.SenderIdentity, msg.RecipientIdentity) != pairKey {
		return DirectReadCursor{}, false, fmt.Errorf("%w: direct message %q not found for conversation", ErrNotFound, msgID)
	}

	key := directReadCursorKey(id, peerID)
	prev, hadPrev := s.dmReadCursors[key]
	var existingSeq uint64
	if hadPrev {
		existingSeq = s.resolveDirectCursorSeqLocked(prev, pairKey)
		if existingSeq > msg.Seq {
			return DirectReadCursor{
				Identity:          prev.Identity,
				PeerIdentity:      prev.PeerIdentity,
				LastReadMessageID: prev.LastReadMessageID,
				LastReadSeq:       existingSeq,
				UnreadCount:       s.countDirectUnreadLocked(id, peerID, existingSeq),
				UpdatedAt:         prev.UpdatedAt,
			}, false, nil
		}
	}

	drc := persistedDirectReadCursor{
		Identity:          id,
		PeerIdentity:      peerID,
		LastReadMessageID: msgID,
		LastReadSeq:       msg.Seq,
		UpdatedAt:         s.now(),
	}
	s.dmReadCursors[key] = drc

	if err := s.persistLocked(); err != nil {
		if hadPrev {
			s.dmReadCursors[key] = prev
		} else {
			delete(s.dmReadCursors, key)
		}
		return DirectReadCursor{}, false, err
	}

	advanced := !hadPrev || msg.Seq > existingSeq
	return DirectReadCursor{
		Identity:          drc.Identity,
		PeerIdentity:      drc.PeerIdentity,
		LastReadMessageID: drc.LastReadMessageID,
		LastReadSeq:       msg.Seq,
		UnreadCount:       s.countDirectUnreadLocked(id, peerID, msg.Seq),
		UpdatedAt:         drc.UpdatedAt,
	}, advanced, nil
}

// GetDirectReadCursor returns the reader's DM cursor and incoming unread count from peerIdentity.
func (s *MemoryStore) GetDirectReadCursor(identity, peerIdentity string) (DirectReadCursor, error) {
	id, err := validateIdentityField("identity", identity, true)
	if err != nil {
		return DirectReadCursor{}, err
	}
	peerID, err := validateIdentityField("peer_identity", peerIdentity, true)
	if err != nil {
		return DirectReadCursor{}, err
	}

	pairKey := directConversationKey(id, peerID)

	s.mu.RLock()
	defer s.mu.RUnlock()

	drc, ok := s.dmReadCursors[directReadCursorKey(id, peerID)]
	if !ok {
		return DirectReadCursor{
			Identity:     id,
			PeerIdentity: peerID,
			UnreadCount:  s.countDirectUnreadLocked(id, peerID, 0),
		}, nil
	}

	afterSeq := s.resolveDirectCursorSeqLocked(drc, pairKey)
	return DirectReadCursor{
		Identity:          drc.Identity,
		PeerIdentity:      drc.PeerIdentity,
		LastReadMessageID: drc.LastReadMessageID,
		LastReadSeq:       afterSeq,
		UnreadCount:       s.countDirectUnreadLocked(id, peerID, afterSeq),
		UpdatedAt:         drc.UpdatedAt,
	}, nil
}

// ListDirectConversations returns the caller's direct-message conversation
// summaries sorted by last_message_at DESC, peer_identity ASC.
func (s *MemoryStore) ListDirectConversations(identity string, limit int) ([]DirectConversation, error) {
	id, err := validateIdentityField("identity", identity, true)
	if err != nil {
		return nil, err
	}
	normLimit, err := normalizeListLimit(limit)
	if err != nil {
		return nil, err
	}

	s.mu.RLock()
	defer s.mu.RUnlock()

	latestByPeer := make(map[string]Message)
	for _, m := range s.messages {
		if m.Scope != ScopeDirect {
			continue
		}
		var peer string
		switch {
		case m.SenderIdentity == id:
			peer = m.RecipientIdentity
		case m.RecipientIdentity == id:
			peer = m.SenderIdentity
		default:
			continue
		}
		if prev, exists := latestByPeer[peer]; !exists || m.Seq > prev.Seq {
			latestByPeer[peer] = m
		}
	}

	out := make([]DirectConversation, 0, len(latestByPeer))
	for peer, lastMsg := range latestByPeer {
		var lastReadSeq uint64
		if drc, ok := s.dmReadCursors[directReadCursorKey(id, peer)]; ok {
			pairKey := directConversationKey(id, peer)
			lastReadSeq = s.resolveDirectCursorSeqLocked(drc, pairKey)
		}
		out = append(out, DirectConversation{
			PeerIdentity:              peer,
			LastMessageID:             lastMsg.ID,
			LastMessageSeq:            lastMsg.Seq,
			LastMessagePreview:        FormatDirectMessagePreview(lastMsg),
			LastMessageSenderIdentity: lastMsg.SenderIdentity,
			LastMessageAt:             lastMsg.CreatedAt,
			UnreadCount:               s.countDirectUnreadLocked(id, peer, lastReadSeq),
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

func (s *MemoryStore) resolveChannelCursorSeqLocked(rc persistedReadCursor, channelID string) uint64 {
	seq := rc.LastReadSeq
	if m, found := s.byID[rc.LastReadMessageID]; found &&
		(m.Scope == ScopeChannel || m.Scope == ScopeTree) &&
		m.ChannelID == channelID &&
		m.Seq > seq {
		seq = m.Seq
	}
	return seq
}

func (s *MemoryStore) resolveDirectCursorSeqLocked(drc persistedDirectReadCursor, pairKey string) uint64 {
	seq := drc.LastReadSeq
	if m, found := s.byID[drc.LastReadMessageID]; found &&
		m.Scope == ScopeDirect &&
		directConversationKey(m.SenderIdentity, m.RecipientIdentity) == pairKey &&
		m.Seq > seq {
		seq = m.Seq
	}
	return seq
}

func cloneTimePtr(t *time.Time) *time.Time {
	if t == nil {
		return nil
	}
	v := t.UTC()
	return &v
}

func cloneStoredMessage(m Message) Message {
	m.AttachmentIDs = slices.Clone(m.AttachmentIDs)
	m.MentionIdentities = slices.Clone(m.MentionIdentities)
	m.EditedAt = cloneTimePtr(m.EditedAt)
	m.DeletedAt = cloneTimePtr(m.DeletedAt)
	m.Reactions = slices.Clone(m.Reactions)
	return m
}

func messageMatchesTarget(m Message, scope Scope, channelID, identityA, identityB string) bool {
	if scope == "" {
		return true
	}
	if scope == ScopeChannel || scope == ScopeTree {
		if m.Scope != ScopeChannel && m.Scope != ScopeTree {
			return false
		}
		return channelID != "" && m.ChannelID == channelID
	}
	if scope == ScopeDirect {
		if m.Scope != ScopeDirect {
			return false
		}
		if identityA == "" || identityB == "" {
			return false
		}
		return directConversationKey(m.SenderIdentity, m.RecipientIdentity) == directConversationKey(identityA, identityB)
	}
	return false
}

// Get returns a single message by ID or ErrNotFound.
func (s *MemoryStore) Get(id string) (Message, error) {
	msgID, err := validateOptionalID("message_id", id)
	if err != nil {
		return Message{}, err
	}
	if msgID == "" {
		return Message{}, ErrNotFound
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	m, ok := s.byID[msgID]
	if !ok {
		return Message{}, ErrNotFound
	}
	return cloneStoredMessage(m), nil
}

// Update edits an existing non-deleted message's body, format, and/or mentions.
func (s *MemoryStore) Update(in UpdateInput) (Message, error) {
	msgID, err := validateOptionalID("message_id", in.ID)
	if err != nil {
		return Message{}, err
	}
	if msgID == "" {
		return Message{}, ErrNotFound
	}

	var (
		hasFormat    bool
		nextFormat   Format
		hasMentions  bool
		nextMentions []string
	)
	if in.Format != nil {
		f, err := NormalizeFormat(*in.Format)
		if err != nil {
			return Message{}, err
		}
		nextFormat = f
		hasFormat = true
	}
	if in.MentionIdentities != nil {
		mentions, err := ValidateMentionIdentities(*in.MentionIdentities)
		if err != nil {
			return Message{}, err
		}
		nextMentions = mentions
		hasMentions = true
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	existing, ok := s.byID[msgID]
	if !ok || !messageMatchesTarget(existing, in.Scope, strings.TrimSpace(in.ChannelID), strings.TrimSpace(in.IdentityA), strings.TrimSpace(in.IdentityB)) {
		return Message{}, ErrNotFound
	}
	if existing.DeletedAt != nil {
		return Message{}, ErrMessageDeleted
	}
	if existing.Scope == ScopeDirect && in.MentionAll != nil && *in.MentionAll {
		return Message{}, fmt.Errorf("%w: mention_all is not allowed on direct messages", ErrInvalidInput)
	}

	var body string
	if strings.TrimSpace(in.Body) != "" || len(existing.AttachmentIDs) == 0 {
		body, err = SanitizeAndValidateBody(in.Body)
		if err != nil {
			return Message{}, err
		}
	}

	updated := cloneStoredMessage(existing)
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

	idx := -1
	for i := range s.messages {
		if s.messages[i].ID == msgID {
			idx = i
			break
		}
	}
	if idx < 0 {
		return Message{}, ErrNotFound
	}

	prev := s.messages[idx]
	prevClient, hadClient := s.byClientID[prev.ClientMsgID]
	s.messages[idx] = updated
	s.byID[msgID] = updated
	if hadClient && prevClient.ID == msgID {
		s.byClientID[prev.ClientMsgID] = updated
	}

	if err := s.persistLocked(); err != nil {
		s.messages[idx] = prev
		s.byID[msgID] = prev
		if hadClient && prevClient.ID == msgID {
			s.byClientID[prev.ClientMsgID] = prevClient
		}
		return Message{}, err
	}
	return cloneStoredMessage(updated), nil
}

// Delete converts a message into a tombstone (keeping ID and seq) and clears
// body, mentions, and attachment references. Repeated deletes are idempotent.
func (s *MemoryStore) Delete(in DeleteInput) (DeleteResult, error) {
	msgID, err := validateOptionalID("message_id", in.ID)
	if err != nil {
		return DeleteResult{}, err
	}
	if msgID == "" {
		return DeleteResult{}, ErrNotFound
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	existing, ok := s.byID[msgID]
	if !ok || !messageMatchesTarget(existing, in.Scope, strings.TrimSpace(in.ChannelID), strings.TrimSpace(in.IdentityA), strings.TrimSpace(in.IdentityB)) {
		return DeleteResult{}, ErrNotFound
	}
	if existing.DeletedAt != nil {
		return DeleteResult{
			Message:        cloneStoredMessage(existing),
			AlreadyDeleted: true,
		}, nil
	}

	clearedAttachments := slices.Clone(existing.AttachmentIDs)
	tombstone := cloneStoredMessage(existing)
	tombstone.Body = ""
	tombstone.MentionIdentities = nil
	tombstone.MentionAll = false
	tombstone.AttachmentIDs = nil
	tombstone.EditedAt = nil
	now := s.now()
	tombstone.DeletedAt = &now

	idx := -1
	for i := range s.messages {
		if s.messages[i].ID == msgID {
			idx = i
			break
		}
	}
	if idx < 0 {
		return DeleteResult{}, ErrNotFound
	}

	prev := s.messages[idx]
	prevClient, hadClient := s.byClientID[prev.ClientMsgID]
	prevReactions, hadReactions := s.reactions[msgID]
	s.messages[idx] = tombstone
	s.byID[msgID] = tombstone
	delete(s.reactions, msgID)
	if hadClient && prevClient.ID == msgID {
		s.byClientID[prev.ClientMsgID] = tombstone
	}

	if err := s.persistLocked(); err != nil {
		s.messages[idx] = prev
		s.byID[msgID] = prev
		if hadReactions {
			s.reactions[msgID] = prevReactions
		}
		if hadClient && prevClient.ID == msgID {
			s.byClientID[prev.ClientMsgID] = prevClient
		}
		return DeleteResult{}, err
	}
	return DeleteResult{
		Message:              cloneStoredMessage(tombstone),
		ClearedAttachmentIDs: clearedAttachments,
		AlreadyDeleted:       false,
	}, nil
}

// HasAttachmentReference reports whether any non-deleted message still references attachmentID.
func (s *MemoryStore) HasAttachmentReference(attachmentID string) (bool, error) {
	target := strings.TrimSpace(attachmentID)
	if target == "" {
		return false, nil
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	for _, m := range s.messages {
		if m.DeletedAt != nil || len(m.AttachmentIDs) == 0 {
			continue
		}
		if slices.Contains(m.AttachmentIDs, target) {
			return true, nil
		}
	}
	return false, nil
}

// PruneExpired removes all channel, tree, and direct messages created strictly
// before the cutoff timestamp while preserving read-cursor sequence monotonicity
// and unread counts. On persistence failure, in-memory state is rolled back.
func (s *MemoryStore) PruneExpired(before time.Time) (int, error) {
	cutoff := before.UTC()

	s.mu.Lock()
	defer s.mu.Unlock()

	if len(s.messages) == 0 {
		return 0, nil
	}

	kept := make([]Message, 0, len(s.messages))
	prunedIDs := make([]string, 0)
	removed := 0
	for _, m := range s.messages {
		if m.CreatedAt.UTC().Before(cutoff) {
			removed++
			prunedIDs = append(prunedIDs, m.ID)
			continue
		}
		kept = append(kept, m)
	}
	if removed == 0 {
		return 0, nil
	}

	prevMessages := s.messages
	prevByID := s.byID
	prevByClientID := s.byClientID
	prevByTreeDedup := s.byTreeDedup
	prevReadCursors := make(map[string]persistedReadCursor, len(s.readCursors))
	for k, v := range s.readCursors {
		prevReadCursors[k] = v
	}
	prevDMReadCursors := make(map[string]persistedDirectReadCursor, len(s.dmReadCursors))
	for k, v := range s.dmReadCursors {
		prevDMReadCursors[k] = v
	}
	prevReactions := make(map[string]map[string]map[string]time.Time, len(prunedIDs))
	for _, id := range prunedIDs {
		if r, ok := s.reactions[id]; ok {
			prevReactions[id] = r
		}
	}

	// Preserve resolved sequence numbers for any cursor pointing to a pruned message.
	for k, rc := range s.readCursors {
		resolved := s.resolveChannelCursorSeqLocked(rc, rc.ChannelID)
		if resolved > rc.LastReadSeq {
			rc.LastReadSeq = resolved
			s.readCursors[k] = rc
		}
	}
	for k, drc := range s.dmReadCursors {
		pairKey := directConversationKey(drc.Identity, drc.PeerIdentity)
		resolved := s.resolveDirectCursorSeqLocked(drc, pairKey)
		if resolved > drc.LastReadSeq {
			drc.LastReadSeq = resolved
			s.dmReadCursors[k] = drc
		}
	}

	newByID := make(map[string]Message, len(kept))
	newByClientID := make(map[string]Message)
	newByTreeDedup := make(map[treeDedupKey][]string)
	for _, m := range kept {
		newByID[m.ID] = m
		if m.Scope == ScopeTree && m.TreeRootID != "" {
			tk := treeDedupKey{
				senderIdentity: m.SenderIdentity,
				rootChannelID:  m.TreeRootID,
				clientMsgID:    m.ClientMsgID,
			}
			newByTreeDedup[tk] = append(newByTreeDedup[tk], m.ID)
		} else {
			newByClientID[m.ClientMsgID] = m
		}
	}

	s.messages = kept
	s.byID = newByID
	s.byClientID = newByClientID
	s.byTreeDedup = newByTreeDedup
	for _, id := range prunedIDs {
		delete(s.reactions, id)
	}

	if err := s.persistLocked(); err != nil {
		s.messages = prevMessages
		s.byID = prevByID
		s.byClientID = prevByClientID
		s.byTreeDedup = prevByTreeDedup
		s.readCursors = prevReadCursors
		s.dmReadCursors = prevDMReadCursors
		for id, r := range prevReactions {
			s.reactions[id] = r
		}
		return 0, err
	}

	return removed, nil
}

// AddReaction idempotently records identity's emoji reaction on the target message.
func (s *MemoryStore) AddReaction(in ReactionInput) (ReactionResult, error) {
	msgID, err := validateOptionalID("message_id", in.MessageID)
	if err != nil {
		return ReactionResult{}, err
	}
	if msgID == "" {
		return ReactionResult{}, ErrNotFound
	}
	identity, err := validateIdentityField("identity", in.Identity, true)
	if err != nil {
		return ReactionResult{}, err
	}
	emoji, err := ValidateReactionEmoji(in.Emoji)
	if err != nil {
		return ReactionResult{}, err
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	existing, ok := s.byID[msgID]
	if !ok || !messageMatchesTarget(existing, in.Scope, strings.TrimSpace(in.ChannelID), strings.TrimSpace(in.IdentityA), strings.TrimSpace(in.IdentityB)) {
		return ReactionResult{}, ErrNotFound
	}
	if existing.DeletedAt != nil {
		return ReactionResult{}, ErrNotFound
	}

	byEmoji := s.reactions[msgID]
	if byEmoji != nil {
		if byUser := byEmoji[emoji]; byUser != nil {
			if _, already := byUser[identity]; already {
				return ReactionResult{
					Message: cloneStoredMessage(existing),
					Emoji:   emoji,
					Count:   len(byUser),
					Changed: false,
				}, nil
			}
		} else if len(byEmoji) >= MaxDistinctReactionsPerMessage {
			return ReactionResult{}, fmt.Errorf("%w: limit is %d distinct emoji", ErrReactionLimitExceeded, MaxDistinctReactionsPerMessage)
		}
	}

	if byEmoji == nil {
		byEmoji = make(map[string]map[string]time.Time)
		s.reactions[msgID] = byEmoji
	}
	byUser := byEmoji[emoji]
	createdEmojiMap := false
	if byUser == nil {
		byUser = make(map[string]time.Time)
		byEmoji[emoji] = byUser
		createdEmojiMap = true
	}
	byUser[identity] = s.now()

	if err := s.persistLocked(); err != nil {
		delete(byUser, identity)
		if createdEmojiMap && len(byUser) == 0 {
			delete(byEmoji, emoji)
			if len(byEmoji) == 0 {
				delete(s.reactions, msgID)
			}
		}
		return ReactionResult{}, err
	}
	return ReactionResult{
		Message: cloneStoredMessage(existing),
		Emoji:   emoji,
		Count:   len(byUser),
		Changed: true,
	}, nil
}

// RemoveReaction idempotently removes identity's emoji reaction on the target message.
func (s *MemoryStore) RemoveReaction(in ReactionInput) (ReactionResult, error) {
	msgID, err := validateOptionalID("message_id", in.MessageID)
	if err != nil {
		return ReactionResult{}, err
	}
	if msgID == "" {
		return ReactionResult{}, ErrNotFound
	}
	identity, err := validateIdentityField("identity", in.Identity, true)
	if err != nil {
		return ReactionResult{}, err
	}
	emoji, err := ValidateReactionEmoji(in.Emoji)
	if err != nil {
		return ReactionResult{}, err
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	existing, ok := s.byID[msgID]
	if !ok || !messageMatchesTarget(existing, in.Scope, strings.TrimSpace(in.ChannelID), strings.TrimSpace(in.IdentityA), strings.TrimSpace(in.IdentityB)) {
		return ReactionResult{}, ErrNotFound
	}
	if existing.DeletedAt != nil {
		return ReactionResult{}, ErrNotFound
	}

	byEmoji := s.reactions[msgID]
	if byEmoji == nil {
		return ReactionResult{
			Message: cloneStoredMessage(existing),
			Emoji:   emoji,
			Count:   0,
			Changed: false,
		}, nil
	}
	byUser := byEmoji[emoji]
	if byUser == nil {
		return ReactionResult{
			Message: cloneStoredMessage(existing),
			Emoji:   emoji,
			Count:   0,
			Changed: false,
		}, nil
	}
	prevCreated, exists := byUser[identity]
	if !exists {
		return ReactionResult{
			Message: cloneStoredMessage(existing),
			Emoji:   emoji,
			Count:   len(byUser),
			Changed: false,
		}, nil
	}

	delete(byUser, identity)
	remaining := len(byUser)
	if remaining == 0 {
		delete(byEmoji, emoji)
		if len(byEmoji) == 0 {
			delete(s.reactions, msgID)
		}
	}

	if err := s.persistLocked(); err != nil {
		if s.reactions[msgID] == nil {
			s.reactions[msgID] = byEmoji
		}
		if byEmoji[emoji] == nil {
			byEmoji[emoji] = byUser
		}
		byUser[identity] = prevCreated
		return ReactionResult{}, err
	}
	return ReactionResult{
		Message: cloneStoredMessage(existing),
		Emoji:   emoji,
		Count:   remaining,
		Changed: true,
	}, nil
}

// GetReactionsBatch returns aggregated reaction summaries keyed by message ID,
// sorted deterministically by first-added timestamp ASC then emoji ASC.
func (s *MemoryStore) GetReactionsBatch(messageIDs []string, viewerIdentity string) (map[string][]ReactionSummary, error) {
	out := make(map[string][]ReactionSummary)
	if len(messageIDs) == 0 {
		return out, nil
	}
	viewer := strings.TrimSpace(viewerIdentity)

	s.mu.RLock()
	defer s.mu.RUnlock()

	type aggItem struct {
		emoji      string
		count      int
		reacted    bool
		firstAdded time.Time
	}

	seen := make(map[string]struct{}, len(messageIDs))
	for _, rawID := range messageIDs {
		msgID := strings.TrimSpace(rawID)
		if msgID == "" {
			continue
		}
		if _, dup := seen[msgID]; dup {
			continue
		}
		seen[msgID] = struct{}{}
		byEmoji := s.reactions[msgID]
		if len(byEmoji) == 0 {
			continue
		}
		items := make([]aggItem, 0, len(byEmoji))
		for emoji, byUser := range byEmoji {
			if len(byUser) == 0 {
				continue
			}
			var (
				first   time.Time
				reacted bool
			)
			for id, ts := range byUser {
				if first.IsZero() || ts.Before(first) {
					first = ts
				}
				if viewer != "" && id == viewer {
					reacted = true
				}
			}
			items = append(items, aggItem{
				emoji:      emoji,
				count:      len(byUser),
				reacted:    reacted,
				firstAdded: first,
			})
		}
		sort.Slice(items, func(i, j int) bool {
			ti, tj := items[i].firstAdded.UTC(), items[j].firstAdded.UTC()
			if !ti.Equal(tj) {
				return ti.Before(tj)
			}
			return items[i].emoji < items[j].emoji
		})
		summaries := make([]ReactionSummary, len(items))
		for i, item := range items {
			summaries[i] = ReactionSummary{
				Emoji:       item.emoji,
				Count:       item.count,
				ReactedByMe: item.reacted,
			}
		}
		if len(summaries) > 0 {
			out[msgID] = summaries
		}
	}
	return out, nil
}

func (s *MemoryStore) countDirectUnreadLocked(identity, peerIdentity string, afterSeq uint64) int {
	unread := 0
	for i := len(s.messages) - 1; i >= 0; i-- {
		m := s.messages[i]
		if m.Seq <= afterSeq {
			break
		}
		if m.Scope == ScopeDirect && m.SenderIdentity == peerIdentity && m.RecipientIdentity == identity {
			unread++
		}
	}
	return unread
}

func (s *MemoryStore) countUnreadLocked(channelID string, afterSeq uint64) int {
	unread := 0
	for i := len(s.messages) - 1; i >= 0; i-- {
		m := s.messages[i]
		if m.Seq <= afterSeq {
			break
		}
		if (m.Scope == ScopeChannel || m.Scope == ScopeTree) && m.ChannelID == channelID {
			unread++
		}
	}
	return unread
}
