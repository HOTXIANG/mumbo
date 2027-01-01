package mcp

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/netip"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/mumbo-org/mumbo/server/internal/acl"
	"github.com/mumbo-org/mumbo/server/internal/audit"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/message"
	"github.com/mumbo-org/mumbo/server/internal/policy"
)

const (
	maxIdentityLength = 128
	maxDisplayNameLen = 128
	maxMetadataLength = 2048
)

type channelTreeNode struct {
	Channel  channel.Channel   `json:"channel"`
	Children []channelTreeNode `json:"children"`
}

// NewMumboServer constructs the Mumbo control-plane MCP server wired to the
// live channel store, LiveKit token minter, diagnostic event log, and presence store.
// Secrets such as LiveKitAPISecret and MCPAuthToken are never exposed.
func NewMumboServer(
	cfg config.Config,
	store *channel.Store,
	minter livekit.TokenMinter,
	eventLog *events.Log,
	presence *events.PresenceStore,
) *Server {
	startedAt := time.Now().UTC()
	if eventLog == nil {
		eventLog = events.NewLog(events.DefaultLogCapacity)
	}
	if presence == nil {
		presence = events.NewPresenceStore()
	}

	srv := NewServer(
		"mumbo-server",
		cfg.ServerVersion,
		"Use these tools to inspect, manage, and debug the Mumbo control plane, channel tree, LiveKit join tokens, webhook-driven presence, and diagnostic events.",
	)

	srv.SetToolObserver(func(name string, isError bool) {
		eventLog.Record("mcp_tool_call", name, map[string]any{
			"tool":     name,
			"is_error": isError,
		})
	})

	serverInfoSnapshot := func() map[string]any {
		deps := srv.dependencies()
		authMode := strings.TrimSpace(deps.AuthMode)
		if authMode == "" {
			authMode = string(cfg.EffectiveAuthMode())
		}
		return map[string]any{
			"name":                    cfg.ServerName,
			"version":                 cfg.ServerVersion,
			"protocol_version":        cfg.ProtocolVersion,
			"livekit_url":             cfg.LiveKitURL,
			"root_channel_id":         channel.RootChannelID,
			"channel_count":           store.Count(),
			"active_rooms":            presence.ActiveRoomCount(),
			"server_loopback_enabled": cfg.ServerLoopbackEnabled,
			"auth_mode":               authMode,
			"uptime_seconds":          int64(time.Since(startedAt).Seconds()),
			"mcp": map[string]any{
				"protocol_version": ProtocolVersion,
				"enabled":          cfg.MCPEnabled,
				"endpoint":         cfg.MCPPath,
				"debug_tools":      cfg.MCPAllowDebugTools,
				"admin_tools":      cfg.MCPAllowAdminTools,
				"auth_required":    strings.TrimSpace(cfg.MCPAuthToken) != "",
			},
			"capabilities": audioMixCapabilitiesSnapshot(deps.AudioMixCapabilities),
		}
	}

	registerMumboTools(srv, cfg, store, minter, eventLog, presence, serverInfoSnapshot)
	registerMumboMessagingTools(srv, cfg, store, eventLog, presence)
	registerMumboIdentityTools(srv, cfg)
	registerMumboOpsTools(srv, cfg, store, minter, eventLog, presence)
	if cfg.MCPAllowAdminTools {
		registerMumboAdminTools(srv, cfg, store, minter, eventLog, presence, serverInfoSnapshot)
		registerMumboDirectMessageTools(srv, eventLog)
		registerMumboIdentityAdminTools(srv, store, eventLog)
		registerMumboOpsAdminTools(srv, cfg, store, eventLog)
		registerMumboAdminResources(srv, cfg, store, eventLog, serverInfoSnapshot)
		registerMumboIdentityAdminResources(srv)
		registerMumboOpsAdminResources(srv, cfg)
	}
	registerMumboResources(srv, cfg, store, eventLog, presence, serverInfoSnapshot)
	registerMumboPrompts(srv)
	registerMumboIdentityPrompts(srv)

	return srv
}

func registerMumboTools(
	srv *Server,
	cfg config.Config,
	store *channel.Store,
	minter livekit.TokenMinter,
	eventLog *events.Log,
	presence *events.PresenceStore,
	serverInfoSnapshot func() map[string]any,
) {
	srv.RegisterTool(Tool{
		Name:        "server_info",
		Description: "Return server metadata, LiveKit URL, channel count, active rooms, uptime, and MCP capabilities.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"properties":           map[string]any{},
		},
	}, func(_ context.Context, _ json.RawMessage) (CallToolResult, error) {
		return ToolJSONResult(serverInfoSnapshot())
	})

	srv.RegisterTool(Tool{
		Name:        "list_channels",
		Description: "List all channels in deterministic tree order as either a flat list or nested tree.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"properties": map[string]any{
				"format": map[string]any{
					"type":        "string",
					"enum":        []string{"flat", "tree"},
					"default":     "flat",
					"description": "Output format: flat DFS pre-order array or nested tree.",
				},
			},
		},
	}, func(_ context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			Format string `json:"format"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		format := strings.TrimSpace(in.Format)
		if format == "" {
			format = "flat"
		}
		channels := store.List()
		switch format {
		case "flat":
			return ToolJSONResult(map[string]any{"format": "flat", "channels": channels})
		case "tree":
			return ToolJSONResult(map[string]any{"format": "tree", "tree": buildChannelTree(channels)})
		default:
			return ToolErrorResult("format must be \"flat\" or \"tree\""), nil
		}
	})

	srv.RegisterTool(Tool{
		Name:        "get_channel",
		Description: "Return channel details, direct child channels, and active room participants by channel ID.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"id"},
			"properties": map[string]any{
				"id": map[string]any{"type": "string", "minLength": 1},
			},
		},
	}, func(_ context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			ID string `json:"id"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		ch, err := store.Get(in.ID)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		all := store.List()
		children := make([]channel.Channel, 0)
		for _, candidate := range all {
			if candidate.ParentID != nil && *candidate.ParentID == ch.ID {
				children = append(children, candidate)
			}
		}
		room, active := presence.Room(ch.RoomName())
		var roomState any
		if active {
			roomState = room
		}
		return ToolJSONResult(map[string]any{
			"channel":  ch,
			"children": children,
			"presence": roomState,
		})
	})

	srv.RegisterTool(Tool{
		Name:        "create_channel",
		Description: "Create a new channel under a parent channel (defaults to root).",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"name"},
			"properties": map[string]any{
				"parent_id":          map[string]any{"type": "string"},
				"name":               map[string]any{"type": "string", "minLength": 1, "maxLength": channel.MaxNameLength},
				"description":        map[string]any{"type": "string", "maxLength": channel.MaxDescriptionLength},
				"position":           map[string]any{"type": "integer", "minimum": 0},
				"max_users":          map[string]any{"type": "integer", "minimum": 0},
				"temporary":          map[string]any{"type": "boolean"},
				"password":           map[string]any{"type": "string", "maxLength": channel.MaxPasswordLength},
				"audio_profile":      map[string]any{"type": "string", "enum": []string{"voice", "low_bandwidth", "music_hifi"}},
				"allow_screen_share": map[string]any{"type": "boolean"},
				"allow_video":        map[string]any{"type": "boolean"},
				"e2ee_enabled":       map[string]any{"type": "boolean"},
				"e2ee_mode":          map[string]any{"type": "string", "enum": []string{"none", "sframe_shared_key", "sframe_ratchet"}},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var req channel.CreateRequest
		if err := decodeToolArgs(args, &req); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		ch, err := store.Create(req)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.Rooms != nil {
			callCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
			_ = deps.Rooms.EnsureRoom(callCtx, ch.RoomName(), ch.MaxUsers)
			cancel()
		}
		eventLog.Record("channel_created", ch.ID, map[string]any{
			"channel_id":   ch.ID,
			"name":         ch.Name,
			"room_name":    ch.RoomName(),
			"temporary":    ch.Temporary,
			"has_password": ch.HasPassword,
			"e2ee_enabled": ch.E2EEEnabled,
			"e2ee_mode":    string(ch.E2EEMode),
			"source":       "mcp",
		})
		recordMCPAudit(ctx, deps.Audit, "channel_created", ch.ID, "", "success", map[string]any{
			"room_name":    ch.RoomName(),
			"has_password": ch.HasPassword,
			"e2ee_enabled": ch.E2EEEnabled,
		})
		return ToolJSONResult(ch)
	})

	srv.RegisterTool(Tool{
		Name:        "delete_channel",
		Description: "Delete a leaf channel by ID. The root channel and channels with children cannot be deleted.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"id"},
			"properties": map[string]any{
				"id": map[string]any{"type": "string", "minLength": 1},
			},
		},
	}, func(_ context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			ID string `json:"id"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		id := strings.TrimSpace(in.ID)
		if err := store.Delete(id); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		eventLog.Record("channel_deleted", id, map[string]any{
			"channel_id": id,
			"source":     "mcp",
		})
		return ToolJSONResult(map[string]any{"deleted": true, "id": id})
	})

	srv.RegisterTool(Tool{
		Name:        "mint_join_token",
		Description: "Mint a signed LiveKit room join JWT scoped to the target channel's room.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"channel_id", "identity"},
			"properties": map[string]any{
				"channel_id":   map[string]any{"type": "string", "minLength": 1},
				"identity":     map[string]any{"type": "string", "minLength": 1, "maxLength": maxIdentityLength},
				"display_name": map[string]any{"type": "string", "maxLength": maxDisplayNameLen},
				"metadata":     map[string]any{"type": "string", "maxLength": maxMetadataLength},
				"password":     map[string]any{"type": "string", "maxLength": channel.MaxPasswordLength},
				"attributes": map[string]any{
					"type":                 "object",
					"additionalProperties": map[string]any{"type": "string"},
				},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			ChannelID   string            `json:"channel_id"`
			Identity    string            `json:"identity"`
			DisplayName string            `json:"display_name"`
			Metadata    string            `json:"metadata"`
			Password    string            `json:"password"`
			Attributes  map[string]string `json:"attributes"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		ch, err := store.Get(in.ChannelID)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		identity := strings.TrimSpace(in.Identity)
		if identity == "" || utf8.RuneCountInString(identity) > maxIdentityLength {
			return ToolErrorResult("identity is required and must be at most 128 characters"), nil
		}
		if livekit.IsMixerIdentity(identity) {
			return ToolErrorResult("reserved_identity: identity is reserved for the server audio mixer"), nil
		}
		displayName := strings.TrimSpace(in.DisplayName)
		if utf8.RuneCountInString(displayName) > maxDisplayNameLen {
			return ToolErrorResult("display_name exceeds maximum length"), nil
		}
		if err := livekit.ValidateMetadata(in.Metadata); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		attrs, err := livekit.ValidateAttributes(in.Attributes)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.Policy != nil {
			decision, err := deps.Policy.CheckAccess(ctx, identity, netip.Addr{})
			if err != nil {
				return ToolErrorResult("policy check failed"), nil
			}
			if !decision.Allowed {
				return ToolErrorResult(fmt.Sprintf("%s: %s", decision.Code, decision.Reason)), nil
			}
		}
		if err := ch.VerifyPassword(in.Password); err != nil {
			if errors.Is(err, channel.ErrPasswordRequired) {
				return ToolErrorResult("channel_password_required: channel password is required"), nil
			}
			return ToolErrorResult("invalid_channel_password: invalid channel password"), nil
		}
		if ch.MaxUsers > 0 && deps.PresenceTracker != nil {
			if !deps.PresenceTracker.HasParticipant(ch.RoomName(), identity) &&
				deps.PresenceTracker.RoomParticipantCount(ch.RoomName()) >= ch.MaxUsers {
				return ToolErrorResult("channel_full: channel has reached max_users capacity"), nil
			}
		}
		if minter == nil {
			return ToolErrorResult("token minter is not configured"), nil
		}
		canPublishSources := livekit.PublishSourcesForChannel(ch.AllowScreenShare, ch.AllowVideo)
		var (
			canPublish     *bool
			canPublishData *bool
		)
		if deps.ACL != nil {
			path, pathErr := store.Ancestors(ch.ID)
			if pathErr != nil {
				path = []channel.Channel{ch}
			}
			allACLs, aclErr := deps.ACL.List(ctx)
			if aclErr != nil {
				return ToolErrorResult("channel acl evaluation failed"), nil
			}
			perms := acl.Evaluate(path, allACLs, acl.Subject{Identity: identity})
			if !perms.Enter {
				return ToolErrorResult("permission_denied: channel enter permission denied by ACL"), nil
			}
			canPublishSources = perms.PublishSources()
			pub := perms.CanPublish()
			pubData := perms.CanPublishData()
			canPublish = &pub
			canPublishData = &pubData
		}
		res, err := minter.MintJoinToken(livekit.TokenRequest{
			Identity:          identity,
			DisplayName:       displayName,
			RoomName:          ch.RoomName(),
			Metadata:          in.Metadata,
			Attributes:        attrs,
			CanPublish:        canPublish,
			CanPublishData:    canPublishData,
			CanPublishSources: canPublishSources,
		})
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		// Never record the raw JWT in diagnostic event logs.
		eventLog.Record("token_minted", ch.ID, map[string]any{
			"channel_id": ch.ID,
			"room_name":  res.RoomName,
			"identity":   res.Identity,
			"source":     "mcp",
		})
		audioProfile := channel.EffectiveAudioProfile(ch.AudioProfile)
		audioPreset := audioProfile.Preset()
		return ToolJSONResult(map[string]any{
			"url":           cfg.LiveKitURL,
			"token":         res.Token,
			"channel_id":    ch.ID,
			"room_name":     res.RoomName,
			"identity":      res.Identity,
			"display_name":  res.DisplayName,
			"audio_profile": audioProfile,
			"audio_preset":  audioPreset,
			"e2ee_enabled":  ch.E2EEEnabled,
			"e2ee_mode":     ch.E2EEMode,
			"expires_at":    res.ExpiresAt,
		})
	})

	srv.RegisterTool(Tool{
		Name:        "list_events",
		Description: "Query the recent control-plane diagnostic event ring buffer.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"properties": map[string]any{
				"type":  map[string]any{"type": "string"},
				"limit": map[string]any{"type": "integer", "minimum": 1, "maximum": events.DefaultLogCapacity, "default": events.DefaultListLimit},
			},
		},
	}, func(_ context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			Type  string `json:"type"`
			Limit int    `json:"limit"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		items := eventLog.List(in.Type, in.Limit)
		return ToolJSONResult(map[string]any{
			"count":  len(items),
			"events": items,
		})
	})

	srv.RegisterTool(Tool{
		Name:        "list_channel_messages",
		Description: "List paginated public message history for a channel (newest-first). Never exposes private direct messages.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"channel_id"},
			"properties": map[string]any{
				"channel_id": map[string]any{"type": "string", "minLength": 1},
				"before":     map[string]any{"type": "string"},
				"limit":      map[string]any{"type": "integer", "minimum": 1, "maximum": message.MaxListLimit, "default": message.DefaultListLimit},
			},
		},
	}, func(_ context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			ChannelID string `json:"channel_id"`
			Before    string `json:"before"`
			Limit     int    `json:"limit"`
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
		res, err := deps.Messages.ListChannelMessages(cid, message.ListOptions{
			Before: in.Before,
			Limit:  in.Limit,
		})
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		return ToolJSONResult(res)
	})

	srv.RegisterTool(Tool{
		Name:        "search_channel_messages",
		Description: "Search non-deleted public messages in a single channel using escaped, case-insensitive literal substring matching (newest-first). Never exposes private direct messages or logs query text.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"channel_id", "q"},
			"properties": map[string]any{
				"channel_id": map[string]any{"type": "string", "minLength": 1},
				"q":          map[string]any{"type": "string", "minLength": 1, "maxLength": message.MaxSearchQueryRunes},
				"from":       map[string]any{"type": "string", "maxLength": message.MaxIdentityLength},
				"has":        map[string]any{"type": "string", "enum": []string{"image"}},
				"before":     map[string]any{"type": "string"},
				"limit":      map[string]any{"type": "integer", "minimum": 1, "maximum": message.MaxListLimit, "default": message.DefaultListLimit},
			},
		},
	}, func(_ context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			ChannelID string `json:"channel_id"`
			Q         string `json:"q"`
			From      string `json:"from"`
			Has       string `json:"has"`
			Before    string `json:"before"`
			Limit     int    `json:"limit"`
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
		res, err := deps.Messages.SearchChannelMessages(cid, message.SearchOptions{
			Query:  in.Q,
			From:   in.From,
			Has:    in.Has,
			Before: in.Before,
			Limit:  in.Limit,
		})
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		return ToolJSONResult(res)
	})

	srv.RegisterTool(Tool{
		Name:        "send_channel_message",
		Description: "Post a validated, sanitized message to a public channel with client_msg_id UUID idempotency. Direct messages are forbidden via this tool.",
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
		msg, dup, err := deps.Messages.Create(message.CreateInput{
			ClientMsgID:       in.ClientMsgID,
			Scope:             message.ScopeChannel,
			ChannelID:         cid,
			SenderIdentity:    in.SenderIdentity,
			SenderDisplayName: in.SenderDisplayName,
			Body:              in.Body,
			Format:            in.Format,
			ReplyToID:         in.ReplyToID,
		})
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		if !dup {
			if deps.OnMessageCreated != nil {
				deps.OnMessageCreated(msg)
			}
			// Never log message body text in diagnostic event logs.
			eventLog.Record("message_created", cid, map[string]any{
				"message_id":      msg.ID,
				"channel_id":      cid,
				"scope":           string(msg.Scope),
				"sender_identity": msg.SenderIdentity,
				"format":          string(msg.Format),
				"source":          "mcp",
			})
		}
		return ToolJSONResult(map[string]any{
			"message":      msg,
			"deduplicated": dup,
		})
	})

	srv.RegisterTool(Tool{
		Name:        "update_channel_message",
		Description: "Edit a public channel or tree broadcast message's body, format, or mentions without changing seq, unread counts, or attachment references. Direct messages are forbidden via this tool.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"channel_id", "message_id", "body"},
			"properties": map[string]any{
				"channel_id":         map[string]any{"type": "string", "minLength": 1},
				"message_id":         map[string]any{"type": "string", "minLength": 1},
				"body":               map[string]any{"type": "string", "maxLength": message.MaxBodyBytes},
				"format":             map[string]any{"type": "string", "enum": []string{"plain", "markdown"}},
				"mention_identities": map[string]any{"type": "array", "maxItems": message.MaxMentionsPerMessage, "items": map[string]any{"type": "string"}},
				"mention_all":        map[string]any{"type": "boolean"},
			},
		},
	}, func(_ context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			ChannelID         string          `json:"channel_id"`
			MessageID         string          `json:"message_id"`
			Body              string          `json:"body"`
			Format            *message.Format `json:"format"`
			MentionIdentities *[]string       `json:"mention_identities"`
			MentionAll        *bool           `json:"mention_all"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		cid := strings.TrimSpace(in.ChannelID)
		mid := strings.TrimSpace(in.MessageID)
		if _, err := store.Get(cid); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.Messages == nil {
			return ToolErrorResult("message store is not configured"), nil
		}
		msg, err := deps.Messages.Update(message.UpdateInput{
			ID:                mid,
			Scope:             message.ScopeChannel,
			ChannelID:         cid,
			Body:              in.Body,
			Format:            in.Format,
			MentionIdentities: in.MentionIdentities,
			MentionAll:        in.MentionAll,
		})
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		if deps.OnMessageUpdated != nil {
			deps.OnMessageUpdated(msg)
		}
		// Never log message body text in diagnostic event logs.
		eventLog.Record("message_updated", cid, map[string]any{
			"message_id":      msg.ID,
			"channel_id":      cid,
			"scope":           string(msg.Scope),
			"sender_identity": msg.SenderIdentity,
			"format":          string(msg.Format),
			"source":          "mcp",
		})
		return ToolJSONResult(map[string]any{
			"message":      msg,
			"deduplicated": false,
		})
	})

	srv.RegisterTool(Tool{
		Name:        "delete_channel_message",
		Description: "Delete a public channel or tree broadcast message by leaving a tombstone (preserving id and seq) and scrubbing body, mentions, and attachment references. Direct messages are forbidden via this tool.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"channel_id", "message_id"},
			"properties": map[string]any{
				"channel_id": map[string]any{"type": "string", "minLength": 1},
				"message_id": map[string]any{"type": "string", "minLength": 1},
			},
		},
	}, func(_ context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			ChannelID string `json:"channel_id"`
			MessageID string `json:"message_id"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		cid := strings.TrimSpace(in.ChannelID)
		mid := strings.TrimSpace(in.MessageID)
		if _, err := store.Get(cid); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.Messages == nil {
			return ToolErrorResult("message store is not configured"), nil
		}
		res, err := deps.Messages.Delete(message.DeleteInput{
			ID:        mid,
			Scope:     message.ScopeChannel,
			ChannelID: cid,
		})
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		if !res.AlreadyDeleted {
			if deps.OnMessageDeleted != nil {
				deps.OnMessageDeleted(res.Message)
			}
			// Never log message body text in diagnostic event logs.
			eventLog.Record("message_deleted", cid, map[string]any{
				"message_id":      res.Message.ID,
				"channel_id":      cid,
				"scope":           string(res.Message.Scope),
				"sender_identity": res.Message.SenderIdentity,
				"source":          "mcp",
			})
		}
		return ToolJSONResult(map[string]any{
			"message":         res.Message,
			"deleted":         true,
			"already_deleted": res.AlreadyDeleted,
		})
	})

	srv.RegisterTool(Tool{
		Name:        "add_channel_reaction",
		Description: "Add a single Unicode emoji reaction to a public channel or tree broadcast message (max 20 distinct emoji per message). Direct messages are forbidden via this tool.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"channel_id", "message_id", "identity", "emoji"},
			"properties": map[string]any{
				"channel_id": map[string]any{"type": "string", "minLength": 1},
				"message_id": map[string]any{"type": "string", "minLength": 1},
				"identity":   map[string]any{"type": "string", "minLength": 1, "maxLength": maxIdentityLength},
				"emoji":      map[string]any{"type": "string", "minLength": 1, "maxLength": message.MaxReactionEmojiBytes},
			},
		},
	}, func(_ context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			ChannelID string `json:"channel_id"`
			MessageID string `json:"message_id"`
			Identity  string `json:"identity"`
			Emoji     string `json:"emoji"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		cid := strings.TrimSpace(in.ChannelID)
		mid := strings.TrimSpace(in.MessageID)
		if _, err := store.Get(cid); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.Messages == nil {
			return ToolErrorResult("message store is not configured"), nil
		}
		res, err := deps.Messages.AddReaction(message.ReactionInput{
			MessageID: mid,
			Scope:     message.ScopeChannel,
			ChannelID: cid,
			Identity:  in.Identity,
			Emoji:     in.Emoji,
		})
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		if res.Changed {
			if deps.OnMessageReactionsUpdated != nil {
				deps.OnMessageReactionsUpdated(res.Message, res.Emoji, res.Count, strings.TrimSpace(in.Identity), "added")
			}
			eventLog.Record("message_reactions_updated", cid, map[string]any{
				"message_id": res.Message.ID,
				"channel_id": cid,
				"scope":      "channel",
				"emoji":      res.Emoji,
				"count":      res.Count,
				"actor":      strings.TrimSpace(in.Identity),
				"action":     "added",
				"source":     "mcp",
			})
		}
		return ToolJSONResult(map[string]any{
			"message_id": res.Message.ID,
			"channel_id": cid,
			"emoji":      res.Emoji,
			"count":      res.Count,
			"action":     "added",
			"changed":    res.Changed,
		})
	})

	srv.RegisterTool(Tool{
		Name:        "remove_channel_reaction",
		Description: "Remove a user's emoji reaction from a public channel or tree broadcast message. Direct messages are forbidden via this tool.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"channel_id", "message_id", "identity", "emoji"},
			"properties": map[string]any{
				"channel_id": map[string]any{"type": "string", "minLength": 1},
				"message_id": map[string]any{"type": "string", "minLength": 1},
				"identity":   map[string]any{"type": "string", "minLength": 1, "maxLength": maxIdentityLength},
				"emoji":      map[string]any{"type": "string", "minLength": 1, "maxLength": message.MaxReactionEmojiBytes},
			},
		},
	}, func(_ context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			ChannelID string `json:"channel_id"`
			MessageID string `json:"message_id"`
			Identity  string `json:"identity"`
			Emoji     string `json:"emoji"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		cid := strings.TrimSpace(in.ChannelID)
		mid := strings.TrimSpace(in.MessageID)
		if _, err := store.Get(cid); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.Messages == nil {
			return ToolErrorResult("message store is not configured"), nil
		}
		res, err := deps.Messages.RemoveReaction(message.ReactionInput{
			MessageID: mid,
			Scope:     message.ScopeChannel,
			ChannelID: cid,
			Identity:  in.Identity,
			Emoji:     in.Emoji,
		})
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		if res.Changed {
			if deps.OnMessageReactionsUpdated != nil {
				deps.OnMessageReactionsUpdated(res.Message, res.Emoji, res.Count, strings.TrimSpace(in.Identity), "removed")
			}
			eventLog.Record("message_reactions_updated", cid, map[string]any{
				"message_id": res.Message.ID,
				"channel_id": cid,
				"scope":      "channel",
				"emoji":      res.Emoji,
				"count":      res.Count,
				"actor":      strings.TrimSpace(in.Identity),
				"action":     "removed",
				"source":     "mcp",
			})
		}
		return ToolJSONResult(map[string]any{
			"message_id": res.Message.ID,
			"channel_id": cid,
			"emoji":      res.Emoji,
			"count":      res.Count,
			"action":     "removed",
			"changed":    res.Changed,
		})
	})

	srv.RegisterTool(Tool{
		Name:        "list_presence",
		Description: "Inspect active LiveKit rooms and participants reconciled from webhooks.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"properties":           map[string]any{},
		},
	}, func(_ context.Context, _ json.RawMessage) (CallToolResult, error) {
		rooms := filterNonLoopbackRooms(presence.Snapshot())
		return ToolJSONResult(map[string]any{
			"active_room_count": len(rooms),
			"rooms":             rooms,
		})
	})

	srv.RegisterTool(Tool{
		Name:        "list_agent_dispatches",
		Description: "List explicit LiveKit Agent dispatches for a channel.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"channel_id"},
			"properties": map[string]any{
				"channel_id": map[string]any{"type": "string", "minLength": 1},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			ChannelID string `json:"channel_id"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		ch, err := store.Get(in.ChannelID)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		ad := srv.agentDispatcher()
		if ad == nil {
			return ToolErrorResult("agent dispatcher is not configured"), nil
		}
		dispatches, err := ad.ListDispatch(ctx, ch.RoomName())
		if err != nil {
			return ToolErrorResult("failed to list agent dispatches"), nil
		}
		if dispatches == nil {
			dispatches = []livekit.AgentDispatchSnapshot{}
		}
		return ToolJSONResult(map[string]any{
			"channel_id": ch.ID,
			"room_name":  ch.RoomName(),
			"dispatches": dispatches,
		})
	})

	srv.RegisterTool(Tool{
		Name:        "create_agent_dispatch",
		Description: "Explicitly dispatch an external self-hosted LiveKit Agent worker to a non-E2EE channel.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"channel_id", "agent_name"},
			"properties": map[string]any{
				"channel_id": map[string]any{"type": "string", "minLength": 1},
				"agent_name": map[string]any{"type": "string", "minLength": 1, "maxLength": livekit.MaxAgentNameLength},
				"metadata":   map[string]any{"type": "string", "maxLength": maxMetadataLength},
				"attributes": map[string]any{
					"type":                 "object",
					"additionalProperties": map[string]any{"type": "string"},
				},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			ChannelID  string            `json:"channel_id"`
			AgentName  string            `json:"agent_name"`
			Metadata   string            `json:"metadata"`
			Attributes map[string]string `json:"attributes"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		ch, err := store.Get(in.ChannelID)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		if ch.E2EEEnabled {
			return ToolErrorResult("e2ee_agent_forbidden: agent dispatch is forbidden on E2EE-enabled channels"), nil
		}
		agentName := strings.TrimSpace(in.AgentName)
		if agentName == "" || utf8.RuneCountInString(agentName) > livekit.MaxAgentNameLength {
			return ToolErrorResult("agent_name is required and must not exceed maximum length"), nil
		}
		if err := livekit.ValidateMetadata(in.Metadata); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		attrs, err := livekit.ValidateAttributes(in.Attributes)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		ad := srv.agentDispatcher()
		if ad == nil {
			return ToolErrorResult("agent dispatcher is not configured"), nil
		}
		snap, err := ad.CreateDispatch(ctx, livekit.AgentDispatchRequest{
			RoomName:   ch.RoomName(),
			AgentName:  agentName,
			Metadata:   in.Metadata,
			Attributes: attrs,
		})
		if err != nil {
			return ToolErrorResult("failed to create agent dispatch"), nil
		}
		// Never record tokens or secrets in diagnostic event logs.
		eventLog.Record("agent_dispatch_created", snap.ID, map[string]any{
			"channel_id":  ch.ID,
			"room_name":   ch.RoomName(),
			"agent_name":  snap.AgentName,
			"dispatch_id": snap.ID,
			"source":      "mcp",
		})
		return ToolJSONResult(map[string]any{
			"channel_id": ch.ID,
			"room_name":  ch.RoomName(),
			"dispatch":   snap,
		})
	})

	srv.RegisterTool(Tool{
		Name:        "delete_agent_dispatch",
		Description: "Cancel and delete an explicit LiveKit Agent dispatch from a channel.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"channel_id", "dispatch_id"},
			"properties": map[string]any{
				"channel_id":  map[string]any{"type": "string", "minLength": 1},
				"dispatch_id": map[string]any{"type": "string", "minLength": 1, "maxLength": livekit.MaxDispatchIDLength},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			ChannelID  string `json:"channel_id"`
			DispatchID string `json:"dispatch_id"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		ch, err := store.Get(in.ChannelID)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		dispatchID := strings.TrimSpace(in.DispatchID)
		if dispatchID == "" || utf8.RuneCountInString(dispatchID) > livekit.MaxDispatchIDLength {
			return ToolErrorResult("dispatch_id is required and must not exceed maximum length"), nil
		}
		ad := srv.agentDispatcher()
		if ad == nil {
			return ToolErrorResult("agent dispatcher is not configured"), nil
		}
		if err := ad.DeleteDispatch(ctx, ch.RoomName(), dispatchID); err != nil {
			if errors.Is(err, livekit.ErrAgentDispatchNotFound) {
				return ToolErrorResult("agent dispatch not found"), nil
			}
			return ToolErrorResult("failed to delete agent dispatch"), nil
		}
		eventLog.Record("agent_dispatch_deleted", dispatchID, map[string]any{
			"channel_id":  ch.ID,
			"room_name":   ch.RoomName(),
			"dispatch_id": dispatchID,
			"source":      "mcp",
		})
		return ToolJSONResult(map[string]any{
			"channel_id":  ch.ID,
			"room_name":   ch.RoomName(),
			"dispatch_id": dispatchID,
			"deleted":     true,
		})
	})

	if cfg.MCPAllowDebugTools {
		srv.RegisterTool(Tool{
			Name:        "simulate_webhook",
			Description: "Inject a synthetic LiveKit webhook event into presence and event logs for offline debugging.",
			InputSchema: map[string]any{
				"type":                 "object",
				"additionalProperties": false,
				"required":             []string{"event", "room_name"},
				"properties": map[string]any{
					"event": map[string]any{
						"type": "string",
						"enum": []string{"room_started", "room_finished", "participant_joined", "participant_left"},
					},
					"room_name":            map[string]any{"type": "string", "minLength": 1},
					"participant_identity": map[string]any{"type": "string"},
					"participant_name":     map[string]any{"type": "string"},
				},
			},
		}, func(_ context.Context, args json.RawMessage) (CallToolResult, error) {
			var in struct {
				Event               string `json:"event"`
				RoomName            string `json:"room_name"`
				ParticipantIdentity string `json:"participant_identity"`
				ParticipantName     string `json:"participant_name"`
			}
			if err := decodeToolArgs(args, &in); err != nil {
				return ToolErrorResult(err.Error()), nil
			}
			ev := strings.TrimSpace(in.Event)
			roomName := strings.TrimSpace(in.RoomName)
			if roomName == "" {
				return ToolErrorResult("room_name is required"), nil
			}
			if err := validateSimulatedWebhook(ev, in.ParticipantIdentity); err != nil {
				return ToolErrorResult(err.Error()), nil
			}
			if livekit.IsLoopbackRoom(roomName) {
				return ToolJSONResult(map[string]any{
					"accepted": true,
					"event":    ev,
					"presence": nil,
				})
			}
			presence.ApplyWebhook(ev, roomName, in.ParticipantIdentity, in.ParticipantName)
			eventLog.Record("webhook_simulated", ev, map[string]any{
				"event":                ev,
				"room_name":            roomName,
				"participant_identity": strings.TrimSpace(in.ParticipantIdentity),
				"source":               "mcp",
			})
			room, active := presence.Room(roomName)
			var roomState any
			if active {
				roomState = room
			}
			return ToolJSONResult(map[string]any{
				"accepted":  true,
				"event":     ev,
				"room_name": roomName,
				"presence":  roomState,
			})
		})

		srv.RegisterTool(Tool{
			Name:        "reset_dev_state",
			Description: "Reset channels back to root and clear presence and diagnostic event logs.",
			InputSchema: map[string]any{
				"type":                 "object",
				"additionalProperties": false,
				"properties":           map[string]any{},
			},
		}, func(_ context.Context, _ json.RawMessage) (CallToolResult, error) {
			if err := store.Reset(); err != nil {
				return ToolErrorResult(err.Error()), nil
			}
			presence.Reset()
			eventLog.Reset()
			eventLog.Record("dev_state_reset", "channels, presence, and event log reset", map[string]any{"source": "mcp"})
			return ToolJSONResult(map[string]any{
				"reset":         true,
				"channel_count": store.Count(),
				"active_rooms":  presence.ActiveRoomCount(),
			})
		})
	}
}

func validateSimulatedWebhook(event, identity string) error {
	switch event {
	case "room_started", "room_finished":
		return nil
	case "participant_joined", "participant_left":
		if strings.TrimSpace(identity) == "" {
			return fmt.Errorf("participant_identity is required for %s", event)
		}
		return nil
	default:
		return errors.New("event must be one of room_started, room_finished, participant_joined, participant_left")
	}
}

func registerMumboResources(
	srv *Server,
	cfg config.Config,
	store *channel.Store,
	eventLog *events.Log,
	presence *events.PresenceStore,
	serverInfoSnapshot func() map[string]any,
) {
	registerJSONResource := func(uri, name, desc string, build func() any) {
		srv.RegisterResource(Resource{
			URI:         uri,
			Name:        name,
			Description: desc,
			MimeType:    "application/json",
		}, func(_ context.Context) (ResourceContents, error) {
			raw, err := json.MarshalIndent(build(), "", "  ")
			if err != nil {
				return ResourceContents{}, err
			}
			return ResourceContents{
				URI:      uri,
				MimeType: "application/json",
				Text:     string(raw),
			}, nil
		})
	}

	registerJSONResource("mumbo://server/info", "Server Info", "Current server metadata, MCP capabilities, channel count, active room count, and uptime.", func() any {
		return serverInfoSnapshot()
	})
	registerJSONResource("mumbo://server/channels", "Channel Tree", "Deterministic channel list and nested channel tree.", func() any {
		channels := store.List()
		return map[string]any{
			"channels": channels,
			"tree":     buildChannelTree(channels),
		}
	})
	registerJSONResource("mumbo://server/presence", "Live Presence", "Active LiveKit rooms and participants reconciled from webhooks.", func() any {
		rooms := filterNonLoopbackRooms(presence.Snapshot())
		return map[string]any{
			"active_room_count": len(rooms),
			"rooms":             rooms,
		}
	})
	registerJSONResource("mumbo://server/events", "Diagnostic Events", "Recent control-plane diagnostic events (ring buffer).", func() any {
		items := eventLog.List("", events.DefaultListLimit)
		return map[string]any{
			"count":  len(items),
			"events": items,
		}
	})
	registerJSONResource("mumbo://protocol/endpoints", "Control Plane Endpoints", "Summary of Mumbo HTTP control-plane endpoints and MCP interface.", func() any {
		return map[string]any{
			"openapi": "protocol/openapi.yaml",
			"mcp":     "protocol/mcp.yaml",
			"endpoints": []map[string]string{
				{"method": "GET", "path": "/healthz", "summary": "Liveness probe"},
				{"method": "GET", "path": "/readyz", "summary": "Dependency readiness probe"},
				{"method": "GET", "path": "/api/v1/server", "summary": "Server metadata & MCP endpoint discovery"},
				{"method": "GET", "path": "/api/v1/status", "summary": "Lightweight public status and latency probe"},
				{"method": "GET", "path": "/api/v1/channels", "summary": "List channels"},
				{"method": "POST", "path": "/api/v1/auth/session", "summary": "Create hybrid user session (guest, passphrase, invite, or local account)"},
				{"method": "POST", "path": "/api/v1/auth/refresh", "summary": "Rotate single-use opaque refresh token (revokes family on reuse)"},
				{"method": "POST", "path": "/api/v1/auth/logout", "summary": "Revoke current session token family"},
				{"method": "GET", "path": "/api/v1/auth/me", "summary": "Return authenticated user identity and session metadata"},
				{"method": "POST", "path": "/api/v1/channels", "summary": "Create channel"},
				{"method": "GET", "path": "/api/v1/channels/{id}", "summary": "Get channel details and E2EE policy"},
				{"method": "PATCH", "path": "/api/v1/channels/{id}", "summary": "Atomically update channel attributes and password"},
				{"method": "DELETE", "path": "/api/v1/channels/{id}", "summary": "Delete leaf channel"},
				{"method": "GET", "path": "/api/v1/channels/{id}/invites", "summary": "List the invites the caller created for a channel"},
				{"method": "POST", "path": "/api/v1/channels/{id}/invites", "summary": "Create a short-lived channel invite link (signed-in account with create_invite)"},
				{"method": "DELETE", "path": "/api/v1/invites/{id}", "summary": "Revoke an invite the caller created"},
				{"method": "POST", "path": "/api/v1/channels/{id}/token", "summary": "Issue LiveKit join token"},
				{"method": "POST", "path": "/api/v1/channels/{id}/token/refresh", "summary": "Refresh LiveKit join token"},
				{"method": "GET", "path": "/api/v1/channels/{id}/audio-mix/preferences", "summary": "Get caller's server-side mixed downlink audio preferences (join JWT)"},
				{"method": "PUT", "path": "/api/v1/channels/{id}/audio-mix/preferences", "summary": "Update caller's mixed audio preferences (per-speaker volume/mute/split; monotonic revision)"},
				{"method": "DELETE", "path": "/api/v1/channels/{id}/audio-mix/preferences", "summary": "Reset caller's mixed audio preferences to defaults"},
				{"method": "POST", "path": "/api/v1/channels/{id}/participants/{identity}/move", "summary": "Move participant to another channel using ACL authorization"},
				{"method": "POST", "path": "/api/v1/channels/{id}/live/token", "summary": "Mint scoped LiveKit token for a split channel live-stream room"},
				{"method": "POST", "path": "/api/v1/channels/{id}/live/whip", "summary": "Create channel-scoped WHIP live stream ingress"},
				{"method": "GET", "path": "/api/v1/channels/{id}/live", "summary": "List sanitized live streams for a channel"},
				{"method": "DELETE", "path": "/api/v1/channels/{id}/live/whip/{ingressID}", "summary": "Delete channel-scoped WHIP live stream ingress"},
				{"method": "GET", "path": "/api/v1/channels/{id}/messages", "summary": "List paginated channel message history"},
				{"method": "GET", "path": "/api/v1/channels/{id}/messages/search", "summary": "Search messages within a single channel (newest-first, no query logging)"},
				{"method": "POST", "path": "/api/v1/channels/{id}/messages", "summary": "Post idempotent channel message"},
				{"method": "PATCH", "path": "/api/v1/channels/{id}/messages/{messageId}", "summary": "Edit author's channel or tree message"},
				{"method": "DELETE", "path": "/api/v1/channels/{id}/messages/{messageId}", "summary": "Delete channel or tree message as tombstone"},
				{"method": "PUT", "path": "/api/v1/channels/{id}/messages/{messageId}/reactions/{emoji}", "summary": "Add emoji reaction to channel or tree message"},
				{"method": "DELETE", "path": "/api/v1/channels/{id}/messages/{messageId}/reactions/{emoji}", "summary": "Remove emoji reaction from channel or tree message"},
				{"method": "POST", "path": "/api/v1/channels/{id}/messages/tree", "summary": "Broadcast message to channel subtree"},
				{"method": "GET", "path": "/api/v1/channels/{id}/read-cursor", "summary": "Get caller channel read cursor and unread count"},
				{"method": "PUT", "path": "/api/v1/channels/{id}/read-cursor", "summary": "Persist caller channel read cursor"},
				{"method": "GET", "path": "/api/v1/channels/{id}/read-cursors", "summary": "List all participants' read cursors in a channel"},
				{"method": "POST", "path": "/api/v1/channels/{id}/typing", "summary": "Broadcast ephemeral typing indicator in a channel"},
				{"method": "GET", "path": "/api/v1/direct-messages", "summary": "List caller's direct-message conversations sorted by recency (strict auth)"},
				{"method": "GET", "path": "/api/v1/direct-messages/{identity}", "summary": "List direct messages with peer (strict bidirectional auth)"},
				{"method": "GET", "path": "/api/v1/direct-messages/{identity}/search", "summary": "Search direct messages with peer (strict bidirectional auth, no query logging)"},
				{"method": "POST", "path": "/api/v1/direct-messages/{identity}", "summary": "Send cross-channel direct message (strict bidirectional auth)"},
				{"method": "PATCH", "path": "/api/v1/direct-messages/{identity}/messages/{messageId}", "summary": "Edit author's direct message (strict bidirectional auth)"},
				{"method": "DELETE", "path": "/api/v1/direct-messages/{identity}/messages/{messageId}", "summary": "Delete author's direct message as tombstone (strict bidirectional auth)"},
				{"method": "PUT", "path": "/api/v1/direct-messages/{identity}/messages/{messageId}/reactions/{emoji}", "summary": "Add emoji reaction to direct message (strict bidirectional auth)"},
				{"method": "DELETE", "path": "/api/v1/direct-messages/{identity}/messages/{messageId}/reactions/{emoji}", "summary": "Remove emoji reaction from direct message (strict bidirectional auth)"},
				{"method": "GET", "path": "/api/v1/direct-messages/{identity}/read-cursor", "summary": "Get DM read cursor and peer receipt (strict bidirectional auth)"},
				{"method": "PUT", "path": "/api/v1/direct-messages/{identity}/read-cursor", "summary": "Persist DM read cursor monotonically (strict bidirectional auth)"},
				{"method": "POST", "path": "/api/v1/direct-messages/{identity}/typing", "summary": "Send ephemeral typing indicator to DM peer (strict bidirectional auth)"},
				{"method": "POST", "path": "/api/v1/attachments", "summary": "Upload sanitized image attachment and generate thumbnail"},
				{"method": "PUT", "path": "/api/v1/attachments/{id}/live-video", "summary": "Attach companion Live Photo video variant to an existing attachment"},
				{"method": "GET", "path": "/api/v1/attachments/{id}", "summary": "Download authenticated image attachment, thumbnail, or Live Photo video variant (with Range support)"},
				{"method": "POST", "path": "/api/v1/loopback/session", "summary": "Create private server loopback audio monitoring session"},
				{"method": "DELETE", "path": "/api/v1/loopback/session/{session_id}", "summary": "Idempotently delete private server loopback session"},
				{"method": "GET", "path": "/api/v1/users/{id}/profile", "summary": "Get user profile metadata"},
				{"method": "PATCH", "path": "/api/v1/users/{id}/profile", "summary": "Update authenticated user's own profile"},
				{"method": "GET", "path": "/api/v1/users/{id}/avatar", "summary": "Get user avatar image with SHA-256 ETag and If-None-Match (304)"},
				{"method": "PUT", "path": "/api/v1/users/{id}/avatar", "summary": "Upload or replace authenticated user's avatar (PNG/JPEG/WebP)"},
				{"method": "DELETE", "path": "/api/v1/users/{id}/avatar", "summary": "Delete authenticated user's avatar"},
				{"method": "GET", "path": "/api/v1/presence", "summary": "List active participants"},
				{"method": "GET", "path": "/api/v1/events", "summary": "Real-time channel and presence SSE stream"},
				{"method": "POST", "path": "/api/v1/webhooks/livekit", "summary": "Verify and ingest LiveKit webhooks"},
				{"method": "POST", "path": cfg.MCPPath, "summary": "MCP Streamable HTTP JSON-RPC endpoint"},
				{"method": "DELETE", "path": cfg.MCPPath, "summary": "Close MCP Streamable HTTP session"},
				{"method": "POST", "path": "/api/v1/admin/auth/login", "summary": "Admin login"},
				{"method": "POST", "path": "/api/v1/admin/auth/logout", "summary": "Admin logout"},
				{"method": "GET", "path": "/api/v1/admin/auth/me", "summary": "Current admin principal"},
				{"method": "GET", "path": "/api/v1/admin/invites", "summary": "List invite code metadata"},
				{"method": "POST", "path": "/api/v1/admin/invites", "summary": "Create short-lived or one-time invite code"},
				{"method": "GET", "path": "/api/v1/admin/invites/{id}", "summary": "Get invite code metadata"},
				{"method": "PATCH", "path": "/api/v1/admin/invites/{id}", "summary": "Update invite code metadata"},
				{"method": "POST", "path": "/api/v1/admin/invites/{id}/revoke", "summary": "Revoke invite code immediately"},
				{"method": "DELETE", "path": "/api/v1/admin/invites/{id}", "summary": "Delete invite code"},
				{"method": "GET", "path": "/api/v1/admin/config", "summary": "Redacted runtime configuration"},
				{"method": "GET", "path": "/api/v1/admin/retention", "summary": "Effective message and attachment retention policy"},
				{"method": "PATCH", "path": "/api/v1/admin/retention", "summary": "Update message and attachment retention TTLs"},
				{"method": "POST", "path": "/api/v1/admin/retention/sweep", "summary": "Trigger immediate retention sweep"},
				{"method": "GET", "path": "/api/v1/admin/overview", "summary": "Runtime overview and health"},
				{"method": "DELETE", "path": "/api/v1/admin/users/{id}/bio", "summary": "Reset target user's bio with redacted audit log (moderator+)"},
				{"method": "GET", "path": "/api/v1/admin/audit", "summary": "Paginated redacted audit log"},
				{"method": "GET", "path": "/api/v1/admin/events/stream", "summary": "Live SSE event stream"},
				{"method": "GET", "path": "/api/v1/admin/webhooks/diagnostics", "summary": "Webhook verification diagnostics"},
				{"method": "GET", "path": "/api/v1/admin/mcp/diagnostics", "summary": "MCP tool call diagnostics"},
				{"method": "PATCH", "path": "/api/v1/admin/channels/{id}", "summary": "Update channel attributes"},
				{"method": "POST", "path": "/api/v1/admin/channels/{id}/token", "summary": "Mint privileged LiveKit token"},
				{"method": "GET", "path": "/api/v1/admin/channels/{id}/agents", "summary": "List channel agent dispatches"},
				{"method": "POST", "path": "/api/v1/admin/channels/{id}/agents", "summary": "Create channel agent dispatch"},
				{"method": "DELETE", "path": "/api/v1/admin/channels/{id}/agents/{dispatchId}", "summary": "Delete channel agent dispatch"},
				{"method": "GET", "path": "/api/v1/admin/rooms", "summary": "List live and configured rooms"},
				{"method": "GET", "path": "/api/v1/admin/rooms/{roomName}/participants", "summary": "List participants in room"},
				{"method": "GET", "path": "/api/v1/admin/rooms/{roomName}/participants/{identity}/stats", "summary": "Get participant track and permission snapshot"},
				{"method": "POST", "path": "/api/v1/admin/rooms/{roomName}/participants/{identity}/kick", "summary": "Kick participant"},
				{"method": "POST", "path": "/api/v1/admin/rooms/{roomName}/participants/{identity}/mute", "summary": "Mute/unmute participant"},
				{"method": "POST", "path": "/api/v1/admin/rooms/{roomName}/participants/{identity}/deafen", "summary": "Deafen/undeafen participant"},
				{"method": "POST", "path": "/api/v1/admin/rooms/{roomName}/participants/{identity}/move", "summary": "Move participant (SFU or RPC fallback)"},
				{"method": "PUT", "path": "/api/v1/admin/rooms/{roomName}/metadata", "summary": "Update room metadata"},
				{"method": "POST", "path": "/api/v1/admin/rooms/{roomName}/participants/{identity}/subscriptions", "summary": "Update participant track subscriptions"},
				{"method": "GET", "path": "/api/v1/admin/bans", "summary": "List ban rules"},
				{"method": "POST", "path": "/api/v1/admin/bans", "summary": "Create ban rule"},
				{"method": "GET", "path": "/api/v1/admin/bans/{id}", "summary": "Get ban rule"},
				{"method": "PATCH", "path": "/api/v1/admin/bans/{id}", "summary": "Update ban rule"},
				{"method": "DELETE", "path": "/api/v1/admin/bans/{id}", "summary": "Delete ban rule"},
				{"method": "GET", "path": "/api/v1/admin/allowlist", "summary": "Get allowlist mode and entries"},
				{"method": "PUT", "path": "/api/v1/admin/allowlist", "summary": "Set allowlist mode"},
				{"method": "POST", "path": "/api/v1/admin/allowlist/{identity}", "summary": "Upsert allowlist entry"},
				{"method": "DELETE", "path": "/api/v1/admin/allowlist/{identity}", "summary": "Delete allowlist entry"},
				{"method": "GET", "path": "/api/v1/admin/egress", "summary": "List Egress recordings"},
				{"method": "POST", "path": "/api/v1/admin/rooms/{roomName}/egress/start", "summary": "Start Egress recording (non-E2EE only)"},
				{"method": "POST", "path": "/api/v1/admin/egress/{egressID}/stop", "summary": "Stop Egress recording"},
				{"method": "GET", "path": "/api/v1/admin/ingress", "summary": "List Ingress endpoints"},
				{"method": "POST", "path": "/api/v1/admin/ingress", "summary": "Create Ingress endpoint"},
				{"method": "DELETE", "path": "/api/v1/admin/ingress/{ingressID}", "summary": "Delete Ingress endpoint"},
			},
		}
	})
}

func registerMumboPrompts(srv *Server) {
	srv.RegisterPrompt(Prompt{
		Name:        "debug_channel_join",
		Description: "Guided workflow for diagnosing a client failing to join a Mumbo channel or LiveKit room.",
		Arguments: []PromptArgument{
			{Name: "channel_id", Description: "Target channel ID to diagnose.", Required: false},
			{Name: "identity", Description: "Participant identity attempting to join.", Required: false},
		},
	}, func(_ context.Context, args map[string]string) (GetPromptResult, error) {
		channelID := args["channel_id"]
		if channelID == "" {
			channelID = "root"
		}
		identity := args["identity"]
		if identity == "" {
			identity = "debug-user"
		}
		return GetPromptResult{
			Description: "Diagnose a channel join failure end-to-end.",
			Messages: []PromptMessage{
				{
					Role: "user",
					Content: ContentBlock{
						Type: "text",
						Text: fmt.Sprintf("Diagnose why participant %q cannot join channel %q. Call server_info, get_channel(id=%q), mint_join_token(channel_id=%q, identity=%q), list_presence, and list_events, then report whether the issue is in channel state, token minting, or LiveKit connectivity.", identity, channelID, channelID, channelID, identity),
					},
				},
			},
		}, nil
	})

	srv.RegisterPrompt(Prompt{
		Name:        "audit_channel_tree",
		Description: "Inspect the current channel hierarchy for structural anomalies, duplicate positions, or orphaned rooms.",
	}, func(_ context.Context, _ map[string]string) (GetPromptResult, error) {
		return GetPromptResult{
			Description: "Audit the Mumbo channel tree structure.",
			Messages: []PromptMessage{
				{
					Role: "user",
					Content: ContentBlock{
						Type: "text",
						Text: "Call list_channels(format=\"tree\") and list_presence. Verify that the root channel exists, parent-child ordering is deterministic, sibling names are unique, and every active LiveKit room maps cleanly to a channel.",
					},
				},
			},
		}, nil
	})

	srv.RegisterPrompt(Prompt{
		Name:        "e2e_voice_smoke_test",
		Description: "Step-by-step smoke test verifying server discovery, channel CRUD, token minting, and simulated webhooks.",
		Arguments: []PromptArgument{
			{Name: "room_name", Description: "Optional room name to use during simulated webhook verification.", Required: false},
		},
	}, func(_ context.Context, args map[string]string) (GetPromptResult, error) {
		roomName := args["room_name"]
		if roomName == "" {
			roomName = "mumbo-root"
		}
		return GetPromptResult{
			Description: "Run an end-to-end control-plane smoke test using MCP.",
			Messages: []PromptMessage{
				{
					Role: "user",
					Content: ContentBlock{
						Type: "text",
						Text: fmt.Sprintf("Run a smoke test: (1) call server_info, (2) create a temporary channel under root and confirm it appears in list_channels, (3) mint a join token for it, (4) simulate participant_joined and participant_left on %q and verify list_presence, (5) delete the temporary channel, and (6) summarize any errors from list_events.", roomName),
					},
				},
			},
		}, nil
	})

	srv.RegisterPrompt(Prompt{
		Name:        "audit_access_policy",
		Description: "Audit active bans, allowlist enforcement mode, E2EE channel policies, and recent audit log entries.",
	}, func(_ context.Context, _ map[string]string) (GetPromptResult, error) {
		return GetPromptResult{
			Description: "Audit Mumbo access policy and security posture.",
			Messages: []PromptMessage{
				{
					Role: "user",
					Content: ContentBlock{
						Type: "text",
						Text: "Call list_bans, get_allowlist, list_channels(format=\"tree\"), get_redacted_config, and list_audit_log(limit=50). Summarize active bans, allowlist enforcement mode, E2EE-enabled channels, whether debug/admin MCP tools are enabled, and confirm no secrets appear in outputs.",
					},
				},
			},
		}, nil
	})

	srv.RegisterPrompt(Prompt{
		Name:        "e2e_full_feature_verification",
		Description: "Run a complete AI-agent verification pass across channels, policy, tokens, rooms, E2EE fail-closed rules, diagnostics, and redaction.",
	}, func(_ context.Context, _ map[string]string) (GetPromptResult, error) {
		return GetPromptResult{
			Description: "Execute full control-plane MCP feature verification.",
			Messages: []PromptMessage{
				{
					Role: "user",
					Content: ContentBlock{
						Type: "text",
						Text: "Verify all control-plane features via MCP: (1) server_info, get_readiness, get_overview, get_redacted_config, get_webhook_diagnostics, get_mcp_diagnostics; (2) create/update/list/get/delete channel with audio_profile, media ACLs, and E2EE; (3) test ban and allowlist CRUD plus mint_join_token enforcement; (4) verify start_egress, create_agent_dispatch, and mint_privileged_token(agent=true) fail closed on E2EE channels; (5) simulate webhooks and inspect list_presence, list_rooms, list_events, and list_audit_log; (6) confirm zero raw secrets or JWTs appear in logs/resources.",
					},
				},
			},
		}, nil
	})

	srv.RegisterPrompt(Prompt{
		Name:        "e2e_messaging_and_dm_verification",
		Description: "Guided end-to-end verification across tree broadcast messaging, read cursors, typing indicators, public status, and admin-gated 1:1 DM lifecycle.",
	}, func(_ context.Context, _ map[string]string) (GetPromptResult, error) {
		return GetPromptResult{
			Description: "Verify messaging, read cursors, typing indicators, and admin-gated direct messaging via MCP.",
			Messages: []PromptMessage{
				{
					Role: "user",
					Content: ContentBlock{
						Type: "text",
						Text: "Verify messaging and DM features via MCP: (1) call get_public_status and server_info to check auth_mode, allow_anonymous, server_loopback_enabled, and mcp.admin_tools; (2) create a child channel under root and call broadcast_tree_message with a unique client_msg_id, then repeat to confirm idempotency; (3) exercise get_channel_read_cursor, set_channel_read_cursor, list_channel_read_cursors, and set_channel_typing; (4) when admin tools are enabled, verify send_direct_message, list_direct_conversations, list_direct_messages, search_direct_messages, update_direct_message, add_direct_reaction, remove_direct_reaction, get_direct_read_cursor, set_direct_read_cursor, set_direct_typing, and delete_direct_message; (5) confirm list_channel_messages/search_channel_messages never return DMs and list_events/list_audit_log contain zero message bodies or search queries.",
					},
				},
			},
		}, nil
	})
}

func recordMCPAudit(ctx context.Context, store audit.Store, action, target, reason, outcome string, meta map[string]any) {
	if store == nil {
		return
	}
	_, _ = store.Append(ctx, audit.Entry{
		Actor:    "mcp",
		Role:     "admin",
		Action:   action,
		Target:   target,
		Reason:   reason,
		Outcome:  outcome,
		Metadata: meta,
	})
}

// Keep unused imports check clean when policy types are referenced.
var _ = policy.AllowlistModeOff

func buildChannelTree(channels []channel.Channel) []channelTreeNode {
	known := make(map[string]struct{}, len(channels))
	for _, ch := range channels {
		known[ch.ID] = struct{}{}
	}
	byParent := make(map[string][]channel.Channel)
	for _, ch := range channels {
		key := ""
		if ch.ParentID != nil {
			if _, ok := known[*ch.ParentID]; ok {
				key = *ch.ParentID
			}
		}
		byParent[key] = append(byParent[key], ch)
	}

	var build func(parentKey string) []channelTreeNode
	build = func(parentKey string) []channelTreeNode {
		items := byParent[parentKey]
		nodes := make([]channelTreeNode, 0, len(items))
		for _, ch := range items {
			nodes = append(nodes, channelTreeNode{
				Channel:  ch,
				Children: build(ch.ID),
			})
		}
		return nodes
	}
	return build("")
}

func filterNonLoopbackRooms(rooms []events.RoomPresence) []events.RoomPresence {
	out := make([]events.RoomPresence, 0, len(rooms))
	for _, room := range rooms {
		if livekit.IsLoopbackRoom(room.RoomName) {
			continue
		}
		out = append(out, room)
	}
	return out
}
