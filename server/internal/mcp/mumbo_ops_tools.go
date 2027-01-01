package mcp

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/netip"
	"net/url"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/mumbo-org/mumbo/server/internal/acl"
	"github.com/mumbo-org/mumbo/server/internal/attachments"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/presence"
	"github.com/mumbo-org/mumbo/server/internal/retention"
)

const (
	maxPreviousTokenLength = 4096
)

// registerMumboOpsTools registers the 2 core operational MCP tools that are
// always available regardless of MUMBO_MCP_ADMIN_TOOLS.
func registerMumboOpsTools(
	srv *Server,
	cfg config.Config,
	store *channel.Store,
	minter livekit.TokenMinter,
	eventLog *events.Log,
	_ *events.PresenceStore,
) {
	// 1. refresh_join_token (core)
	srv.RegisterTool(Tool{
		Name:        "refresh_join_token",
		Description: "Refresh a signed LiveKit room join JWT for an active channel session, enforcing ban, allowlist, previous_token, ACL, capacity, and channel-password checks. Never logs passwords or minted JWTs.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"channel_id", "identity"},
			"properties": map[string]any{
				"channel_id":     map[string]any{"type": "string", "minLength": 1},
				"identity":       map[string]any{"type": "string", "minLength": 1, "maxLength": maxIdentityLength},
				"display_name":   map[string]any{"type": "string", "maxLength": maxDisplayNameLen},
				"metadata":       map[string]any{"type": "string", "maxLength": maxMetadataLength},
				"password":       map[string]any{"type": "string", "maxLength": channel.MaxPasswordLength},
				"previous_token": map[string]any{"type": "string", "maxLength": maxPreviousTokenLength},
				"attributes": map[string]any{
					"type":                 "object",
					"additionalProperties": map[string]any{"type": "string"},
				},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			ChannelID     string            `json:"channel_id"`
			Identity      string            `json:"identity"`
			DisplayName   string            `json:"display_name"`
			Metadata      string            `json:"metadata"`
			Password      string            `json:"password"`
			PreviousToken string            `json:"previous_token"`
			Attributes    map[string]string `json:"attributes"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		ch, err := store.Get(strings.TrimSpace(in.ChannelID))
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
		if strings.TrimSpace(in.PreviousToken) != "" {
			if verifier, ok := minter.(livekit.PreviousTokenVerifier); ok {
				if err := verifier.VerifyPreviousJoinToken(in.PreviousToken, identity, ch.RoomName()); err != nil {
					return ToolErrorResult("invalid_previous_token: previous_token is invalid or does not match identity and channel"), nil
				}
			}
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
			canSubscribe   *bool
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
		if deps.PresenceTracker != nil {
			if mod, ok := deps.PresenceTracker.GetModerationState(ch.RoomName(), identity); ok {
				if mod.Deafened {
					f := false
					canPublish = &f
					canSubscribe = &f
				} else if mod.Muted {
					f := false
					canPublish = &f
				}
			}
		}
		res, err := minter.MintJoinToken(livekit.TokenRequest{
			Identity:          identity,
			DisplayName:       displayName,
			RoomName:          ch.RoomName(),
			Metadata:          in.Metadata,
			Attributes:        attrs,
			CanPublish:        canPublish,
			CanSubscribe:      canSubscribe,
			CanPublishData:    canPublishData,
			CanPublishSources: canPublishSources,
		})
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		// Never record raw JWTs, previous_token, or channel password in events or audit logs.
		eventLog.Record("token_refreshed", ch.ID, map[string]any{
			"channel_id":   ch.ID,
			"room_name":    res.RoomName,
			"identity":     res.Identity,
			"e2ee_enabled": ch.E2EEEnabled,
			"source":       "mcp",
		})
		ttlSeconds := res.TTLSeconds
		if ttlSeconds <= 0 {
			serverTime := res.IssuedAt.UTC()
			if serverTime.IsZero() {
				serverTime = time.Now().UTC()
			}
			if !res.ExpiresAt.IsZero() {
				if delta := int64(res.ExpiresAt.UTC().Sub(serverTime).Round(time.Second) / time.Second); delta > 0 {
					ttlSeconds = delta
				}
			}
			if ttlSeconds <= 0 && cfg.TokenTTL > 0 {
				ttlSeconds = int64(cfg.TokenTTL / time.Second)
			}
		}
		audioProfile := channel.EffectiveAudioProfile(ch.AudioProfile)
		audioPreset := audioProfile.Preset()
		return ToolJSONResult(map[string]any{
			"url":               stripURLUserinfo(cfg.LiveKitURL),
			"token":             res.Token,
			"channel_id":        ch.ID,
			"room_name":         res.RoomName,
			"identity":          res.Identity,
			"display_name":      res.DisplayName,
			"audio_profile":     audioProfile,
			"audio_preset":      audioPreset,
			"e2ee_enabled":      ch.E2EEEnabled,
			"e2ee_mode":         ch.E2EEMode,
			"expires_at":        res.ExpiresAt,
			"token_ttl_seconds": ttlSeconds,
		})
	})

	// 2. get_channel_live (core)
	srv.RegisterTool(Tool{
		Name:        "get_channel_live",
		Description: "Return sanitized active live streams metadata for a channel. Strictly omits WHIP stream keys, private ingest URLs, and URL credentials.",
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
		ch, err := store.Get(strings.TrimSpace(in.ChannelID))
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.ListChannelLive != nil {
			raw := deps.ListChannelLive(ch.ID)
			if raw != nil {
				return ToolJSONResult(sanitizeLivePayload(raw))
			}
		}
		streams := fallbackChannelLiveStreams(deps.PresenceTracker, ch)
		return ToolJSONResult(map[string]any{
			"channel_id":     ch.ID,
			"room_name":      ch.RoomName(),
			"e2ee_enabled":   ch.E2EEEnabled,
			"whip_available": false,
			"active_count":   len(streams),
			"streams":        streams,
		})
	})
}

// registerMumboOpsAdminTools registers the 7 admin-gated operational MCP tools.
// Must ONLY be called when cfg.MCPAllowAdminTools == true.
func registerMumboOpsAdminTools(
	srv *Server,
	cfg config.Config,
	store *channel.Store,
	eventLog *events.Log,
) {
	// 1. list_live_sessions (admin-gated)
	srv.RegisterTool(Tool{
		Name:        "list_live_sessions",
		Description: "List all active live/WHIP sessions across channels with optional channel_id or room_name filter. Strictly omits WHIP stream keys and private ingest URLs.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"properties": map[string]any{
				"channel_id": map[string]any{"type": "string"},
				"room_name":  map[string]any{"type": "string"},
			},
		},
	}, func(_ context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			ChannelID string `json:"channel_id"`
			RoomName  string `json:"room_name"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		channelFilter := strings.TrimSpace(in.ChannelID)
		roomFilter := strings.TrimSpace(in.RoomName)
		if roomFilter != "" && livekit.IsLoopbackRoom(roomFilter) {
			return ToolJSONResult(map[string]any{"items": []any{}})
		}
		deps := srv.dependencies()
		if deps.ListAllLive != nil {
			raw := deps.ListAllLive()
			items := extractAndFilterLiveItems(raw, channelFilter, roomFilter)
			return ToolJSONResult(map[string]any{"items": items})
		}
		items := fallbackAllLiveStreams(deps.PresenceTracker, store, channelFilter, roomFilter)
		return ToolJSONResult(map[string]any{"items": items})
	})

	// 2. get_participant_stats (admin-gated)
	srv.RegisterTool(Tool{
		Name:        "get_participant_stats",
		Description: "Fetch live RTC track and permission stats for a single participant in a LiveKit room. Omits IP addresses and tokens.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"room_name", "identity"},
			"properties": map[string]any{
				"room_name": map[string]any{"type": "string", "minLength": 1},
				"identity":  map[string]any{"type": "string", "minLength": 1},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			RoomName string `json:"room_name"`
			Identity string `json:"identity"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		roomName := strings.TrimSpace(in.RoomName)
		identity := strings.TrimSpace(in.Identity)
		if roomName == "" || identity == "" {
			return ToolErrorResult("room_name and identity are required"), nil
		}
		deps := srv.dependencies()
		if deps.Rooms == nil {
			return ToolErrorResult("livekit_unavailable: room manager is not configured"), nil
		}
		inspector, ok := deps.Rooms.(livekit.ParticipantInspector)
		if !ok {
			return ToolErrorResult("livekit_unavailable: participant inspector is not configured"), nil
		}
		callCtx, cancel := context.WithTimeout(ctx, mcpRoomCallTimeout)
		defer cancel()
		stats, err := inspector.GetParticipant(callCtx, roomName, identity)
		if err != nil {
			if errors.Is(err, livekit.ErrParticipantNotFound) || errors.Is(err, livekit.ErrRoomNotFound) {
				return ToolErrorResult("participant_not_found: participant not found in live room"), nil
			}
			return ToolErrorResult("livekit_error: participant stats request failed"), nil
		}
		if stats == nil {
			return ToolErrorResult("participant_not_found: participant not found in live room"), nil
		}
		resp := *stats
		if resp.Tracks == nil {
			resp.Tracks = []livekit.TrackStatsSnapshot{}
		}
		resp.JoinedAt = resp.JoinedAt.UTC()
		return ToolJSONResult(resp)
	})

	// 3. get_attachment_stats (admin-gated)
	srv.RegisterTool(Tool{
		Name:        "get_attachment_stats",
		Description: "Return aggregate, privacy-safe attachment storage statistics. Never exposes S3 credentials, object keys, filesystem paths, or DM identities.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"properties":           map[string]any{},
		},
	}, func(ctx context.Context, _ json.RawMessage) (CallToolResult, error) {
		deps := srv.dependencies()
		return ToolJSONResult(collectRedactedAttachmentStats(ctx, cfg, deps))
	})

	// 4. delete_attachment (admin-gated)
	srv.RegisterTool(Tool{
		Name:        "delete_attachment",
		Description: "Delete an attachment by ID for moderation takedown with privacy-safe audit logging (omits DM participant identities and message references).",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"id"},
			"properties": map[string]any{
				"id":     map[string]any{"type": "string", "minLength": 1},
				"reason": map[string]any{"type": "string", "maxLength": mcpMaxReasonLength},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			ID     string `json:"id"`
			Reason string `json:"reason"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		id := strings.TrimSpace(in.ID)
		if !attachments.IsValidID(id) {
			return ToolErrorResult("invalid_attachment_id: invalid attachment id"), nil
		}
		deps := srv.dependencies()
		if deps.Attachments == nil {
			return ToolErrorResult("attachment_not_found: attachment not found"), nil
		}
		meta, err := deps.Attachments.GetMetadata(ctx, id)
		if err != nil {
			switch {
			case errors.Is(err, attachments.ErrInvalidID):
				return ToolErrorResult("invalid_attachment_id: invalid attachment id"), nil
			case errors.Is(err, attachments.ErrExpired):
				return ToolErrorResult("attachment_expired: attachment has expired"), nil
			case errors.Is(err, attachments.ErrNotFound):
				return ToolErrorResult("attachment_not_found: attachment not found"), nil
			default:
				return ToolErrorResult("internal_error: failed to load attachment metadata"), nil
			}
		}
		if err := deps.Attachments.Delete(ctx, id); err != nil {
			return ToolErrorResult("internal_error: failed to delete attachment"), nil
		}
		reason := strings.TrimSpace(in.Reason)
		scope := string(meta.Scope)
		if scope == "" {
			scope = "unbound"
		}
		// Privacy-safe audit & event metadata: omit DM identities and message references.
		auditMeta := map[string]any{
			"mime_type":  meta.MIMEType,
			"size_bytes": meta.SizeBytes,
			"scope":      scope,
			"referenced": meta.Referenced,
			"encrypted":  meta.Encrypted,
			"source":     "mcp",
		}
		eventData := map[string]any{
			"attachment_id": id,
			"scope":         scope,
			"mime_type":     meta.MIMEType,
			"size_bytes":    meta.SizeBytes,
			"referenced":    meta.Referenced,
			"encrypted":     meta.Encrypted,
			"source":        "mcp",
		}
		if meta.Scope != attachments.ScopeDirect && meta.ChannelID != "" {
			auditMeta["channel_id"] = meta.ChannelID
			eventData["channel_id"] = meta.ChannelID
		}
		recordMCPAudit(ctx, deps.Audit, "admin.attachment.delete", id, reason, "success", auditMeta)
		eventLog.Record("attachment_deleted", id, eventData)
		return ToolJSONResult(map[string]any{
			"id":      id,
			"deleted": true,
		})
	})

	// 5. get_retention_policy (admin-gated)
	srv.RegisterTool(Tool{
		Name:        "get_retention_policy",
		Description: "Return the effective message and attachment retention TTLs, bounds, cleanup intervals, and last sweep summary.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"properties":           map[string]any{},
		},
	}, func(ctx context.Context, _ json.RawMessage) (CallToolResult, error) {
		deps := srv.dependencies()
		resp, err := buildMCPRetentionSnapshot(ctx, cfg, deps)
		if err != nil {
			return ToolErrorResult("internal_error: failed to load retention policy"), nil
		}
		return ToolJSONResult(resp)
	})

	// 6. update_retention_policy (admin-gated)
	srv.RegisterTool(Tool{
		Name:        "update_retention_policy",
		Description: "Update persisted message and/or attachment retention TTLs (within configured bounds) and propagate changes to active stores and sweep coordinator.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"properties": map[string]any{
				"message_retention_seconds":    map[string]any{"type": "integer", "minimum": int64(config.MinRetentionTTL / time.Second)},
				"attachment_retention_seconds": map[string]any{"type": "integer", "minimum": int64(config.MinRetentionTTL / time.Second)},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			MessageRetentionSeconds    *int64 `json:"message_retention_seconds"`
			AttachmentRetentionSeconds *int64 `json:"attachment_retention_seconds"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		if in.MessageRetentionSeconds == nil && in.AttachmentRetentionSeconds == nil {
			return ToolErrorResult("invalid_retention_ttl: at least one of message_retention_seconds or attachment_retention_seconds is required"), nil
		}
		deps := srv.dependencies()
		if deps.Retention == nil {
			return ToolErrorResult("retention_unavailable: retention store is not configured"), nil
		}
		current, err := resolveMCPRetentionPolicy(ctx, cfg, deps)
		if err != nil {
			return ToolErrorResult("internal_error: failed to load retention policy"), nil
		}
		minSecs := int64(config.MinRetentionTTL / time.Second)
		maxSecs := int64(current.maxTTL / time.Second)
		nextMsgTTL := current.msgTTL
		nextAttTTL := current.attTTL
		if in.MessageRetentionSeconds != nil {
			secs := *in.MessageRetentionSeconds
			if secs < minSecs || secs > maxSecs {
				return ToolErrorResult("invalid_retention_ttl: message_retention_seconds must be within [min_retention_seconds, max_retention_seconds]"), nil
			}
			nextMsgTTL = time.Duration(secs) * time.Second
		}
		if in.AttachmentRetentionSeconds != nil {
			secs := *in.AttachmentRetentionSeconds
			if secs < minSecs || secs > maxSecs {
				return ToolErrorResult("invalid_retention_ttl: attachment_retention_seconds must be within [min_retention_seconds, max_retention_seconds]"), nil
			}
			nextAttTTL = time.Duration(secs) * time.Second
		}
		updated, err := deps.Retention.Update(ctx, nextMsgTTL, nextAttTTL, "mcp")
		if err != nil {
			if errors.Is(err, retention.ErrInvalidTTL) {
				return ToolErrorResult(fmt.Sprintf("invalid_retention_ttl: %s", err.Error())), nil
			}
			return ToolErrorResult("internal_error: failed to save retention policy"), nil
		}
		if ctrl, ok := deps.Attachments.(attachments.RetentionController); ok {
			ctrl.SetRetentionTTL(updated.AttachmentRetentionTTL)
		}
		if deps.RetentionCoord != nil {
			deps.RetentionCoord.SetTTLs(updated.MessageRetentionTTL, updated.AttachmentRetentionTTL)
		}
		msgSecs := int64(updated.MessageRetentionTTL / time.Second)
		attSecs := int64(updated.AttachmentRetentionTTL / time.Second)
		recordMCPAudit(ctx, deps.Audit, "admin.retention.update", "retention_policy", "", "success", map[string]any{
			"message_retention_seconds":    msgSecs,
			"attachment_retention_seconds": attSecs,
			"source":                       updated.Source,
		})
		eventLog.Record("retention_policy_updated", "retention_policy", map[string]any{
			"message_retention_seconds":    msgSecs,
			"attachment_retention_seconds": attSecs,
			"source":                       "mcp",
		})
		updatedAt := updated.UpdatedAt.UTC()
		return ToolJSONResult(formatMCPRetentionResponse(cfg, deps, resolvedMCPRetention{
			msgTTL:    updated.MessageRetentionTTL,
			attTTL:    updated.AttachmentRetentionTTL,
			maxTTL:    current.maxTTL,
			source:    updated.Source,
			updatedAt: &updatedAt,
			updatedBy: updated.UpdatedBy,
		}))
	})

	// 7. run_retention_sweep (admin-gated)
	srv.RegisterTool(Tool{
		Name:        "run_retention_sweep",
		Description: "Trigger an immediate retention sweep across expired messages and orphan/expired attachments, recording aggregate audit counts only.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"properties":           map[string]any{},
		},
	}, func(ctx context.Context, _ json.RawMessage) (CallToolResult, error) {
		deps := srv.dependencies()
		if deps.RetentionCoord == nil {
			return ToolErrorResult("retention_unavailable: retention coordinator is not configured"), nil
		}
		res, err := deps.RetentionCoord.Sweep(ctx)
		if err != nil {
			recordMCPAudit(ctx, deps.Audit, "admin.retention.sweep", "retention_policy", "sweep_error", "error", map[string]any{
				"purged_messages":    res.PurgedMessages,
				"purged_attachments": res.PurgedAttachments,
				"freed_bytes":        res.FreedBytes,
			})
			return ToolErrorResult("internal_error: retention sweep failed"), nil
		}
		sweptAt := res.SweptAt.UTC()
		recordMCPAudit(ctx, deps.Audit, "admin.retention.sweep", "retention_policy", "", "success", map[string]any{
			"purged_messages":    res.PurgedMessages,
			"purged_attachments": res.PurgedAttachments,
			"freed_bytes":        res.FreedBytes,
			"swept_at":           sweptAt.Format(time.RFC3339Nano),
		})
		eventLog.Record("retention_sweep_completed", "retention_policy", map[string]any{
			"purged_messages":    res.PurgedMessages,
			"purged_attachments": res.PurgedAttachments,
			"freed_bytes":        res.FreedBytes,
			"source":             "mcp",
		})
		return ToolJSONResult(map[string]any{
			"purged_messages":    res.PurgedMessages,
			"purged_attachments": res.PurgedAttachments,
			"freed_bytes":        res.FreedBytes,
			"swept_at":           sweptAt,
		})
	})
}

// registerMumboOpsAdminResources registers the admin-gated retention resource.
// Must ONLY be called when cfg.MCPAllowAdminTools == true.
func registerMumboOpsAdminResources(srv *Server, cfg config.Config) {
	const uri = "mumbo://server/retention"
	srv.RegisterResource(Resource{
		URI:         uri,
		Name:        "Retention & Attachments",
		Description: "Effective retention policy, last sweep summary, and redacted attachment storage statistics.",
		MimeType:    "application/json",
	}, func(ctx context.Context) (ResourceContents, error) {
		deps := srv.dependencies()
		policyView, err := buildMCPRetentionSnapshot(ctx, cfg, deps)
		if err != nil {
			policyView = map[string]any{"error": "failed to load retention policy"}
		}
		attStats := collectRedactedAttachmentStats(ctx, cfg, deps)
		payload := map[string]any{
			"policy":      policyView,
			"attachments": attStats,
		}
		raw, err := json.MarshalIndent(payload, "", "  ")
		if err != nil {
			return ResourceContents{}, err
		}
		return ResourceContents{URI: uri, MimeType: "application/json", Text: string(raw)}, nil
	})
}

type resolvedMCPRetention struct {
	msgTTL    time.Duration
	attTTL    time.Duration
	maxTTL    time.Duration
	source    string
	updatedAt *time.Time
	updatedBy string
}

func retentionMaxTTLFromConfig(cfg config.Config) time.Duration {
	if cfg.RetentionMaxTTL >= config.MinRetentionTTL {
		return cfg.RetentionMaxTTL
	}
	return config.DefaultRetentionMaxTTL
}

func resolveMCPRetentionPolicy(ctx context.Context, cfg config.Config, deps Dependencies) (resolvedMCPRetention, error) {
	maxTTL := retentionMaxTTLFromConfig(cfg)
	msgTTL := cfg.MessageRetentionTTL
	if msgTTL <= 0 {
		msgTTL = config.DefaultMessageRetentionTTL
	}
	msgTTL, _ = retention.ClampTTL(msgTTL, config.MinRetentionTTL, maxTTL)
	attTTL := cfg.AttachmentRetentionTTL
	if attTTL <= 0 {
		attTTL = config.DefaultAttachmentRetentionTTL
	}
	attTTL, _ = retention.ClampTTL(attTTL, config.MinRetentionTTL, maxTTL)

	source := "default"
	if cfg.FieldSource("MUMBO_MESSAGE_RETENTION_TTL") == "env" || cfg.FieldSource("MUMBO_ATTACHMENT_RETENTION_TTL") == "env" {
		source = "env"
	}

	res := resolvedMCPRetention{
		msgTTL: msgTTL,
		attTTL: attTTL,
		maxTTL: maxTTL,
		source: source,
	}
	if deps.Retention != nil {
		p, found, err := deps.Retention.Get(ctx)
		if err != nil {
			return resolvedMCPRetention{}, err
		}
		if found {
			res.msgTTL, _ = retention.ClampTTL(p.MessageRetentionTTL, config.MinRetentionTTL, maxTTL)
			res.attTTL, _ = retention.ClampTTL(p.AttachmentRetentionTTL, config.MinRetentionTTL, maxTTL)
			src := strings.TrimSpace(p.Source)
			if src == "" {
				src = "persisted"
			}
			res.source = src
			if !p.UpdatedAt.IsZero() {
				ts := p.UpdatedAt.UTC()
				res.updatedAt = &ts
			}
			res.updatedBy = p.UpdatedBy
		}
	}
	return res, nil
}

func formatMCPRetentionResponse(cfg config.Config, deps Dependencies, p resolvedMCPRetention) map[string]any {
	var lastSweep any
	if deps.RetentionCoord != nil {
		if ls := deps.RetentionCoord.LastSweep(); ls != nil {
			lastSweep = map[string]any{
				"purged_messages":    ls.PurgedMessages,
				"purged_attachments": ls.PurgedAttachments,
				"freed_bytes":        ls.FreedBytes,
				"swept_at":           ls.SweptAt.UTC(),
			}
		}
	}
	out := map[string]any{
		"message_retention_seconds":           int64(p.msgTTL / time.Second),
		"attachment_retention_seconds":        int64(p.attTTL / time.Second),
		"min_retention_seconds":               int64(config.MinRetentionTTL / time.Second),
		"max_retention_seconds":               int64(p.maxTTL / time.Second),
		"message_cleanup_interval_seconds":    int64(cfg.MessageCleanupInterval / time.Second),
		"attachment_cleanup_interval_seconds": int64(cfg.AttachmentCleanupInterval / time.Second),
		"source":                              p.source,
		"last_sweep":                          lastSweep,
	}
	if p.updatedAt != nil {
		out["updated_at"] = p.updatedAt
	}
	if p.updatedBy != "" {
		out["updated_by"] = p.updatedBy
	}
	return out
}

func buildMCPRetentionSnapshot(ctx context.Context, cfg config.Config, deps Dependencies) (map[string]any, error) {
	p, err := resolveMCPRetentionPolicy(ctx, cfg, deps)
	if err != nil {
		return nil, err
	}
	return formatMCPRetentionResponse(cfg, deps, p), nil
}

func collectRedactedAttachmentStats(ctx context.Context, cfg config.Config, deps Dependencies) attachments.Stats {
	empty := func(backend string) attachments.Stats {
		return attachments.Stats{
			Backend:          backend,
			MaxTotalBytes:    cfg.AttachmentMaxTotalBytes,
			MaxUploaderBytes: cfg.AttachmentMaxUploaderBytes,
			ByMIMEType:       map[string]int64{},
			BytesByMIMEType:  map[string]int64{},
			ByScope: map[string]int64{
				string(attachments.ScopeChannel): 0,
				string(attachments.ScopeTree):    0,
				string(attachments.ScopeDirect):  0,
				"unbound":                        0,
			},
		}
	}
	if deps.Attachments == nil {
		return empty("none")
	}
	provider, ok := deps.Attachments.(attachments.StatsProvider)
	if !ok {
		return empty("unknown")
	}
	stats, err := provider.Stats(ctx)
	if err != nil {
		return empty("unavailable")
	}
	stats.Backend = stripURLUserinfo(stats.Backend)
	if stats.ByMIMEType == nil {
		stats.ByMIMEType = map[string]int64{}
	}
	if stats.BytesByMIMEType == nil {
		stats.BytesByMIMEType = map[string]int64{}
	}
	if stats.ByScope == nil {
		stats.ByScope = map[string]int64{}
	}
	return stats
}

func fallbackChannelLiveStreams(tracker *presence.Tracker, ch channel.Channel) []presence.LiveStream {
	if tracker == nil {
		return []presence.LiveStream{}
	}
	seen := make(map[string]presence.LiveStream)
	for _, room := range []string{ch.RoomName(), ch.LiveRoomName()} {
		if livekit.IsLoopbackRoom(room) {
			continue
		}
		for _, st := range tracker.ListLiveStreams(room) {
			if st.ChannelID == "" {
				st.ChannelID = ch.ID
			}
			key := st.RoomName + "\x00" + st.StreamID
			seen[key] = st
		}
	}
	out := make([]presence.LiveStream, 0, len(seen))
	for _, st := range seen {
		out = append(out, st)
	}
	return out
}

func fallbackAllLiveStreams(tracker *presence.Tracker, store *channel.Store, channelFilter, roomFilter string) []presence.LiveStream {
	if tracker == nil {
		return []presence.LiveStream{}
	}
	out := make([]presence.LiveStream, 0)
	for _, st := range tracker.ListLiveStreams(roomFilter) {
		if livekit.IsLoopbackRoom(st.RoomName) {
			continue
		}
		if st.ChannelID == "" && store != nil {
			if ch, ok := store.GetByRoomName(st.RoomName); ok {
				st.ChannelID = ch.ID
			}
		}
		if channelFilter != "" && st.ChannelID != channelFilter {
			continue
		}
		out = append(out, st)
	}
	return out
}

func isSensitiveLiveKey(k string) bool {
	lower := strings.ToLower(strings.TrimSpace(k))
	if lower == "has_stream_key" || lower == "whip_available" {
		return false
	}
	switch lower {
	case "stream_key", "whip_stream_key", "rtmp_stream_key",
		"whip_url", "rtmp_url", "ingest_url", "private_ingest_url",
		"private_url", "ingest_endpoint", "secret", "api_secret",
		"api_key", "access_key", "secret_access_key", "token",
		"password", "authorization":
		return true
	}
	return strings.HasSuffix(lower, "_stream_key") ||
		strings.HasSuffix(lower, "_ingest_url") ||
		strings.HasSuffix(lower, "_secret")
}

func stripURLUserinfo(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if !strings.Contains(trimmed, "://") {
		return raw
	}
	u, err := url.Parse(trimmed)
	if err != nil || u.User == nil {
		return raw
	}
	u.User = nil
	return u.String()
}

func sanitizeLiveValue(v any) any {
	switch val := v.(type) {
	case map[string]any:
		out := make(map[string]any, len(val))
		for k, item := range val {
			if isSensitiveLiveKey(k) {
				continue
			}
			out[k] = sanitizeLiveValue(item)
		}
		return out
	case []any:
		out := make([]any, len(val))
		for i, item := range val {
			out[i] = sanitizeLiveValue(item)
		}
		return out
	case string:
		return stripURLUserinfo(val)
	default:
		return v
	}
}

func sanitizeLivePayload(raw any) any {
	b, err := json.Marshal(raw)
	if err != nil {
		return map[string]any{}
	}
	var generic any
	if err := json.Unmarshal(b, &generic); err != nil {
		return map[string]any{}
	}
	return sanitizeLiveValue(generic)
}

func extractAndFilterLiveItems(raw any, channelFilter, roomFilter string) []any {
	sanitized := sanitizeLivePayload(raw)
	var list []any
	switch val := sanitized.(type) {
	case []any:
		list = val
	case map[string]any:
		if items, ok := val["items"].([]any); ok {
			list = items
		} else if streams, ok := val["streams"].([]any); ok {
			list = streams
		}
	}
	out := make([]any, 0, len(list))
	for _, item := range list {
		if m, ok := item.(map[string]any); ok {
			rn, _ := m["room_name"].(string)
			cid, _ := m["channel_id"].(string)
			if livekit.IsLoopbackRoom(rn) {
				continue
			}
			if channelFilter != "" && cid != channelFilter {
				continue
			}
			if roomFilter != "" && rn != roomFilter {
				continue
			}
		}
		out = append(out, item)
	}
	return out
}
