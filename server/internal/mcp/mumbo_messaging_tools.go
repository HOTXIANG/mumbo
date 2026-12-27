package mcp

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/message"
	"github.com/mumbo-org/mumbo/server/internal/policy"
)

func validateMCPIdentity(raw, field string) (string, error) {
	id := strings.TrimSpace(raw)
	if id == "" || utf8.RuneCountInString(id) > maxIdentityLength {
		return "", errors.New(field + " is required and must be at most 128 characters")
	}
	return id, nil
}

func collectSubtreeChannelIDs(all []channel.Channel, rootID string) []string {
	children := make(map[string][]channel.Channel)
	for _, ch := range all {
		if ch.ParentID != nil && *ch.ParentID != "" {
			children[*ch.ParentID] = append(children[*ch.ParentID], ch)
		}
	}
	var ids []string
	visited := make(map[string]struct{})
	var walk func(id string)
	walk = func(id string) {
		if _, seen := visited[id]; seen {
			return
		}
		visited[id] = struct{}{}
		ids = append(ids, id)
		for _, child := range children[id] {
			walk(child.ID)
		}
	}
	walk(rootID)
	return ids
}

func directPeerReceipt(peerCur message.DirectReadCursor) *message.PeerReadReceipt {
	if peerCur.LastReadMessageID == "" {
		return nil
	}
	return &message.PeerReadReceipt{
		Identity:          peerCur.Identity,
		LastReadMessageID: peerCur.LastReadMessageID,
		LastReadSeq:       peerCur.LastReadSeq,
		UpdatedAt:         peerCur.UpdatedAt,
	}
}

func registerMumboMessagingTools(
	srv *Server,
	cfg config.Config,
	store *channel.Store,
	eventLog *events.Log,
	mcpPresence *events.PresenceStore,
) {
	// 1. broadcast_tree_message
	srv.RegisterTool(Tool{
		Name:        "broadcast_tree_message",
		Description: "Broadcast a validated, sanitized message to a channel and all of its descendants with client_msg_id UUID idempotency.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"channel_id", "client_msg_id", "sender_identity", "body"},
			"properties": map[string]any{
				"channel_id":          map[string]any{"type": "string", "minLength": 1},
				"client_msg_id":       map[string]any{"type": "string", "minLength": 36, "maxLength": 36},
				"sender_identity":     map[string]any{"type": "string", "minLength": 1, "maxLength": maxIdentityLength},
				"sender_display_name": map[string]any{"type": "string", "maxLength": maxDisplayNameLen},
				"body":                map[string]any{"type": "string", "minLength": 1, "maxLength": message.MaxBodyBytes},
				"format":              map[string]any{"type": "string", "enum": []string{"plain", "markdown"}, "default": "plain"},
				"reply_to_id":         map[string]any{"type": "string", "maxLength": message.MaxReplyToIDLength},
				"mention_identities":  map[string]any{"type": "array", "maxItems": message.MaxMentionsPerMessage, "items": map[string]any{"type": "string"}},
				"mention_all":         map[string]any{"type": "boolean"},
			},
		},
	}, func(_ context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			ChannelID         string         `json:"channel_id"`
			ClientMsgID       string         `json:"client_msg_id"`
			SenderIdentity    string         `json:"sender_identity"`
			SenderDisplayName string         `json:"sender_display_name"`
			Body              string         `json:"body"`
			Format            message.Format `json:"format"`
			ReplyToID         string         `json:"reply_to_id"`
			MentionIdentities []string       `json:"mention_identities"`
			MentionAll        bool           `json:"mention_all"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		rootID := strings.TrimSpace(in.ChannelID)
		if _, err := store.Get(rootID); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		sender, err := validateMCPIdentity(in.SenderIdentity, "sender_identity")
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		targets := collectSubtreeChannelIDs(store.List(), rootID)
		if len(targets) > message.MaxTreeBroadcastChannels {
			return ToolErrorResult("tree_too_large: target channel subtree exceeds broadcast limit"), nil
		}
		deps := srv.dependencies()
		if deps.Messages == nil {
			return ToolErrorResult("message store is not configured"), nil
		}
		msgs, dup, err := deps.Messages.CreateTreeBroadcast(message.TreeBroadcastInput{
			ClientMsgID:       in.ClientMsgID,
			RootChannelID:     rootID,
			TargetChannelIDs:  targets,
			SenderIdentity:    sender,
			SenderDisplayName: in.SenderDisplayName,
			Body:              in.Body,
			Format:            in.Format,
			ReplyToID:         in.ReplyToID,
			MentionIdentities: in.MentionIdentities,
			MentionAll:        in.MentionAll,
		})
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		if !dup {
			if deps.OnMessageCreated != nil {
				for _, m := range msgs {
					deps.OnMessageCreated(m)
				}
			}
			// Never log message body text in diagnostic event logs.
			formatStr := string(in.Format)
			if len(msgs) > 0 {
				formatStr = string(msgs[0].Format)
			}
			eventLog.Record("message_created", rootID, map[string]any{
				"root_channel_id": rootID,
				"scope":           string(message.ScopeTree),
				"channel_count":   len(msgs),
				"sender_identity": sender,
				"format":          formatStr,
				"source":          "mcp",
			})
		}
		return ToolJSONResult(map[string]any{
			"root_channel_id": rootID,
			"channel_ids":     targets,
			"messages":        msgs,
			"count":           len(msgs),
			"deduplicated":    dup,
		})
	})

	// 2. get_channel_read_cursor
	srv.RegisterTool(Tool{
		Name:        "get_channel_read_cursor",
		Description: "Get a participant's persisted read cursor and unread count for a public channel.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"channel_id", "identity"},
			"properties": map[string]any{
				"channel_id": map[string]any{"type": "string", "minLength": 1},
				"identity":   map[string]any{"type": "string", "minLength": 1, "maxLength": maxIdentityLength},
			},
		},
	}, func(_ context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			ChannelID string `json:"channel_id"`
			Identity  string `json:"identity"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		cid := strings.TrimSpace(in.ChannelID)
		if _, err := store.Get(cid); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		identity, err := validateMCPIdentity(in.Identity, "identity")
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.Messages == nil {
			return ToolErrorResult("message store is not configured"), nil
		}
		cur, err := deps.Messages.GetReadCursor(identity, cid)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		return ToolJSONResult(cur)
	})

	// 3. set_channel_read_cursor
	srv.RegisterTool(Tool{
		Name:        "set_channel_read_cursor",
		Description: "Persist a participant's monotonic read cursor for a public channel and broadcast read_cursor_updated when it advances.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"channel_id", "identity", "last_read_message_id"},
			"properties": map[string]any{
				"channel_id":           map[string]any{"type": "string", "minLength": 1},
				"identity":             map[string]any{"type": "string", "minLength": 1, "maxLength": maxIdentityLength},
				"last_read_message_id": map[string]any{"type": "string", "minLength": 1},
			},
		},
	}, func(_ context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			ChannelID         string `json:"channel_id"`
			Identity          string `json:"identity"`
			LastReadMessageID string `json:"last_read_message_id"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		cid := strings.TrimSpace(in.ChannelID)
		if _, err := store.Get(cid); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		identity, err := validateMCPIdentity(in.Identity, "identity")
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		lastReadID := strings.TrimSpace(in.LastReadMessageID)
		if lastReadID == "" {
			return ToolErrorResult("last_read_message_id is required"), nil
		}
		deps := srv.dependencies()
		if deps.Messages == nil {
			return ToolErrorResult("message store is not configured"), nil
		}
		prev, prevErr := deps.Messages.GetReadCursor(identity, cid)
		cur, err := deps.Messages.SetReadCursor(identity, cid, lastReadID)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		if (prevErr != nil || prev.LastReadMessageID == "" || cur.LastReadSeq > prev.LastReadSeq) && deps.OnReadCursorUpdated != nil {
			deps.OnReadCursorUpdated(cid, identity, cur.LastReadMessageID)
		}
		return ToolJSONResult(cur)
	})

	// 4. list_channel_read_cursors
	srv.RegisterTool(Tool{
		Name:        "list_channel_read_cursors",
		Description: "List all persisted participant read cursors for a public channel sorted by updated_at DESC, identity ASC.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"channel_id"},
			"properties": map[string]any{
				"channel_id": map[string]any{"type": "string", "minLength": 1},
			},
		},
	}, func(_ context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			ChannelID string `json:"channel_id"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		cid := strings.TrimSpace(in.ChannelID)
		if _, err := store.Get(cid); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.Messages == nil {
			return ToolErrorResult("message store is not configured"), nil
		}
		cursors, err := deps.Messages.ListChannelReadCursors(cid)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		if cursors == nil {
			cursors = []message.ReadCursor{}
		}
		return ToolJSONResult(map[string]any{
			"channel_id":    cid,
			"read_cursors":  cursors,
			"total_readers": len(cursors),
		})
	})

	// 5. set_channel_typing
	srv.RegisterTool(Tool{
		Name:        "set_channel_typing",
		Description: "Set or clear an ephemeral typing indicator for a participant in a public channel.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"channel_id", "identity"},
			"properties": map[string]any{
				"channel_id": map[string]any{"type": "string", "minLength": 1},
				"identity":   map[string]any{"type": "string", "minLength": 1, "maxLength": maxIdentityLength},
				"is_typing":  map[string]any{"type": "boolean", "default": true},
			},
		},
	}, func(_ context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			ChannelID string `json:"channel_id"`
			Identity  string `json:"identity"`
			IsTyping  *bool  `json:"is_typing"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		cid := strings.TrimSpace(in.ChannelID)
		if _, err := store.Get(cid); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		identity, err := validateMCPIdentity(in.Identity, "identity")
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		isTyping := true
		if in.IsTyping != nil {
			isTyping = *in.IsTyping
		}
		deps := srv.dependencies()
		if deps.SetChannelTyping == nil {
			return ToolErrorResult("typing indicator handler is not configured"), nil
		}
		expiresAt, changed, err := deps.SetChannelTyping(cid, identity, isTyping)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		out := map[string]any{
			"scope":      "channel",
			"channel_id": cid,
			"identity":   identity,
			"is_typing":  isTyping,
			"changed":    changed,
		}
		if expiresAt != nil {
			out["expires_at"] = expiresAt.UTC()
		}
		return ToolJSONResult(out)
	})

	// 6. get_public_status
	srv.RegisterTool(Tool{
		Name:        "get_public_status",
		Description: "Return sanitized public status probe metadata equivalent to GET /api/v1/status.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"properties":           map[string]any{},
		},
	}, func(ctx context.Context, _ json.RawMessage) (CallToolResult, error) {
		deps := srv.dependencies()
		status := "ok"
		channelCount := 0
		if store == nil {
			status = "degraded"
		} else {
			channelCount = store.Count()
		}
		activeUsers := 0
		if deps.PresenceTracker != nil {
			for _, p := range deps.PresenceTracker.ListParticipants() {
				if !livekit.IsLoopbackRoom(p.RoomName) {
					activeUsers++
				}
			}
		} else if mcpPresence != nil {
			for _, room := range filterNonLoopbackRooms(mcpPresence.Snapshot()) {
				activeUsers += len(room.Participants)
			}
		}
		allowAnonymous := deps.AllowAnonymous
		if deps.Policy != nil {
			state, err := deps.Policy.GetAllowlist(ctx)
			if err != nil {
				status = "degraded"
			} else if state.Mode == policy.AllowlistModeEnforce {
				allowAnonymous = false
			}
		}
		authMode := strings.TrimSpace(deps.AuthMode)
		if authMode == "" {
			authMode = string(cfg.EffectiveAuthMode())
		}
		return ToolJSONResult(map[string]any{
			"status":                  status,
			"version":                 cfg.ServerVersion,
			"channel_count":           channelCount,
			"active_users":            activeUsers,
			"allow_anonymous":         allowAnonymous,
			"server_loopback_enabled": cfg.ServerLoopbackEnabled,
			"auth_mode":               authMode,
			"server_time":             time.Now().UTC().Format(time.RFC3339),
		})
	})
}

func registerMumboDirectMessageTools(srv *Server, _ *events.Log) {
	// Strictly private DM tools: NEVER log message bodies, search queries, or
	// private DM payloads to eventLog, auditStore, or tool error messages.

	// 1. list_direct_conversations
	srv.RegisterTool(Tool{
		Name:        "list_direct_conversations",
		Description: "Admin-only: list direct-message conversation summaries for an identity sorted by recency.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"identity"},
			"properties": map[string]any{
				"identity": map[string]any{"type": "string", "minLength": 1, "maxLength": maxIdentityLength},
				"limit":    map[string]any{"type": "integer", "minimum": 1, "maximum": message.MaxListLimit, "default": message.DefaultListLimit},
			},
		},
	}, func(_ context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			Identity string `json:"identity"`
			Limit    int    `json:"limit"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		identity, err := validateMCPIdentity(in.Identity, "identity")
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		limit := in.Limit
		if limit == 0 {
			limit = message.DefaultListLimit
		}
		if limit < 1 || limit > message.MaxListLimit {
			return ToolErrorResult("limit must be an integer between 1 and 100"), nil
		}
		deps := srv.dependencies()
		if deps.Messages == nil {
			return ToolErrorResult("message store is not configured"), nil
		}
		convs, err := deps.Messages.ListDirectConversations(identity, limit)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		if convs == nil {
			convs = []message.DirectConversation{}
		}
		return ToolJSONResult(map[string]any{
			"identity":      identity,
			"conversations": convs,
			"count":         len(convs),
		})
	})

	// 2. list_direct_messages
	srv.RegisterTool(Tool{
		Name:        "list_direct_messages",
		Description: "Admin-only: list paginated direct-message history between two identities (newest-first).",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"identity_a", "identity_b"},
			"properties": map[string]any{
				"identity_a": map[string]any{"type": "string", "minLength": 1, "maxLength": maxIdentityLength},
				"identity_b": map[string]any{"type": "string", "minLength": 1, "maxLength": maxIdentityLength},
				"before":     map[string]any{"type": "string"},
				"limit":      map[string]any{"type": "integer", "minimum": 1, "maximum": message.MaxListLimit, "default": message.DefaultListLimit},
			},
		},
	}, func(_ context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			IdentityA string `json:"identity_a"`
			IdentityB string `json:"identity_b"`
			Before    string `json:"before"`
			Limit     int    `json:"limit"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		idA, err := validateMCPIdentity(in.IdentityA, "identity_a")
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		idB, err := validateMCPIdentity(in.IdentityB, "identity_b")
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.Messages == nil {
			return ToolErrorResult("message store is not configured"), nil
		}
		res, err := deps.Messages.ListDirectMessages(idA, idB, message.ListOptions{
			Before: in.Before,
			Limit:  in.Limit,
		})
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		return ToolJSONResult(res)
	})

	// 3. search_direct_messages
	srv.RegisterTool(Tool{
		Name:        "search_direct_messages",
		Description: "Admin-only: search non-deleted direct messages between two identities using literal substring matching (newest-first). Never logs query text.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"identity_a", "identity_b", "q"},
			"properties": map[string]any{
				"identity_a": map[string]any{"type": "string", "minLength": 1, "maxLength": maxIdentityLength},
				"identity_b": map[string]any{"type": "string", "minLength": 1, "maxLength": maxIdentityLength},
				"q":          map[string]any{"type": "string", "minLength": 1, "maxLength": message.MaxSearchQueryRunes},
				"from":       map[string]any{"type": "string", "maxLength": message.MaxIdentityLength},
				"has":        map[string]any{"type": "string", "enum": []string{"image"}},
				"before":     map[string]any{"type": "string"},
				"limit":      map[string]any{"type": "integer", "minimum": 1, "maximum": message.MaxListLimit, "default": message.DefaultListLimit},
			},
		},
	}, func(_ context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			IdentityA string `json:"identity_a"`
			IdentityB string `json:"identity_b"`
			Q         string `json:"q"`
			From      string `json:"from"`
			Has       string `json:"has"`
			Before    string `json:"before"`
			Limit     int    `json:"limit"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		idA, err := validateMCPIdentity(in.IdentityA, "identity_a")
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		idB, err := validateMCPIdentity(in.IdentityB, "identity_b")
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		from := strings.TrimSpace(in.From)
		if from != "" && from != idA && from != idB {
			return ToolErrorResult("from must match either identity_a or identity_b"), nil
		}
		deps := srv.dependencies()
		if deps.Messages == nil {
			return ToolErrorResult("message store is not configured"), nil
		}
		res, err := deps.Messages.SearchDirectMessages(idA, idB, message.SearchOptions{
			Query:  in.Q,
			From:   from,
			Has:    in.Has,
			Before: in.Before,
			Limit:  in.Limit,
		})
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		return ToolJSONResult(res)
	})

	// 4. send_direct_message
	srv.RegisterTool(Tool{
		Name:        "send_direct_message",
		Description: "Admin-only: send a validated, sanitized 1:1 direct message with client_msg_id UUID idempotency. Never logs message body.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"client_msg_id", "sender_identity", "recipient_identity", "body"},
			"properties": map[string]any{
				"client_msg_id":       map[string]any{"type": "string", "minLength": 36, "maxLength": 36},
				"sender_identity":     map[string]any{"type": "string", "minLength": 1, "maxLength": maxIdentityLength},
				"sender_display_name": map[string]any{"type": "string", "maxLength": maxDisplayNameLen},
				"recipient_identity":  map[string]any{"type": "string", "minLength": 1, "maxLength": maxIdentityLength},
				"body":                map[string]any{"type": "string", "minLength": 1, "maxLength": message.MaxBodyBytes},
				"format":              map[string]any{"type": "string", "enum": []string{"plain", "markdown"}, "default": "plain"},
				"reply_to_id":         map[string]any{"type": "string", "maxLength": message.MaxReplyToIDLength},
			},
		},
	}, func(_ context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			ClientMsgID       string         `json:"client_msg_id"`
			SenderIdentity    string         `json:"sender_identity"`
			SenderDisplayName string         `json:"sender_display_name"`
			RecipientIdentity string         `json:"recipient_identity"`
			Body              string         `json:"body"`
			Format            message.Format `json:"format"`
			ReplyToID         string         `json:"reply_to_id"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		sender, err := validateMCPIdentity(in.SenderIdentity, "sender_identity")
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		recipient, err := validateMCPIdentity(in.RecipientIdentity, "recipient_identity")
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.Messages == nil {
			return ToolErrorResult("message store is not configured"), nil
		}
		msg, dup, err := deps.Messages.Create(message.CreateInput{
			ClientMsgID:       in.ClientMsgID,
			Scope:             message.ScopeDirect,
			SenderIdentity:    sender,
			SenderDisplayName: in.SenderDisplayName,
			RecipientIdentity: recipient,
			Body:              in.Body,
			Format:            in.Format,
			ReplyToID:         in.ReplyToID,
		})
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		if !dup && deps.OnDirectMessageCreated != nil {
			deps.OnDirectMessageCreated(msg)
		}
		return ToolJSONResult(map[string]any{
			"message":      msg,
			"deduplicated": dup,
		})
	})

	// 5. update_direct_message
	srv.RegisterTool(Tool{
		Name:        "update_direct_message",
		Description: "Admin-only: edit a 1:1 direct message's body or format without changing seq or unread counts. Never logs message body.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"identity_a", "identity_b", "message_id", "body"},
			"properties": map[string]any{
				"identity_a": map[string]any{"type": "string", "minLength": 1, "maxLength": maxIdentityLength},
				"identity_b": map[string]any{"type": "string", "minLength": 1, "maxLength": maxIdentityLength},
				"message_id": map[string]any{"type": "string", "minLength": 1},
				"body":       map[string]any{"type": "string", "maxLength": message.MaxBodyBytes},
				"format":     map[string]any{"type": "string", "enum": []string{"plain", "markdown"}},
			},
		},
	}, func(_ context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			IdentityA string          `json:"identity_a"`
			IdentityB string          `json:"identity_b"`
			MessageID string          `json:"message_id"`
			Body      string          `json:"body"`
			Format    *message.Format `json:"format"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		idA, err := validateMCPIdentity(in.IdentityA, "identity_a")
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		idB, err := validateMCPIdentity(in.IdentityB, "identity_b")
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		mid := strings.TrimSpace(in.MessageID)
		if mid == "" {
			return ToolErrorResult("message_id is required"), nil
		}
		deps := srv.dependencies()
		if deps.Messages == nil {
			return ToolErrorResult("message store is not configured"), nil
		}
		msg, err := deps.Messages.Update(message.UpdateInput{
			ID:        mid,
			Scope:     message.ScopeDirect,
			IdentityA: idA,
			IdentityB: idB,
			Body:      in.Body,
			Format:    in.Format,
		})
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		if deps.OnDirectMessageUpdated != nil {
			deps.OnDirectMessageUpdated(msg)
		}
		return ToolJSONResult(map[string]any{
			"message":      msg,
			"deduplicated": false,
		})
	})

	// 6. delete_direct_message
	srv.RegisterTool(Tool{
		Name:        "delete_direct_message",
		Description: "Admin-only: delete a 1:1 direct message by leaving a tombstone and scrubbing body, mentions, and attachment references.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"identity_a", "identity_b", "message_id"},
			"properties": map[string]any{
				"identity_a": map[string]any{"type": "string", "minLength": 1, "maxLength": maxIdentityLength},
				"identity_b": map[string]any{"type": "string", "minLength": 1, "maxLength": maxIdentityLength},
				"message_id": map[string]any{"type": "string", "minLength": 1},
			},
		},
	}, func(_ context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			IdentityA string `json:"identity_a"`
			IdentityB string `json:"identity_b"`
			MessageID string `json:"message_id"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		idA, err := validateMCPIdentity(in.IdentityA, "identity_a")
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		idB, err := validateMCPIdentity(in.IdentityB, "identity_b")
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		mid := strings.TrimSpace(in.MessageID)
		if mid == "" {
			return ToolErrorResult("message_id is required"), nil
		}
		deps := srv.dependencies()
		if deps.Messages == nil {
			return ToolErrorResult("message store is not configured"), nil
		}
		res, err := deps.Messages.Delete(message.DeleteInput{
			ID:        mid,
			Scope:     message.ScopeDirect,
			IdentityA: idA,
			IdentityB: idB,
		})
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		if !res.AlreadyDeleted && deps.OnDirectMessageDeleted != nil {
			deps.OnDirectMessageDeleted(res.Message)
		}
		return ToolJSONResult(map[string]any{
			"message":         res.Message,
			"deleted":         true,
			"already_deleted": res.AlreadyDeleted,
		})
	})

	// 7. add_direct_reaction
	srv.RegisterTool(Tool{
		Name:        "add_direct_reaction",
		Description: "Admin-only: add a single Unicode emoji reaction to a 1:1 direct message (max 20 distinct emoji per message).",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"identity_a", "identity_b", "message_id", "identity", "emoji"},
			"properties": map[string]any{
				"identity_a": map[string]any{"type": "string", "minLength": 1, "maxLength": maxIdentityLength},
				"identity_b": map[string]any{"type": "string", "minLength": 1, "maxLength": maxIdentityLength},
				"message_id": map[string]any{"type": "string", "minLength": 1},
				"identity":   map[string]any{"type": "string", "minLength": 1, "maxLength": maxIdentityLength},
				"emoji":      map[string]any{"type": "string", "minLength": 1, "maxLength": message.MaxReactionEmojiBytes},
			},
		},
	}, func(_ context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			IdentityA string `json:"identity_a"`
			IdentityB string `json:"identity_b"`
			MessageID string `json:"message_id"`
			Identity  string `json:"identity"`
			Emoji     string `json:"emoji"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		idA, err := validateMCPIdentity(in.IdentityA, "identity_a")
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		idB, err := validateMCPIdentity(in.IdentityB, "identity_b")
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		actor, err := validateMCPIdentity(in.Identity, "identity")
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		if actor != idA && actor != idB {
			return ToolErrorResult("identity must match either identity_a or identity_b"), nil
		}
		mid := strings.TrimSpace(in.MessageID)
		if mid == "" {
			return ToolErrorResult("message_id is required"), nil
		}
		deps := srv.dependencies()
		if deps.Messages == nil {
			return ToolErrorResult("message store is not configured"), nil
		}
		res, err := deps.Messages.AddReaction(message.ReactionInput{
			MessageID: mid,
			Scope:     message.ScopeDirect,
			IdentityA: idA,
			IdentityB: idB,
			Identity:  actor,
			Emoji:     in.Emoji,
		})
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		if res.Changed && deps.OnDirectReactionsUpdated != nil {
			deps.OnDirectReactionsUpdated(res.Message, res.Emoji, res.Count, actor, "added")
		}
		return ToolJSONResult(map[string]any{
			"message_id": res.Message.ID,
			"scope":      "direct",
			"emoji":      res.Emoji,
			"count":      res.Count,
			"action":     "added",
			"changed":    res.Changed,
		})
	})

	// 8. remove_direct_reaction
	srv.RegisterTool(Tool{
		Name:        "remove_direct_reaction",
		Description: "Admin-only: remove a user's emoji reaction from a 1:1 direct message.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"identity_a", "identity_b", "message_id", "identity", "emoji"},
			"properties": map[string]any{
				"identity_a": map[string]any{"type": "string", "minLength": 1, "maxLength": maxIdentityLength},
				"identity_b": map[string]any{"type": "string", "minLength": 1, "maxLength": maxIdentityLength},
				"message_id": map[string]any{"type": "string", "minLength": 1},
				"identity":   map[string]any{"type": "string", "minLength": 1, "maxLength": maxIdentityLength},
				"emoji":      map[string]any{"type": "string", "minLength": 1, "maxLength": message.MaxReactionEmojiBytes},
			},
		},
	}, func(_ context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			IdentityA string `json:"identity_a"`
			IdentityB string `json:"identity_b"`
			MessageID string `json:"message_id"`
			Identity  string `json:"identity"`
			Emoji     string `json:"emoji"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		idA, err := validateMCPIdentity(in.IdentityA, "identity_a")
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		idB, err := validateMCPIdentity(in.IdentityB, "identity_b")
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		actor, err := validateMCPIdentity(in.Identity, "identity")
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		if actor != idA && actor != idB {
			return ToolErrorResult("identity must match either identity_a or identity_b"), nil
		}
		mid := strings.TrimSpace(in.MessageID)
		if mid == "" {
			return ToolErrorResult("message_id is required"), nil
		}
		deps := srv.dependencies()
		if deps.Messages == nil {
			return ToolErrorResult("message store is not configured"), nil
		}
		res, err := deps.Messages.RemoveReaction(message.ReactionInput{
			MessageID: mid,
			Scope:     message.ScopeDirect,
			IdentityA: idA,
			IdentityB: idB,
			Identity:  actor,
			Emoji:     in.Emoji,
		})
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		if res.Changed && deps.OnDirectReactionsUpdated != nil {
			deps.OnDirectReactionsUpdated(res.Message, res.Emoji, res.Count, actor, "removed")
		}
		return ToolJSONResult(map[string]any{
			"message_id": res.Message.ID,
			"scope":      "direct",
			"emoji":      res.Emoji,
			"count":      res.Count,
			"action":     "removed",
			"changed":    res.Changed,
		})
	})

	// 9. get_direct_read_cursor
	srv.RegisterTool(Tool{
		Name:        "get_direct_read_cursor",
		Description: "Admin-only: get a participant's DM read cursor, incoming unread count, and peer read receipt.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"identity", "peer_identity"},
			"properties": map[string]any{
				"identity":      map[string]any{"type": "string", "minLength": 1, "maxLength": maxIdentityLength},
				"peer_identity": map[string]any{"type": "string", "minLength": 1, "maxLength": maxIdentityLength},
			},
		},
	}, func(_ context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			Identity     string `json:"identity"`
			PeerIdentity string `json:"peer_identity"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		identity, err := validateMCPIdentity(in.Identity, "identity")
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		peer, err := validateMCPIdentity(in.PeerIdentity, "peer_identity")
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.Messages == nil {
			return ToolErrorResult("message store is not configured"), nil
		}
		selfCur, err := deps.Messages.GetDirectReadCursor(identity, peer)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		peerCur, err := deps.Messages.GetDirectReadCursor(peer, identity)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		return ToolJSONResult(map[string]any{
			"peer_identity": peer,
			"self_cursor":   selfCur,
			"peer_cursor":   directPeerReceipt(peerCur),
		})
	})

	// 10. set_direct_read_cursor
	srv.RegisterTool(Tool{
		Name:        "set_direct_read_cursor",
		Description: "Admin-only: persist a participant's monotonic DM read cursor and return updated cursor and peer read receipt.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"identity", "peer_identity", "last_read_message_id"},
			"properties": map[string]any{
				"identity":             map[string]any{"type": "string", "minLength": 1, "maxLength": maxIdentityLength},
				"peer_identity":        map[string]any{"type": "string", "minLength": 1, "maxLength": maxIdentityLength},
				"last_read_message_id": map[string]any{"type": "string", "minLength": 1},
			},
		},
	}, func(_ context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			Identity          string `json:"identity"`
			PeerIdentity      string `json:"peer_identity"`
			LastReadMessageID string `json:"last_read_message_id"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		identity, err := validateMCPIdentity(in.Identity, "identity")
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		peer, err := validateMCPIdentity(in.PeerIdentity, "peer_identity")
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		lastReadID := strings.TrimSpace(in.LastReadMessageID)
		if lastReadID == "" {
			return ToolErrorResult("last_read_message_id is required"), nil
		}
		deps := srv.dependencies()
		if deps.Messages == nil {
			return ToolErrorResult("message store is not configured"), nil
		}
		selfCur, advanced, err := deps.Messages.SetDirectReadCursor(identity, peer, lastReadID)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		peerCur, err := deps.Messages.GetDirectReadCursor(peer, identity)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		return ToolJSONResult(map[string]any{
			"peer_identity": peer,
			"self_cursor":   selfCur,
			"peer_cursor":   directPeerReceipt(peerCur),
			"advanced":      advanced,
		})
	})

	// 11. set_direct_typing
	srv.RegisterTool(Tool{
		Name:        "set_direct_typing",
		Description: "Admin-only: set or clear an ephemeral 1:1 DM typing indicator between two participants.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"sender_identity", "peer_identity"},
			"properties": map[string]any{
				"sender_identity": map[string]any{"type": "string", "minLength": 1, "maxLength": maxIdentityLength},
				"peer_identity":   map[string]any{"type": "string", "minLength": 1, "maxLength": maxIdentityLength},
				"is_typing":       map[string]any{"type": "boolean", "default": true},
			},
		},
	}, func(_ context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			SenderIdentity string `json:"sender_identity"`
			PeerIdentity   string `json:"peer_identity"`
			IsTyping       *bool  `json:"is_typing"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		sender, err := validateMCPIdentity(in.SenderIdentity, "sender_identity")
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		peer, err := validateMCPIdentity(in.PeerIdentity, "peer_identity")
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		if sender == peer {
			return ToolErrorResult("cannot send typing indicator to yourself"), nil
		}
		isTyping := true
		if in.IsTyping != nil {
			isTyping = *in.IsTyping
		}
		deps := srv.dependencies()
		if deps.SetDirectTyping == nil {
			return ToolErrorResult("direct typing indicator handler is not configured"), nil
		}
		expiresAt, changed, err := deps.SetDirectTyping(sender, peer, isTyping)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		out := map[string]any{
			"scope":           "direct",
			"sender_identity": sender,
			"peer_identity":   peer,
			"is_typing":       isTyping,
			"changed":         changed,
		}
		if expiresAt != nil {
			out["expires_at"] = expiresAt.UTC()
		}
		return ToolJSONResult(out)
	})
}
