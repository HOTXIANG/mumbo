package mcp

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/url"
	"runtime"
	"sort"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/mumbo-org/mumbo/server/internal/acl"
	"github.com/mumbo-org/mumbo/server/internal/audit"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/observability"
	"github.com/mumbo-org/mumbo/server/internal/policy"
	"github.com/mumbo-org/mumbo/server/internal/presence"
)

const (
	mcpRoomCallTimeout      = 5 * time.Second
	mcpRPCSwitchTimeout     = 6 * time.Second
	mcpMaxReasonLength      = 256
	mcpRecordingMetadataKey = "mumbo.recording"
)

func registerMumboAdminTools(
	srv *Server,
	cfg config.Config,
	store *channel.Store,
	minter livekit.TokenMinter,
	eventLog *events.Log,
	mcpPresence *events.PresenceStore,
	_ func() map[string]any,
) {
	// 1. update_channel
	srv.RegisterTool(Tool{
		Name:        "update_channel",
		Description: "Partially update a channel's metadata, parent, position, capacity, temporary flag, password, audio profile, media ACLs, or E2EE setting.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"id"},
			"properties": map[string]any{
				"id":                 map[string]any{"type": "string", "minLength": 1},
				"parent_id":          map[string]any{"type": "string"},
				"name":               map[string]any{"type": "string", "minLength": 1, "maxLength": channel.MaxNameLength},
				"description":        map[string]any{"type": "string", "maxLength": channel.MaxDescriptionLength},
				"position":           map[string]any{"type": "integer", "minimum": 0},
				"max_users":          map[string]any{"type": "integer", "minimum": 0},
				"temporary":          map[string]any{"type": "boolean"},
				"password":           map[string]any{"type": "string", "maxLength": channel.MaxPasswordLength},
				"clear_password":     map[string]any{"type": "boolean"},
				"audio_profile":      map[string]any{"type": "string", "enum": []string{"voice", "low_bandwidth", "music_hifi"}},
				"allow_screen_share": map[string]any{"type": "boolean"},
				"allow_video":        map[string]any{"type": "boolean"},
				"voice_node_id":      map[string]any{"type": "string"},
				"stream_node_id":     map[string]any{"type": "string"},
				"e2ee_enabled":       map[string]any{"type": "boolean"},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			ID               string  `json:"id"`
			ParentID         *string `json:"parent_id"`
			Name             *string `json:"name"`
			Description      *string `json:"description"`
			Position         *int    `json:"position"`
			MaxUsers         *int    `json:"max_users"`
			Temporary        *bool   `json:"temporary"`
			Password         *string `json:"password"`
			ClearPassword    *bool   `json:"clear_password"`
			AudioProfile     *string `json:"audio_profile"`
			AllowScreenShare *bool   `json:"allow_screen_share"`
			AllowVideo       *bool   `json:"allow_video"`
			VoiceNodeID      *string `json:"voice_node_id"`
			StreamNodeID     *string `json:"stream_node_id"`
			E2EEEnabled      *bool   `json:"e2ee_enabled"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		id := strings.TrimSpace(in.ID)
		if id == "" {
			return ToolErrorResult("id is required"), nil
		}
		deps := srv.dependencies()
		if in.VoiceNodeID != nil || in.StreamNodeID != nil {
			var vid, sid string
			if in.VoiceNodeID != nil {
				vid = *in.VoiceNodeID
			}
			if in.StreamNodeID != nil {
				sid = *in.StreamNodeID
			}
			if strings.TrimSpace(vid) != "" || strings.TrimSpace(sid) != "" {
				if deps.Nodes == nil {
					return ToolErrorResult("node_not_found: media node registry is not configured"), nil
				}
				if err := deps.Nodes.ValidateChannelBinding(vid, sid); err != nil {
					return ToolErrorResult(err.Error()), nil
				}
			}
		}
		updated, err := store.Update(id, channel.UpdateRequest{
			ParentID:         in.ParentID,
			Name:             in.Name,
			Description:      in.Description,
			Position:         in.Position,
			MaxUsers:         in.MaxUsers,
			Temporary:        in.Temporary,
			Password:         in.Password,
			ClearPassword:    in.ClearPassword,
			AudioProfile:     in.AudioProfile,
			AllowScreenShare: in.AllowScreenShare,
			AllowVideo:       in.AllowVideo,
			VoiceNodeID:      in.VoiceNodeID,
			StreamNodeID:     in.StreamNodeID,
			E2EEEnabled:      in.E2EEEnabled,
		})
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		eventLog.Record("channel_updated", updated.ID, map[string]any{
			"channel_id":   updated.ID,
			"room_name":    updated.RoomName(),
			"temporary":    updated.Temporary,
			"has_password": updated.HasPassword,
			"e2ee_enabled": updated.E2EEEnabled,
			"source":       "mcp",
		})
		recordMCPAudit(ctx, deps.Audit, "channel_updated", updated.ID, "", "success", map[string]any{
			"room_name":    updated.RoomName(),
			"has_password": updated.HasPassword,
			"source":       "mcp",
		})
		return ToolJSONResult(updated)
	})

	// 2. mint_privileged_token
	srv.RegisterTool(Tool{
		Name:        "mint_privileged_token",
		Description: "Mint a fine-grained LiveKit join token with explicit VideoGrant overrides, attributes, or hidden/agent/recorder flags. Rejects agent/recorder grants on E2EE channels.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"channel_id", "identity"},
			"properties": map[string]any{
				"channel_id":              map[string]any{"type": "string", "minLength": 1},
				"identity":                map[string]any{"type": "string", "minLength": 1, "maxLength": maxIdentityLength},
				"display_name":            map[string]any{"type": "string", "maxLength": maxDisplayNameLen},
				"metadata":                map[string]any{"type": "string", "maxLength": maxMetadataLength},
				"attributes":              map[string]any{"type": "object", "additionalProperties": map[string]any{"type": "string"}},
				"can_publish":             map[string]any{"type": "boolean"},
				"can_subscribe":           map[string]any{"type": "boolean"},
				"can_publish_data":        map[string]any{"type": "boolean"},
				"can_publish_sources":     map[string]any{"type": "array", "items": map[string]any{"type": "string"}},
				"can_update_own_metadata": map[string]any{"type": "boolean"},
				"can_subscribe_metrics":   map[string]any{"type": "boolean"},
				"hidden":                  map[string]any{"type": "boolean"},
				"agent":                   map[string]any{"type": "boolean"},
				"recorder":                map[string]any{"type": "boolean"},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			ChannelID            string            `json:"channel_id"`
			Identity             string            `json:"identity"`
			DisplayName          string            `json:"display_name"`
			Metadata             string            `json:"metadata"`
			Attributes           map[string]string `json:"attributes"`
			CanPublish           *bool             `json:"can_publish"`
			CanSubscribe         *bool             `json:"can_subscribe"`
			CanPublishData       *bool             `json:"can_publish_data"`
			CanPublishSources    []string          `json:"can_publish_sources"`
			CanUpdateOwnMetadata *bool             `json:"can_update_own_metadata"`
			CanSubscribeMetrics  *bool             `json:"can_subscribe_metrics"`
			Hidden               bool              `json:"hidden"`
			Agent                bool              `json:"agent"`
			Recorder             bool              `json:"recorder"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		ch, err := store.Get(in.ChannelID)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		if ch.E2EEEnabled && (in.Agent || in.Recorder) {
			return ToolErrorResult("e2ee_incompatible_grant: agent and recorder tokens cannot join E2EE-enabled channels"), nil
		}
		identity := strings.TrimSpace(in.Identity)
		if identity == "" || utf8.RuneCountInString(identity) > maxIdentityLength {
			return ToolErrorResult("identity is required and must be at most 128 characters"), nil
		}
		if livekit.IsMixerIdentity(identity) {
			return ToolErrorResult("reserved_identity: identity is reserved for the server audio mixer"), nil
		}
		if utf8.RuneCountInString(strings.TrimSpace(in.DisplayName)) > maxDisplayNameLen {
			return ToolErrorResult("display_name exceeds maximum length"), nil
		}
		if err := livekit.ValidateMetadata(in.Metadata); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		attrs, err := livekit.ValidateAttributes(in.Attributes)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		sources, err := livekit.NormalizePublishSources(in.CanPublishSources)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		if minter == nil {
			return ToolErrorResult("token minter is not configured"), nil
		}
		res, err := minter.MintJoinToken(livekit.TokenRequest{
			Identity:             identity,
			DisplayName:          strings.TrimSpace(in.DisplayName),
			RoomName:             ch.RoomName(),
			Metadata:             in.Metadata,
			Attributes:           attrs,
			CanPublish:           in.CanPublish,
			CanSubscribe:         in.CanSubscribe,
			CanPublishData:       in.CanPublishData,
			CanPublishSources:    sources,
			CanUpdateOwnMetadata: in.CanUpdateOwnMetadata,
			CanSubscribeMetrics:  in.CanSubscribeMetrics,
			Hidden:               in.Hidden,
			Agent:                in.Agent,
			Recorder:             in.Recorder,
		})
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		// Never record raw JWTs in events or audit logs.
		eventLog.Record("privileged_token_minted", ch.ID, map[string]any{
			"channel_id": ch.ID,
			"room_name":  res.RoomName,
			"identity":   res.Identity,
			"hidden":     in.Hidden,
			"agent":      in.Agent,
			"recorder":   in.Recorder,
			"source":     "mcp",
		})
		recordMCPAudit(ctx, deps.Audit, "privileged_token_minted", res.Identity, "", "success", map[string]any{
			"channel_id": ch.ID,
			"room_name":  res.RoomName,
			"hidden":     in.Hidden,
			"agent":      in.Agent,
			"recorder":   in.Recorder,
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

	// 3. list_rooms
	srv.RegisterTool(Tool{
		Name:        "list_rooms",
		Description: "List configured channels combined with cached presence and live LiveKit room snapshots.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"properties":           map[string]any{},
		},
	}, func(ctx context.Context, _ json.RawMessage) (CallToolResult, error) {
		type roomSummary struct {
			RoomName        string     `json:"room_name"`
			ChannelID       string     `json:"channel_id,omitempty"`
			ChannelName     string     `json:"channel_name,omitempty"`
			NumParticipants int        `json:"num_participants"`
			MaxParticipants int        `json:"max_participants"`
			Active          bool       `json:"active"`
			Metadata        string     `json:"metadata,omitempty"`
			StartedAt       *time.Time `json:"started_at,omitempty"`
		}
		byRoom := make(map[string]*roomSummary)
		for _, ch := range store.List() {
			byRoom[ch.RoomName()] = &roomSummary{
				RoomName:        ch.RoomName(),
				ChannelID:       ch.ID,
				ChannelName:     ch.Name,
				MaxParticipants: ch.MaxUsers,
			}
		}
		for _, rp := range mcpPresence.Snapshot() {
			if livekit.IsLoopbackRoom(rp.RoomName) {
				continue
			}
			entry, ok := byRoom[rp.RoomName]
			if !ok {
				entry = &roomSummary{RoomName: rp.RoomName}
				byRoom[rp.RoomName] = entry
			}
			entry.Active = true
			entry.NumParticipants = len(rp.Participants)
			if !rp.StartedAt.IsZero() {
				ts := rp.StartedAt.UTC()
				entry.StartedAt = &ts
			}
		}
		deps := srv.dependencies()
		source := "cached_presence"
		stale := false
		if deps.Rooms != nil {
			callCtx, cancel := context.WithTimeout(ctx, mcpRoomCallTimeout)
			liveRooms, err := deps.Rooms.ListRooms(callCtx)
			cancel()
			if err != nil {
				stale = true
			} else {
				source = "livekit_poll"
				liveNames := make(map[string]struct{}, len(liveRooms))
				for _, lr := range liveRooms {
					rn := strings.TrimSpace(lr.Name)
					if rn == "" || livekit.IsLoopbackRoom(rn) {
						continue
					}
					liveNames[rn] = struct{}{}
					entry, ok := byRoom[rn]
					if !ok {
						entry = &roomSummary{RoomName: rn}
						byRoom[rn] = entry
					}
					entry.Active = true
					entry.NumParticipants = int(lr.NumParticipants)
					entry.Metadata = lr.Metadata
					if lr.MaxParticipants > 0 {
						entry.MaxParticipants = int(lr.MaxParticipants)
					}
				}
				for rn, entry := range byRoom {
					if _, ok := liveNames[rn]; !ok {
						entry.Active = false
						entry.NumParticipants = 0
					}
				}
			}
		}
		rooms := make([]roomSummary, 0, len(byRoom))
		activeCount := 0
		totalUsers := 0
		for _, entry := range byRoom {
			if entry.Active {
				activeCount++
				totalUsers += entry.NumParticipants
			}
			rooms = append(rooms, *entry)
		}
		sort.Slice(rooms, func(i, j int) bool { return rooms[i].RoomName < rooms[j].RoomName })
		return ToolJSONResult(map[string]any{
			"rooms":        rooms,
			"active_count": activeCount,
			"total_users":  totalUsers,
			"source":       source,
			"stale":        stale,
		})
	})

	// 4. list_room_participants
	srv.RegisterTool(Tool{
		Name:        "list_room_participants",
		Description: "List participants in a specific LiveKit room from live SFU state or cached presence with moderation flags.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"room_name"},
			"properties": map[string]any{
				"room_name": map[string]any{"type": "string", "minLength": 1},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			RoomName string `json:"room_name"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		roomName := strings.TrimSpace(in.RoomName)
		if roomName == "" {
			return ToolErrorResult("room_name is required"), nil
		}
		deps := srv.dependencies()
		type participantSummary struct {
			Identity             string            `json:"identity"`
			DisplayName          string            `json:"display_name"`
			RoomName             string            `json:"room_name"`
			IsMuted              bool              `json:"is_muted"`
			IsDeafened           bool              `json:"is_deafened"`
			WasMutedBeforeDeafen bool              `json:"was_muted_before_deafen"`
			CanSubscribe         *bool             `json:"can_subscribe,omitempty"`
			CanPublish           *bool             `json:"can_publish,omitempty"`
			CanPublishSources    []string          `json:"can_publish_sources,omitempty"`
			Hidden               bool              `json:"hidden,omitempty"`
			Agent                bool              `json:"agent,omitempty"`
			Recorder             bool              `json:"recorder,omitempty"`
			Metadata             string            `json:"metadata,omitempty"`
			Attributes           map[string]string `json:"attributes,omitempty"`
			JoinedAt             time.Time         `json:"joined_at"`
		}
		items := []participantSummary{}
		source := "cached_presence"
		usedLive := false
		if deps.Rooms != nil {
			callCtx, cancel := context.WithTimeout(ctx, mcpRoomCallTimeout)
			live, err := deps.Rooms.ListParticipants(callCtx, roomName)
			cancel()
			if err == nil {
				usedLive = true
				source = "livekit_poll"
				for _, p := range live {
					if livekit.IsMixerIdentity(p.Identity) {
						continue
					}
					mod := resolveMCPModeration(deps.PresenceTracker, roomName, p.Identity, p.IsMuted)
					canSub, canPub := p.CanSubscribe, p.CanPublish
					items = append(items, participantSummary{
						Identity:             p.Identity,
						DisplayName:          p.Name,
						RoomName:             roomName,
						IsMuted:              mod.Muted || p.IsMuted,
						IsDeafened:           mod.Deafened,
						WasMutedBeforeDeafen: mod.WasMutedBeforeDeafen,
						CanSubscribe:         &canSub,
						CanPublish:           &canPub,
						CanPublishSources:    p.CanPublishSources,
						Hidden:               p.Hidden,
						Agent:                p.Agent,
						Recorder:             p.Recorder,
						Metadata:             p.Metadata,
						Attributes:           p.Attributes,
						JoinedAt:             p.JoinedAt.UTC(),
					})
				}
			}
		}
		if !usedLive {
			if rp, ok := mcpPresence.Room(roomName); ok {
				for _, p := range rp.Participants {
					mod := resolveMCPModeration(deps.PresenceTracker, roomName, p.Identity, false)
					items = append(items, participantSummary{
						Identity:             p.Identity,
						DisplayName:          p.DisplayName,
						RoomName:             roomName,
						IsMuted:              mod.Muted,
						IsDeafened:           mod.Deafened,
						WasMutedBeforeDeafen: mod.WasMutedBeforeDeafen,
						JoinedAt:             p.JoinedAt.UTC(),
					})
				}
			}
		}
		sort.Slice(items, func(i, j int) bool { return items[i].Identity < items[j].Identity })
		return ToolJSONResult(map[string]any{
			"room_name":    roomName,
			"source":       source,
			"participants": items,
		})
	})

	// 5. kick_participant
	srv.RegisterTool(Tool{
		Name:        "kick_participant",
		Description: "Kick a participant from a live LiveKit room.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"room_name", "identity"},
			"properties": map[string]any{
				"room_name": map[string]any{"type": "string", "minLength": 1},
				"identity":  map[string]any{"type": "string", "minLength": 1},
				"reason":    map[string]any{"type": "string", "maxLength": mcpMaxReasonLength},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			RoomName string `json:"room_name"`
			Identity string `json:"identity"`
			Reason   string `json:"reason"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		roomName, identity := strings.TrimSpace(in.RoomName), strings.TrimSpace(in.Identity)
		if roomName == "" || identity == "" {
			return ToolErrorResult("room_name and identity are required"), nil
		}
		if livekit.IsMixerIdentity(identity) {
			return ToolErrorResult("reserved_identity: the server audio mixer cannot be moderated"), nil
		}
		deps := srv.dependencies()
		if deps.Rooms == nil {
			return ToolErrorResult("livekit_unavailable: room manager is not configured"), nil
		}
		callCtx, cancel := context.WithTimeout(ctx, mcpRoomCallTimeout)
		err := deps.Rooms.RemoveParticipant(callCtx, roomName, identity)
		cancel()
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		if deps.PresenceTracker != nil {
			deps.PresenceTracker.RemoveParticipant(roomName, identity)
		}
		eventLog.Record("participant_kicked", identity, map[string]any{"room_name": roomName, "reason": in.Reason, "source": "mcp"})
		recordMCPAudit(ctx, deps.Audit, "participant_kicked", identity, in.Reason, "success", map[string]any{"room_name": roomName})
		return ToolJSONResult(map[string]any{"ok": true, "action": "kick", "room_name": roomName, "identity": identity, "reason": in.Reason})
	})

	// 6. mute_participant
	srv.RegisterTool(Tool{
		Name:        "mute_participant",
		Description: "Server-mute or unmute a participant's published audio tracks. Rejects unmuting a deafened participant.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"room_name", "identity", "muted"},
			"properties": map[string]any{
				"room_name": map[string]any{"type": "string", "minLength": 1},
				"identity":  map[string]any{"type": "string", "minLength": 1},
				"muted":     map[string]any{"type": "boolean"},
				"reason":    map[string]any{"type": "string", "maxLength": mcpMaxReasonLength},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			RoomName string `json:"room_name"`
			Identity string `json:"identity"`
			Muted    *bool  `json:"muted"`
			Reason   string `json:"reason"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		if in.Muted == nil {
			return ToolErrorResult("muted is required"), nil
		}
		roomName, identity := strings.TrimSpace(in.RoomName), strings.TrimSpace(in.Identity)
		if roomName == "" || identity == "" {
			return ToolErrorResult("room_name and identity are required"), nil
		}
		if livekit.IsMixerIdentity(identity) {
			return ToolErrorResult("reserved_identity: the server audio mixer cannot be moderated"), nil
		}
		deps := srv.dependencies()
		if deps.Rooms == nil {
			return ToolErrorResult("livekit_unavailable: room manager is not configured"), nil
		}
		callCtx, cancel := context.WithTimeout(ctx, mcpRoomCallTimeout)
		defer cancel()
		p, err := findMCPParticipant(callCtx, deps.Rooms, roomName, identity)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		current := resolveMCPModeration(deps.PresenceTracker, roomName, identity, p.IsMuted)
		targetMuted := *in.Muted
		if current.Deafened && !targetMuted {
			return ToolErrorResult("participant_deafened: cannot unmute a deafened participant; undeafen first"), nil
		}
		next := current
		if current.Deafened {
			next.Muted = true
			next.WasMutedBeforeDeafen = true
		} else {
			next.Muted = targetMuted
		}
		canPublish := !next.Muted
		if _, err := deps.Rooms.UpdateParticipant(callCtx, livekit.UpdateParticipantRequest{
			RoomName:   roomName,
			Identity:   identity,
			Permission: &livekit.ParticipantPermissionUpdate{CanPublish: &canPublish},
		}); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		mutedSIDs := make([]string, 0, len(p.AudioTracks))
		for _, tr := range p.AudioTracks {
			if err := deps.Rooms.MutePublishedTrack(callCtx, roomName, identity, tr.SID, targetMuted); err != nil {
				return ToolErrorResult(err.Error()), nil
			}
			mutedSIDs = append(mutedSIDs, tr.SID)
		}
		if deps.PresenceTracker != nil {
			deps.PresenceTracker.SetModerationState(roomName, identity, next)
		}
		action := "participant_unmuted"
		if targetMuted {
			action = "participant_muted"
		}
		eventLog.Record(action, identity, map[string]any{"room_name": roomName, "muted": next.Muted, "source": "mcp"})
		recordMCPAudit(ctx, deps.Audit, action, identity, in.Reason, "success", map[string]any{"room_name": roomName, "muted": next.Muted})
		return ToolJSONResult(map[string]any{
			"ok":                      true,
			"action":                  "mute",
			"room_name":               roomName,
			"identity":                identity,
			"muted":                   next.Muted,
			"deafened":                next.Deafened,
			"was_muted_before_deafen": next.WasMutedBeforeDeafen,
			"muted_track_sids":        mutedSIDs,
		})
	})

	// 7. deafen_participant
	srv.RegisterTool(Tool{
		Name:        "deafen_participant",
		Description: "Server-deafen or undeafen a participant, preserving prior mute state for restoration on undeafen.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"room_name", "identity", "deafened"},
			"properties": map[string]any{
				"room_name": map[string]any{"type": "string", "minLength": 1},
				"identity":  map[string]any{"type": "string", "minLength": 1},
				"deafened":  map[string]any{"type": "boolean"},
				"reason":    map[string]any{"type": "string", "maxLength": mcpMaxReasonLength},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			RoomName string `json:"room_name"`
			Identity string `json:"identity"`
			Deafened *bool  `json:"deafened"`
			Reason   string `json:"reason"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		if in.Deafened == nil {
			return ToolErrorResult("deafened is required"), nil
		}
		roomName, identity := strings.TrimSpace(in.RoomName), strings.TrimSpace(in.Identity)
		if roomName == "" || identity == "" {
			return ToolErrorResult("room_name and identity are required"), nil
		}
		if livekit.IsMixerIdentity(identity) {
			return ToolErrorResult("reserved_identity: the server audio mixer cannot be moderated"), nil
		}
		deps := srv.dependencies()
		if deps.Rooms == nil {
			return ToolErrorResult("livekit_unavailable: room manager is not configured"), nil
		}
		callCtx, cancel := context.WithTimeout(ctx, mcpRoomCallTimeout)
		defer cancel()
		p, err := findMCPParticipant(callCtx, deps.Rooms, roomName, identity)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		current := resolveMCPModeration(deps.PresenceTracker, roomName, identity, p.IsMuted)
		var next presence.ModerationState
		if *in.Deafened {
			wasMuted := current.Muted
			if current.Deafened {
				wasMuted = current.WasMutedBeforeDeafen
			}
			next = presence.ModerationState{Muted: true, Deafened: true, WasMutedBeforeDeafen: wasMuted}
		} else {
			restored := current.Muted
			if current.Deafened {
				restored = current.WasMutedBeforeDeafen
			}
			next = presence.ModerationState{Muted: restored, Deafened: false, WasMutedBeforeDeafen: false}
		}
		canSub := !next.Deafened
		canPublish := !next.Muted
		if _, err := deps.Rooms.UpdateParticipant(callCtx, livekit.UpdateParticipantRequest{
			RoomName:   roomName,
			Identity:   identity,
			Permission: &livekit.ParticipantPermissionUpdate{CanSubscribe: &canSub, CanPublish: &canPublish},
		}); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		mutedSIDs := make([]string, 0, len(p.AudioTracks))
		for _, tr := range p.AudioTracks {
			if err := deps.Rooms.MutePublishedTrack(callCtx, roomName, identity, tr.SID, next.Muted); err != nil {
				return ToolErrorResult(err.Error()), nil
			}
			mutedSIDs = append(mutedSIDs, tr.SID)
		}
		if deps.PresenceTracker != nil {
			deps.PresenceTracker.SetModerationState(roomName, identity, next)
		}
		action := "participant_undeafened"
		if next.Deafened {
			action = "participant_deafened"
		}
		eventLog.Record(action, identity, map[string]any{"room_name": roomName, "deafened": next.Deafened, "muted": next.Muted, "source": "mcp"})
		recordMCPAudit(ctx, deps.Audit, action, identity, in.Reason, "success", map[string]any{"room_name": roomName, "deafened": next.Deafened, "muted": next.Muted})
		return ToolJSONResult(map[string]any{
			"ok":                      true,
			"action":                  "deafen",
			"room_name":               roomName,
			"identity":                identity,
			"muted":                   next.Muted,
			"deafened":                next.Deafened,
			"was_muted_before_deafen": next.WasMutedBeforeDeafen,
			"can_subscribe":           canSub,
			"muted_track_sids":        mutedSIDs,
		})
	})

	// 8. move_participant
	srv.RegisterTool(Tool{
		Name:        "move_participant",
		Description: "Move a participant to another channel room using SFU MoveParticipant, falling back to OSS PerformRpc fast channel switch when unsupported.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"room_name", "identity", "target_channel_id"},
			"properties": map[string]any{
				"room_name":         map[string]any{"type": "string", "minLength": 1},
				"identity":          map[string]any{"type": "string", "minLength": 1},
				"target_channel_id": map[string]any{"type": "string", "minLength": 1},
				"reason":            map[string]any{"type": "string", "maxLength": mcpMaxReasonLength},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			RoomName        string `json:"room_name"`
			Identity        string `json:"identity"`
			TargetChannelID string `json:"target_channel_id"`
			Reason          string `json:"reason"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		roomName, identity := strings.TrimSpace(in.RoomName), strings.TrimSpace(in.Identity)
		if roomName == "" || identity == "" {
			return ToolErrorResult("room_name and identity are required"), nil
		}
		if livekit.IsMixerIdentity(identity) {
			return ToolErrorResult("reserved_identity: the server audio mixer cannot be moved"), nil
		}
		target, err := store.Get(in.TargetChannelID)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		if target.RoomName() == roomName {
			return ToolErrorResult("participant is already in target channel"), nil
		}
		deps := srv.dependencies()
		if target.MaxUsers > 0 && deps.PresenceTracker != nil {
			if !deps.PresenceTracker.HasParticipant(target.RoomName(), identity) &&
				deps.PresenceTracker.RoomParticipantCount(target.RoomName()) >= target.MaxUsers {
				return ToolErrorResult("channel_full: target channel has reached max_users capacity"), nil
			}
		}
		if deps.Rooms == nil {
			return ToolErrorResult("livekit_unavailable: room manager is not configured"), nil
		}
		callCtx, cancel := context.WithTimeout(ctx, mcpRoomCallTimeout)
		err = deps.Rooms.MoveParticipant(callCtx, roomName, identity, target.RoomName())
		cancel()
		moveMode := livekit.MoveModeSFU
		requestID := ""
		if err != nil {
			if !errors.Is(err, livekit.ErrUnsupportedRPC) {
				return ToolErrorResult(err.Error()), nil
			}
			shortMinter, ok := minter.(livekit.ShortLivedTokenMinter)
			if !ok || minter == nil {
				return ToolErrorResult("livekit_rpc_unsupported: MoveParticipant unavailable and short-lived token minting not configured"), nil
			}
			tok, mintErr := shortMinter.MintJoinTokenWithTTL(livekit.TokenRequest{
				Identity: identity,
				RoomName: target.RoomName(),
			}, livekit.DefaultChannelSwitchTokenTTL)
			if mintErr != nil {
				return ToolErrorResult(mintErr.Error()), nil
			}
			var buf [8]byte
			_, _ = rand.Read(buf[:])
			requestID = "sw_" + hex.EncodeToString(buf[:])
			payload, _ := json.Marshal(livekit.ChannelSwitchPayload{
				RequestID:       requestID,
				SourceRoom:      roomName,
				TargetChannelID: target.ID,
				TargetRoomName:  target.RoomName(),
				URL:             cfg.LiveKitURL,
				Token:           tok.Token,
				Reason:          in.Reason,
				IssuedAt:        tok.ExpiresAt.UTC().Add(-livekit.DefaultChannelSwitchTokenTTL),
				ExpiresAt:       tok.ExpiresAt.UTC(),
			})
			rpcCtx, rpcCancel := context.WithTimeout(ctx, mcpRPCSwitchTimeout)
			ackRaw, rpcErr := deps.Rooms.PerformRpc(rpcCtx, roomName, identity, livekit.ChannelSwitchRPCMethod, string(payload), livekit.DefaultRPCTimeoutMs)
			rpcCancel()
			if rpcErr != nil {
				return ToolErrorResult(rpcErr.Error()), nil
			}
			var ack livekit.ChannelSwitchAck
			if err := json.Unmarshal([]byte(ackRaw), &ack); err != nil || !ack.Accepted || ack.RequestID != requestID {
				return ToolErrorResult("client rejected channel switch RPC"), nil
			}
			moveMode = livekit.MoveModeRPCSwitch
		}
		if deps.PresenceTracker != nil {
			deps.PresenceTracker.MoveParticipant(roomName, identity, target.RoomName(), target.ID)
		}
		// Never record switch JWT in events or audit.
		eventLog.Record("participant_moved", identity, map[string]any{
			"room_name":         roomName,
			"target_channel_id": target.ID,
			"destination_room":  target.RoomName(),
			"move_mode":         moveMode,
			"request_id":        requestID,
			"source":            "mcp",
		})
		recordMCPAudit(ctx, deps.Audit, "participant_moved", identity, in.Reason, "success", map[string]any{
			"room_name":         roomName,
			"target_channel_id": target.ID,
			"move_mode":         moveMode,
		})
		return ToolJSONResult(map[string]any{
			"ok":                true,
			"action":            "move",
			"room_name":         roomName,
			"identity":          identity,
			"target_channel_id": target.ID,
			"destination_room":  target.RoomName(),
			"move_mode":         moveMode,
			"request_id":        requestID,
		})
	})

	// 9. update_room_metadata
	srv.RegisterTool(Tool{
		Name:        "update_room_metadata",
		Description: "Update LiveKit room metadata.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"room_name", "metadata"},
			"properties": map[string]any{
				"room_name": map[string]any{"type": "string", "minLength": 1},
				"metadata":  map[string]any{"type": "string", "maxLength": maxMetadataLength},
				"reason":    map[string]any{"type": "string", "maxLength": mcpMaxReasonLength},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			RoomName string  `json:"room_name"`
			Metadata *string `json:"metadata"`
			Reason   string  `json:"reason"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		roomName := strings.TrimSpace(in.RoomName)
		if roomName == "" || in.Metadata == nil {
			return ToolErrorResult("room_name and metadata are required"), nil
		}
		if err := livekit.ValidateMetadata(*in.Metadata); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.Rooms == nil {
			return ToolErrorResult("livekit_unavailable: room manager is not configured"), nil
		}
		callCtx, cancel := context.WithTimeout(ctx, mcpRoomCallTimeout)
		snap, err := deps.Rooms.UpdateRoomMetadata(callCtx, roomName, *in.Metadata)
		cancel()
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		meta := *in.Metadata
		if snap != nil {
			meta = snap.Metadata
		}
		recordMCPAudit(ctx, deps.Audit, "room_metadata_updated", roomName, in.Reason, "success", map[string]any{"metadata_bytes": len(meta)})
		return ToolJSONResult(map[string]any{"ok": true, "room_name": roomName, "metadata": meta})
	})

	// 10. update_participant_subscriptions
	srv.RegisterTool(Tool{
		Name:        "update_participant_subscriptions",
		Description: "Subscribe or unsubscribe a participant to/from specific track SIDs.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"room_name", "identity", "track_sids", "subscribe"},
			"properties": map[string]any{
				"room_name":  map[string]any{"type": "string", "minLength": 1},
				"identity":   map[string]any{"type": "string", "minLength": 1},
				"track_sids": map[string]any{"type": "array", "items": map[string]any{"type": "string"}, "minItems": 1},
				"subscribe":  map[string]any{"type": "boolean"},
				"reason":     map[string]any{"type": "string", "maxLength": mcpMaxReasonLength},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			RoomName  string   `json:"room_name"`
			Identity  string   `json:"identity"`
			TrackSIDs []string `json:"track_sids"`
			Subscribe *bool    `json:"subscribe"`
			Reason    string   `json:"reason"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		if in.Subscribe == nil || len(in.TrackSIDs) == 0 {
			return ToolErrorResult("track_sids and subscribe are required"), nil
		}
		if livekit.IsMixerIdentity(in.Identity) {
			return ToolErrorResult("reserved_identity: the server audio mixer cannot be moderated"), nil
		}
		deps := srv.dependencies()
		if deps.Rooms == nil {
			return ToolErrorResult("livekit_unavailable: room manager is not configured"), nil
		}
		callCtx, cancel := context.WithTimeout(ctx, mcpRoomCallTimeout)
		err := deps.Rooms.UpdateSubscriptions(callCtx, strings.TrimSpace(in.RoomName), strings.TrimSpace(in.Identity), in.TrackSIDs, *in.Subscribe)
		cancel()
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		recordMCPAudit(ctx, deps.Audit, "participant_subscriptions_updated", in.Identity, in.Reason, "success", map[string]any{
			"room_name": in.RoomName,
			"subscribe": *in.Subscribe,
		})
		return ToolJSONResult(map[string]any{
			"ok":         true,
			"room_name":  in.RoomName,
			"identity":   in.Identity,
			"track_sids": in.TrackSIDs,
			"subscribe":  *in.Subscribe,
		})
	})

	// 11-15: Ban CRUD
	registerBanTools(srv, eventLog)
	// 16-19: Allowlist CRUD
	registerAllowlistTools(srv, eventLog)
	// 20-25: Egress & Ingress
	registerMediaTools(srv, store, eventLog)
	// 26-31: Observability, Config, Audit, Diagnostics
	registerOpsTools(srv, cfg, store, eventLog, mcpPresence)
}

func registerBanTools(srv *Server, eventLog *events.Log) {
	srv.RegisterTool(Tool{
		Name:        "list_bans",
		Description: "List identity and IP/CIDR ban rules.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"properties": map[string]any{
				"include_expired": map[string]any{"type": "boolean", "default": false},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			IncludeExpired bool `json:"include_expired"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.Policy == nil {
			return ToolErrorResult("policy store is not configured"), nil
		}
		bans, err := deps.Policy.ListBans(ctx, in.IncludeExpired)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		if bans == nil {
			bans = []policy.Ban{}
		}
		return ToolJSONResult(map[string]any{"bans": bans, "count": len(bans)})
	})

	srv.RegisterTool(Tool{
		Name:        "get_ban",
		Description: "Get a single ban rule by ID.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"id"},
			"properties": map[string]any{
				"id": map[string]any{"type": "string", "minLength": 1},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			ID string `json:"id"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.Policy == nil {
			return ToolErrorResult("policy store is not configured"), nil
		}
		ban, err := deps.Policy.GetBan(ctx, in.ID)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		return ToolJSONResult(ban)
	})

	srv.RegisterTool(Tool{
		Name:        "create_ban",
		Description: "Create an identity and/or IP/CIDR ban rule, optionally disconnecting active matching participants.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"properties": map[string]any{
				"identity":          map[string]any{"type": "string"},
				"ip_cidr":           map[string]any{"type": "string"},
				"reason":            map[string]any{"type": "string"},
				"expires_at":        map[string]any{"type": "string"},
				"disconnect_active": map[string]any{"type": "boolean"},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			Identity         string `json:"identity"`
			IPCIDR           string `json:"ip_cidr"`
			Reason           string `json:"reason"`
			ExpiresAt        string `json:"expires_at"`
			DisconnectActive bool   `json:"disconnect_active"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		var expiresAt *time.Time
		if raw := strings.TrimSpace(in.ExpiresAt); raw != "" {
			ts, err := time.Parse(time.RFC3339, raw)
			if err != nil {
				return ToolErrorResult("expires_at must be valid RFC3339"), nil
			}
			utc := ts.UTC()
			expiresAt = &utc
		}
		deps := srv.dependencies()
		if deps.Policy == nil {
			return ToolErrorResult("policy store is not configured"), nil
		}
		ban, err := deps.Policy.CreateBan(ctx, policy.CreateBanInput{
			Identity:  in.Identity,
			IPCIDR:    in.IPCIDR,
			Reason:    in.Reason,
			ExpiresAt: expiresAt,
			CreatedBy: "mcp",
		})
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		disconnected := 0
		if in.DisconnectActive && ban.Identity != "" && deps.Rooms != nil && deps.PresenceTracker != nil {
			for _, p := range deps.PresenceTracker.ListParticipants() {
				if strings.EqualFold(p.Identity, ban.Identity) {
					callCtx, cancel := context.WithTimeout(ctx, mcpRoomCallTimeout)
					err := deps.Rooms.RemoveParticipant(callCtx, p.RoomName, p.Identity)
					cancel()
					if err == nil {
						deps.PresenceTracker.RemoveParticipant(p.RoomName, p.Identity)
						disconnected++
					}
				}
			}
		}
		eventLog.Record("ban_created", ban.ID, map[string]any{"ban_id": ban.ID, "identity": ban.Identity, "ip_cidr": ban.IPCIDR, "source": "mcp"})
		recordMCPAudit(ctx, deps.Audit, "ban_created", ban.ID, ban.Reason, "success", map[string]any{"identity": ban.Identity, "ip_cidr": ban.IPCIDR, "disconnected_count": disconnected})
		return ToolJSONResult(map[string]any{"ban": ban, "disconnected_count": disconnected})
	})

	srv.RegisterTool(Tool{
		Name:        "update_ban",
		Description: "Update an existing ban rule with optional optimistic concurrency expected_version.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"id"},
			"properties": map[string]any{
				"id":               map[string]any{"type": "string", "minLength": 1},
				"identity":         map[string]any{"type": "string"},
				"ip_cidr":          map[string]any{"type": "string"},
				"reason":           map[string]any{"type": "string"},
				"expires_at":       map[string]any{"type": "string"},
				"clear_expires_at": map[string]any{"type": "boolean"},
				"expected_version": map[string]any{"type": "integer", "minimum": 0},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			ID              string  `json:"id"`
			Identity        *string `json:"identity"`
			IPCIDR          *string `json:"ip_cidr"`
			Reason          *string `json:"reason"`
			ExpiresAt       *string `json:"expires_at"`
			ClearExpiresAt  bool    `json:"clear_expires_at"`
			ExpectedVersion int64   `json:"expected_version"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		var expiresAt *time.Time
		if in.ExpiresAt != nil && strings.TrimSpace(*in.ExpiresAt) != "" {
			ts, err := time.Parse(time.RFC3339, strings.TrimSpace(*in.ExpiresAt))
			if err != nil {
				return ToolErrorResult("expires_at must be valid RFC3339"), nil
			}
			utc := ts.UTC()
			expiresAt = &utc
		}
		deps := srv.dependencies()
		if deps.Policy == nil {
			return ToolErrorResult("policy store is not configured"), nil
		}
		ban, err := deps.Policy.UpdateBan(ctx, in.ID, policy.UpdateBanInput{
			Identity:        in.Identity,
			IPCIDR:          in.IPCIDR,
			Reason:          in.Reason,
			ExpiresAt:       expiresAt,
			ClearExpiresAt:  in.ClearExpiresAt,
			ExpectedVersion: in.ExpectedVersion,
		})
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		recordMCPAudit(ctx, deps.Audit, "ban_updated", ban.ID, ban.Reason, "success", map[string]any{"version": ban.Version})
		return ToolJSONResult(ban)
	})

	srv.RegisterTool(Tool{
		Name:        "delete_ban",
		Description: "Delete a ban rule by ID.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"id"},
			"properties": map[string]any{
				"id":               map[string]any{"type": "string", "minLength": 1},
				"expected_version": map[string]any{"type": "integer", "minimum": 0},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			ID              string `json:"id"`
			ExpectedVersion int64  `json:"expected_version"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.Policy == nil {
			return ToolErrorResult("policy store is not configured"), nil
		}
		ban, err := deps.Policy.DeleteBan(ctx, in.ID, in.ExpectedVersion)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		eventLog.Record("ban_deleted", ban.ID, map[string]any{"ban_id": ban.ID, "source": "mcp"})
		recordMCPAudit(ctx, deps.Audit, "ban_deleted", ban.ID, "", "success", nil)
		return ToolJSONResult(map[string]any{"deleted": true, "id": ban.ID})
	})
}

func registerAllowlistTools(srv *Server, eventLog *events.Log) {
	srv.RegisterTool(Tool{
		Name:        "get_allowlist",
		Description: "Get current allowlist enforcement mode and entries.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"properties":           map[string]any{},
		},
	}, func(ctx context.Context, _ json.RawMessage) (CallToolResult, error) {
		deps := srv.dependencies()
		if deps.Policy == nil {
			return ToolErrorResult("policy store is not configured"), nil
		}
		st, err := deps.Policy.GetAllowlist(ctx)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		return ToolJSONResult(st)
	})

	srv.RegisterTool(Tool{
		Name:        "set_allowlist_mode",
		Description: "Set allowlist enforcement mode ('off' or 'enforce').",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"mode"},
			"properties": map[string]any{
				"mode":             map[string]any{"type": "string", "enum": []string{"off", "enforce"}},
				"expected_version": map[string]any{"type": "integer", "minimum": 0},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			Mode            string `json:"mode"`
			ExpectedVersion int64  `json:"expected_version"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.Policy == nil {
			return ToolErrorResult("policy store is not configured"), nil
		}
		st, err := deps.Policy.SetAllowlistMode(ctx, policy.SetAllowlistModeInput{
			Mode:            policy.AllowlistMode(strings.TrimSpace(in.Mode)),
			ExpectedVersion: in.ExpectedVersion,
		})
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		eventLog.Record("allowlist_mode_updated", string(st.Mode), map[string]any{"mode": string(st.Mode), "source": "mcp"})
		recordMCPAudit(ctx, deps.Audit, "allowlist_mode_updated", string(st.Mode), "", "success", map[string]any{"version": st.Version})
		return ToolJSONResult(st)
	})

	srv.RegisterTool(Tool{
		Name:        "upsert_allowlist_entry",
		Description: "Add or update an identity on the allowlist.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"identity"},
			"properties": map[string]any{
				"identity":         map[string]any{"type": "string", "minLength": 1},
				"note":             map[string]any{"type": "string"},
				"expected_version": map[string]any{"type": "integer", "minimum": 0},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			Identity        string `json:"identity"`
			Note            string `json:"note"`
			ExpectedVersion int64  `json:"expected_version"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.Policy == nil {
			return ToolErrorResult("policy store is not configured"), nil
		}
		entry, created, ver, err := deps.Policy.UpsertAllowlistEntry(ctx, policy.UpsertAllowlistInput{
			Identity:        in.Identity,
			Note:            in.Note,
			CreatedBy:       "mcp",
			ExpectedVersion: in.ExpectedVersion,
		})
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		recordMCPAudit(ctx, deps.Audit, "allowlist_entry_upserted", entry.Identity, "", "success", map[string]any{"created": created, "version": ver})
		return ToolJSONResult(map[string]any{"entry": entry, "created": created, "state_version": ver})
	})

	srv.RegisterTool(Tool{
		Name:        "delete_allowlist_entry",
		Description: "Remove an identity from the allowlist.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"identity"},
			"properties": map[string]any{
				"identity":         map[string]any{"type": "string", "minLength": 1},
				"expected_version": map[string]any{"type": "integer", "minimum": 0},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			Identity        string `json:"identity"`
			ExpectedVersion int64  `json:"expected_version"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.Policy == nil {
			return ToolErrorResult("policy store is not configured"), nil
		}
		ver, err := deps.Policy.DeleteAllowlistEntry(ctx, in.Identity, in.ExpectedVersion)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		recordMCPAudit(ctx, deps.Audit, "allowlist_entry_deleted", in.Identity, "", "success", map[string]any{"version": ver})
		return ToolJSONResult(map[string]any{"deleted": true, "identity": in.Identity, "state_version": ver})
	})
}

func registerMediaTools(srv *Server, store *channel.Store, eventLog *events.Log) {
	srv.RegisterTool(Tool{
		Name:        "list_egress",
		Description: "List LiveKit Egress recording sessions.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"properties": map[string]any{
				"room_name": map[string]any{"type": "string"},
				"active":    map[string]any{"type": "boolean"},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			RoomName string `json:"room_name"`
			Active   bool   `json:"active"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.Egress == nil {
			return ToolErrorResult("egress_unavailable: LiveKit Egress manager is not configured"), nil
		}
		callCtx, cancel := context.WithTimeout(ctx, mcpRoomCallTimeout)
		items, err := deps.Egress.ListEgress(callCtx, in.RoomName, in.Active)
		cancel()
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		if items == nil {
			items = []livekit.EgressSnapshot{}
		}
		return ToolJSONResult(map[string]any{"items": items})
	})

	srv.RegisterTool(Tool{
		Name:        "start_egress",
		Description: "Start a Room Composite Egress recording on a non-E2EE channel and set mumbo.recording=true metadata.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"room_name"},
			"properties": map[string]any{
				"room_name":  map[string]any{"type": "string", "minLength": 1},
				"layout":     map[string]any{"type": "string"},
				"audio_only": map[string]any{"type": "boolean"},
				"filepath":   map[string]any{"type": "string"},
				"file_type":  map[string]any{"type": "string"},
				"reason":     map[string]any{"type": "string", "maxLength": mcpMaxReasonLength},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			RoomName  string `json:"room_name"`
			Layout    string `json:"layout"`
			AudioOnly bool   `json:"audio_only"`
			Filepath  string `json:"filepath"`
			FileType  string `json:"file_type"`
			Reason    string `json:"reason"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		roomName := strings.TrimSpace(in.RoomName)
		if roomName == "" {
			return ToolErrorResult("room_name is required"), nil
		}
		deps := srv.dependencies()
		// Fail-closed: never allow plaintext server recording on E2EE channels.
		if ch, ok := store.GetByRoomName(roomName); ok && ch.E2EEEnabled {
			recordMCPAudit(ctx, deps.Audit, "admin.egress.start", roomName, "e2ee_enabled", "denied", map[string]any{"channel_id": ch.ID, "e2ee_enabled": true})
			return ToolErrorResult("e2ee_recording_forbidden: cannot start egress recording on an E2EE-enabled channel"), nil
		}
		if deps.Egress == nil {
			return ToolErrorResult("egress_unavailable: LiveKit Egress manager is not configured"), nil
		}
		callCtx, cancel := context.WithTimeout(ctx, mcpRoomCallTimeout)
		defer cancel()
		snap, err := deps.Egress.StartRoomCompositeEgress(callCtx, livekit.StartRoomCompositeEgressRequest{
			RoomName:  roomName,
			Layout:    in.Layout,
			AudioOnly: in.AudioOnly,
			Filepath:  in.Filepath,
			FileType:  in.FileType,
		})
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		notice := setMCPRoomRecordingMetadata(callCtx, deps.Rooms, roomName, true)
		eventLog.Record("egress_started", snap.EgressID, map[string]any{"egress_id": snap.EgressID, "room_name": snap.RoomName, mcpRecordingMetadataKey: true, "source": "mcp"})
		recordMCPAudit(ctx, deps.Audit, "admin.egress.start", roomName, in.Reason, "success", map[string]any{"egress_id": snap.EgressID})
		return ToolJSONResult(map[string]any{"egress": snap, "recording_notice": notice})
	})

	srv.RegisterTool(Tool{
		Name:        "stop_egress",
		Description: "Stop an active LiveKit Egress recording and clear mumbo.recording metadata.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"egress_id"},
			"properties": map[string]any{
				"egress_id": map[string]any{"type": "string", "minLength": 1},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			EgressID string `json:"egress_id"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		egressID := strings.TrimSpace(in.EgressID)
		if egressID == "" {
			return ToolErrorResult("egress_id is required"), nil
		}
		deps := srv.dependencies()
		if deps.Egress == nil {
			return ToolErrorResult("egress_unavailable: LiveKit Egress manager is not configured"), nil
		}
		callCtx, cancel := context.WithTimeout(ctx, mcpRoomCallTimeout)
		defer cancel()
		snap, err := deps.Egress.StopEgress(callCtx, egressID)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		cleared := false
		if snap.RoomName != "" {
			cleared = setMCPRoomRecordingMetadata(callCtx, deps.Rooms, snap.RoomName, false)
		}
		eventLog.Record("egress_stopped", snap.EgressID, map[string]any{"egress_id": snap.EgressID, "room_name": snap.RoomName, mcpRecordingMetadataKey: false, "source": "mcp"})
		recordMCPAudit(ctx, deps.Audit, "admin.egress.stop", egressID, "", "success", map[string]any{"room_name": snap.RoomName})
		return ToolJSONResult(map[string]any{"egress": snap, "recording_notice": cleared})
	})

	srv.RegisterTool(Tool{
		Name:        "list_ingress",
		Description: "List LiveKit Ingress endpoints (stream keys are always redacted).",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"properties": map[string]any{
				"room_name": map[string]any{"type": "string"},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			RoomName string `json:"room_name"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.Ingress == nil {
			return ToolErrorResult("ingress_unavailable: LiveKit Ingress manager is not configured"), nil
		}
		callCtx, cancel := context.WithTimeout(ctx, mcpRoomCallTimeout)
		items, err := deps.Ingress.ListIngress(callCtx, in.RoomName)
		cancel()
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		if items == nil {
			items = []livekit.IngressSnapshot{}
		}
		return ToolJSONResult(map[string]any{"items": items})
	})

	srv.RegisterTool(Tool{
		Name:        "create_ingress",
		Description: "Create a LiveKit Ingress endpoint (returns redacted metadata without stream keys).",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"room_name", "participant_identity"},
			"properties": map[string]any{
				"input_type":           map[string]any{"type": "string"},
				"name":                 map[string]any{"type": "string"},
				"room_name":            map[string]any{"type": "string", "minLength": 1},
				"participant_identity": map[string]any{"type": "string", "minLength": 1},
				"participant_name":     map[string]any{"type": "string"},
				"participant_metadata": map[string]any{"type": "string"},
				"url":                  map[string]any{"type": "string"},
				"enable_transcoding":   map[string]any{"type": "boolean"},
				"enabled":              map[string]any{"type": "boolean"},
				"reason":               map[string]any{"type": "string"},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			InputType           string `json:"input_type"`
			Name                string `json:"name"`
			RoomName            string `json:"room_name"`
			ParticipantIdentity string `json:"participant_identity"`
			ParticipantName     string `json:"participant_name"`
			ParticipantMetadata string `json:"participant_metadata"`
			URL                 string `json:"url"`
			EnableTranscoding   *bool  `json:"enable_transcoding"`
			Enabled             *bool  `json:"enabled"`
			Reason              string `json:"reason"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		roomName := strings.TrimSpace(in.RoomName)
		// Fail-closed: never allow server-side Ingress on E2EE channels.
		if ch, ok := store.GetByRoomName(roomName); ok && ch.E2EEEnabled {
			recordMCPAudit(ctx, deps.Audit, "admin.ingress.create", roomName, "e2ee_enabled", "denied", map[string]any{"channel_id": ch.ID, "e2ee_enabled": true})
			return ToolErrorResult("e2ee_ingress_forbidden: cannot create ingress endpoint on an E2EE-enabled channel"), nil
		}
		if deps.Ingress == nil {
			return ToolErrorResult("ingress_unavailable: LiveKit Ingress manager is not configured"), nil
		}
		callCtx, cancel := context.WithTimeout(ctx, mcpRoomCallTimeout)
		snap, err := deps.Ingress.CreateIngress(callCtx, livekit.CreateIngressRequest{
			InputType:           in.InputType,
			Name:                in.Name,
			RoomName:            roomName,
			ParticipantIdentity: in.ParticipantIdentity,
			ParticipantName:     in.ParticipantName,
			ParticipantMetadata: in.ParticipantMetadata,
			URL:                 in.URL,
			EnableTranscoding:   in.EnableTranscoding,
			Enabled:             in.Enabled,
		})
		cancel()
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		eventLog.Record("ingress_created", snap.IngressID, map[string]any{"ingress_id": snap.IngressID, "room_name": snap.RoomName, "has_stream_key": snap.HasStreamKey, "source": "mcp"})
		recordMCPAudit(ctx, deps.Audit, "admin.ingress.create", snap.IngressID, in.Reason, "success", map[string]any{"room_name": snap.RoomName, "input_type": snap.InputType})
		return ToolJSONResult(snap)
	})

	srv.RegisterTool(Tool{
		Name:        "delete_ingress",
		Description: "Delete a LiveKit Ingress endpoint by ID.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"ingress_id"},
			"properties": map[string]any{
				"ingress_id": map[string]any{"type": "string", "minLength": 1},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			IngressID string `json:"ingress_id"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.Ingress == nil {
			return ToolErrorResult("ingress_unavailable: LiveKit Ingress manager is not configured"), nil
		}
		callCtx, cancel := context.WithTimeout(ctx, mcpRoomCallTimeout)
		snap, err := deps.Ingress.DeleteIngress(callCtx, strings.TrimSpace(in.IngressID))
		cancel()
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		eventLog.Record("ingress_deleted", snap.IngressID, map[string]any{"ingress_id": snap.IngressID, "room_name": snap.RoomName, "source": "mcp"})
		recordMCPAudit(ctx, deps.Audit, "admin.ingress.delete", snap.IngressID, "", "success", map[string]any{"room_name": snap.RoomName})
		return ToolJSONResult(snap)
	})
}

func registerOpsTools(
	srv *Server,
	cfg config.Config,
	store *channel.Store,
	eventLog *events.Log,
	mcpPresence *events.PresenceStore,
) {
	srv.RegisterTool(Tool{
		Name:        "get_readiness",
		Description: "Run redacted dependency readiness probes (/readyz equivalent).",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"properties":           map[string]any{},
		},
	}, func(ctx context.Context, _ json.RawMessage) (CallToolResult, error) {
		deps := srv.dependencies()
		return ToolJSONResult(readinessSnapshot(ctx, deps.Health))
	})

	srv.RegisterTool(Tool{
		Name:        "get_overview",
		Description: "Return server runtime overview including uptime, Go stats, counts, readiness, and MCP summary.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"properties":           map[string]any{},
		},
	}, func(ctx context.Context, _ json.RawMessage) (CallToolResult, error) {
		return ToolJSONResult(overviewSnapshot(ctx, srv, cfg, store, eventLog, mcpPresence))
	})

	srv.RegisterTool(Tool{
		Name:        "get_redacted_config",
		Description: "Return allowlisted effective runtime configuration with secret values strictly redacted.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"properties":           map[string]any{},
		},
	}, func(_ context.Context, _ json.RawMessage) (CallToolResult, error) {
		return ToolJSONResult(redactedConfigSnapshot(cfg))
	})

	srv.RegisterTool(Tool{
		Name:        "list_audit_log",
		Description: "Query the redacted control-plane audit log newest-first with optional filters and cursor pagination.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"properties": map[string]any{
				"actor":  map[string]any{"type": "string"},
				"action": map[string]any{"type": "string"},
				"target": map[string]any{"type": "string"},
				"since":  map[string]any{"type": "string"},
				"until":  map[string]any{"type": "string"},
				"cursor": map[string]any{"type": "string"},
				"limit":  map[string]any{"type": "integer", "minimum": 1, "maximum": audit.MaxQueryLimit, "default": audit.DefaultQueryLimit},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			Actor  string `json:"actor"`
			Action string `json:"action"`
			Target string `json:"target"`
			Since  string `json:"since"`
			Until  string `json:"until"`
			Cursor string `json:"cursor"`
			Limit  int    `json:"limit"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.Audit == nil {
			return ToolJSONResult(audit.Page{Entries: []audit.Entry{}})
		}
		q := audit.Query{
			Actor:  strings.TrimSpace(in.Actor),
			Action: strings.TrimSpace(in.Action),
			Target: strings.TrimSpace(in.Target),
			Cursor: strings.TrimSpace(in.Cursor),
			Limit:  in.Limit,
		}
		if s := strings.TrimSpace(in.Since); s != "" {
			ts, err := time.Parse(time.RFC3339, s)
			if err != nil {
				return ToolErrorResult("since must be valid RFC3339"), nil
			}
			q.Since = ts.UTC()
		}
		if s := strings.TrimSpace(in.Until); s != "" {
			ts, err := time.Parse(time.RFC3339, s)
			if err != nil {
				return ToolErrorResult("until must be valid RFC3339"), nil
			}
			q.Until = ts.UTC()
		}
		page, err := deps.Audit.Query(ctx, q)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		if page.Entries == nil {
			page.Entries = []audit.Entry{}
		}
		return ToolJSONResult(page)
	})

	srv.RegisterTool(Tool{
		Name:        "get_webhook_diagnostics",
		Description: "Return LiveKit webhook verification counters and redacted failure summaries.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"properties":           map[string]any{},
		},
	}, func(_ context.Context, _ json.RawMessage) (CallToolResult, error) {
		deps := srv.dependencies()
		if deps.WebhookDiag == nil {
			return ToolJSONResult(map[string]any{
				"received":           0,
				"verified":           0,
				"rejected_signature": 0,
				"rejected_body":      0,
				"events_by_type":     map[string]uint64{},
				"recent_failures":    []any{},
			})
		}
		return ToolJSONResult(deps.WebhookDiag())
	})

	srv.RegisterTool(Tool{
		Name:        "get_mcp_diagnostics",
		Description: "Return registered MCP capabilities and per-tool call/error counters (never includes arguments or secrets).",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"properties":           map[string]any{},
		},
	}, func(_ context.Context, _ json.RawMessage) (CallToolResult, error) {
		return ToolJSONResult(srv.Diagnostics())
	})

	// Channel ACL inspection and atomic replacement (admin-gated).
	srv.RegisterTool(Tool{
		Name:        "get_channel_acl",
		Description: "Inspect a channel's explicit ACL rules, inherited ancestor rules, and evaluated effective permission summary.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"channel_id"},
			"properties": map[string]any{
				"channel_id": map[string]any{"type": "string", "minLength": 1},
				"identity":   map[string]any{"type": "string", "maxLength": maxIdentityLength},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			ChannelID string `json:"channel_id"`
			Identity  string `json:"identity"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		channelID := strings.TrimSpace(in.ChannelID)
		path, err := store.Ancestors(channelID)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		allACLs := map[string]acl.ChannelACL{}
		if deps.ACL != nil {
			loaded, err := deps.ACL.List(ctx)
			if err != nil {
				return ToolErrorResult("failed to load channel ACLs"), nil
			}
			allACLs = loaded
		}
		current := acl.DefaultChannelACL(channelID)
		if stored, ok := allACLs[channelID]; ok {
			current = stored
		}
		if current.Rules == nil {
			current.Rules = []acl.Rule{}
		}
		inherited := acl.CollectInheritedRules(path, allACLs)
		subject := acl.Subject{Identity: strings.TrimSpace(in.Identity)}
		if subject.Identity == "" {
			subject.IsAdmin = true
		}
		summary := acl.Evaluate(path, allACLs, subject)
		return ToolJSONResult(map[string]any{
			"channel_id":         channelID,
			"inherit_parent_acl": current.InheritParentACL,
			"rules":              current.Rules,
			"inherited_rules":    inherited,
			"version":            current.Version,
			"updated_at":         current.UpdatedAt,
			"effective_summary":  summary,
		})
	})

	srv.RegisterTool(Tool{
		Name:        "set_channel_acl",
		Description: "Atomically replace a channel's ACL rules with strict permission validation and redacted audit logging.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"channel_id", "rules"},
			"properties": map[string]any{
				"channel_id":         map[string]any{"type": "string", "minLength": 1},
				"inherit_parent_acl": map[string]any{"type": "boolean"},
				"version":            map[string]any{"type": "integer", "minimum": 0},
				"rules": map[string]any{
					"type": "array",
					"items": map[string]any{
						"type":                 "object",
						"additionalProperties": false,
						"required":             []string{"target_type"},
						"properties": map[string]any{
							"id":                  map[string]any{"type": "string"},
							"target_type":         map[string]any{"type": "string", "enum": []string{"everyone", "role", "identity"}},
							"target":              map[string]any{"type": "string"},
							"inherit_to_children": map[string]any{"type": "boolean"},
							"allow":               map[string]any{"type": "array", "items": map[string]any{"type": "string"}},
							"deny":                map[string]any{"type": "array", "items": map[string]any{"type": "string"}},
						},
					},
				},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			ChannelID        string     `json:"channel_id"`
			InheritParentACL *bool      `json:"inherit_parent_acl"`
			Version          int64      `json:"version"`
			Rules            []acl.Rule `json:"rules"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		channelID := strings.TrimSpace(in.ChannelID)
		if _, err := store.Get(channelID); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.ACL == nil {
			return ToolErrorResult("channel acl store is not configured"), nil
		}
		inheritParent := true
		if in.InheritParentACL != nil {
			inheritParent = *in.InheritParentACL
		}
		saved, err := deps.ACL.Put(ctx, acl.PutInput{
			ChannelID:        channelID,
			InheritParentACL: inheritParent,
			Rules:            in.Rules,
			ExpectedVersion:  in.Version,
		})
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		affectedIDs, err := store.DescendantIDs(channelID)
		if err != nil {
			affectedIDs = []string{channelID}
		}
		eventLog.Record("channel_acl_updated", channelID, map[string]any{
			"channel_id":         channelID,
			"inherit_parent_acl": saved.InheritParentACL,
			"rule_count":         len(saved.Rules),
			"version":            saved.Version,
			"affected_channels":  len(affectedIDs),
			"source":             "mcp",
		})
		recordMCPAudit(ctx, deps.Audit, "channel_acl_updated", channelID, "", "success", map[string]any{
			"inherit_parent_acl": saved.InheritParentACL,
			"rule_count":         len(saved.Rules),
			"version":            saved.Version,
			"affected_channels":  len(affectedIDs),
			"source":             "mcp",
		})
		path, err := store.Ancestors(channelID)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		allACLs, _ := deps.ACL.List(ctx)
		if saved.Rules == nil {
			saved.Rules = []acl.Rule{}
		}
		return ToolJSONResult(map[string]any{
			"channel_id":           saved.ChannelID,
			"inherit_parent_acl":   saved.InheritParentACL,
			"rules":                saved.Rules,
			"inherited_rules":      acl.CollectInheritedRules(path, allACLs),
			"version":              saved.Version,
			"updated_at":           saved.UpdatedAt,
			"effective_summary":    acl.Evaluate(path, allACLs, acl.Subject{IsAdmin: true}),
			"affected_channel_ids": affectedIDs,
		})
	})

	// list_media_nodes (read-only, strictly redacted)
	srv.RegisterTool(Tool{
		Name:        "list_media_nodes",
		Description: "List registered distributed Media Nodes with redacted credentials, capabilities, health snapshots, and bound channel counts. Never exposes api_secret or raw api_key.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"properties":           map[string]any{},
		},
	}, func(_ context.Context, _ json.RawMessage) (CallToolResult, error) {
		deps := srv.dependencies()
		if deps.Nodes == nil {
			return ToolJSONResult(map[string]any{"items": []any{}})
		}
		list := deps.Nodes.List()
		items := make([]any, len(list))
		for i, n := range list {
			view := n.Redact()
			if store != nil {
				vc, sc := store.CountByNodeID(n.ID)
				view.VoiceChannelCount = vc
				view.StreamChannelCount = sc
			}
			items[i] = view
		}
		return ToolJSONResult(map[string]any{"items": items})
	})
}

func registerMumboAdminResources(
	srv *Server,
	cfg config.Config,
	store *channel.Store,
	eventLog *events.Log,
	_ func() map[string]any,
) {
	register := func(uri, name, desc string, build func(ctx context.Context) any) {
		srv.RegisterResource(Resource{
			URI:         uri,
			Name:        name,
			Description: desc,
			MimeType:    "application/json",
		}, func(ctx context.Context) (ResourceContents, error) {
			raw, err := json.MarshalIndent(build(ctx), "", "  ")
			if err != nil {
				return ResourceContents{}, err
			}
			return ResourceContents{URI: uri, MimeType: "application/json", Text: string(raw)}, nil
		})
	}

	register("mumbo://server/overview", "Server Overview", "Runtime overview, Go stats, counts, readiness, and MCP summary.", func(ctx context.Context) any {
		return overviewSnapshot(ctx, srv, cfg, store, eventLog, nil)
	})
	register("mumbo://server/config", "Redacted Config", "Allowlisted effective server configuration with all secrets redacted.", func(_ context.Context) any {
		return redactedConfigSnapshot(cfg)
	})
	register("mumbo://server/audit", "Audit Log", "Recent redacted control-plane audit log entries.", func(ctx context.Context) any {
		deps := srv.dependencies()
		if deps.Audit == nil {
			return audit.Page{Entries: []audit.Entry{}}
		}
		page, err := deps.Audit.Query(ctx, audit.Query{Limit: audit.DefaultQueryLimit})
		if err != nil {
			return map[string]any{"error": err.Error()}
		}
		return page
	})
	register("mumbo://server/policy", "Access Policy", "Current allowlist mode/entries and active bans.", func(ctx context.Context) any {
		deps := srv.dependencies()
		if deps.Policy == nil {
			return map[string]any{"bans": []policy.Ban{}, "allowlist": policy.AllowlistState{Mode: policy.AllowlistModeOff, Entries: []policy.AllowlistEntry{}}}
		}
		bans, _ := deps.Policy.ListBans(ctx, false)
		allow, _ := deps.Policy.GetAllowlist(ctx)
		if bans == nil {
			bans = []policy.Ban{}
		}
		return map[string]any{"bans": bans, "allowlist": allow}
	})
}

func readinessSnapshot(ctx context.Context, checker observability.HealthChecker) observability.ReadinessReport {
	if checker != nil {
		return checker.Check(ctx)
	}
	return observability.ReadinessReport{
		Status:     observability.StatusOK,
		Ready:      true,
		CheckedAt:  time.Now().UTC(),
		Components: map[string]observability.ComponentHealth{},
	}
}

func overviewSnapshot(
	ctx context.Context,
	srv *Server,
	cfg config.Config,
	store *channel.Store,
	eventLog *events.Log,
	mcpPresence *events.PresenceStore,
) map[string]any {
	var mem runtime.MemStats
	runtime.ReadMemStats(&mem)
	deps := srv.dependencies()
	started := deps.StartedAt
	if started.IsZero() {
		started = time.Now().UTC()
	}
	uptime := max(int64(time.Since(started).Seconds()), 0)
	activeRooms := 0
	activeParticipants := 0
	if deps.PresenceTracker != nil {
		activeParticipants = len(deps.PresenceTracker.ListParticipants())
		activeRooms = deps.PresenceTracker.ActiveRoomCount()
	} else if mcpPresence != nil {
		snap := mcpPresence.Snapshot()
		activeRooms = len(snap)
		for _, r := range snap {
			activeParticipants += len(r.Participants)
		}
	}
	diag := srv.Diagnostics()
	return map[string]any{
		"server": map[string]any{
			"name":             cfg.ServerName,
			"version":          cfg.ServerVersion,
			"protocol_version": cfg.ProtocolVersion,
		},
		"uptime_seconds": uptime,
		"runtime": map[string]any{
			"go_version":      runtime.Version(),
			"goroutines":      runtime.NumGoroutine(),
			"mem_alloc_bytes": mem.Alloc,
			"mem_sys_bytes":   mem.Sys,
			"gc_count":        mem.NumGC,
		},
		"counts": map[string]any{
			"channels":            store.Count(),
			"active_rooms":        activeRooms,
			"active_participants": activeParticipants,
			"events_recorded":     eventLog.TotalRecorded(),
			"events_buffered":     eventLog.Len(),
		},
		"health": readinessSnapshot(ctx, deps.Health),
		"mcp": map[string]any{
			"enabled":       cfg.MCPEnabled,
			"endpoint":      cfg.MCPPath,
			"debug_tools":   cfg.MCPAllowDebugTools,
			"admin_tools":   cfg.MCPAllowAdminTools,
			"auth_required": strings.TrimSpace(cfg.MCPAuthToken) != "",
			"tool_calls":    diag.TotalCalls,
			"tool_errors":   diag.TotalErrors,
		},
	}
}

func redactedConfigSnapshot(cfg config.Config) map[string]any {
	proxies := make([]string, 0, len(cfg.TrustedProxies))
	for _, p := range cfg.TrustedProxies {
		proxies = append(proxies, p.Masked().String())
	}
	livekitURL := cfg.LiveKitURL
	if u, err := url.Parse(strings.TrimSpace(livekitURL)); err == nil {
		u.User = nil
		livekitURL = u.String()
	}
	return map[string]any{
		"server_name":                  map[string]any{"value": cfg.ServerName, "source": cfg.FieldSource("MUMBO_SERVER_NAME")},
		"server_version":               map[string]any{"value": cfg.ServerVersion, "source": cfg.FieldSource("MUMBO_SERVER_VERSION")},
		"protocol_version":             map[string]any{"value": cfg.ProtocolVersion, "source": "default"},
		"listen_addr":                  map[string]any{"value": cfg.ListenAddr, "source": cfg.FieldSource("MUMBO_LISTEN_ADDR")},
		"data_path":                    map[string]any{"value": cfg.DataPath, "source": cfg.FieldSource("MUMBO_DATA_PATH")},
		"token_ttl_seconds":            map[string]any{"value": int64(cfg.TokenTTL.Seconds()), "source": cfg.FieldSource("MUMBO_TOKEN_TTL")},
		"livekit_url":                  map[string]any{"value": livekitURL, "source": cfg.FieldSource("LIVEKIT_URL")},
		"livekit_api_key":              map[string]any{"configured": strings.TrimSpace(cfg.LiveKitAPIKey) != "", "redacted": true, "source": cfg.FieldSource("LIVEKIT_API_KEY")},
		"livekit_api_secret":           map[string]any{"configured": strings.TrimSpace(cfg.LiveKitAPISecret) != "", "redacted": true, "source": cfg.FieldSource("LIVEKIT_API_SECRET")},
		"mcp_enabled":                  map[string]any{"value": cfg.MCPEnabled, "source": cfg.FieldSource("MUMBO_MCP_ENABLED")},
		"mcp_path":                     map[string]any{"value": cfg.MCPPath, "source": cfg.FieldSource("MUMBO_MCP_PATH")},
		"mcp_allow_debug_tools":        map[string]any{"value": cfg.MCPAllowDebugTools, "source": cfg.FieldSource("MUMBO_MCP_DEBUG_TOOLS")},
		"mcp_allow_admin_tools":        map[string]any{"value": cfg.MCPAllowAdminTools, "source": cfg.FieldSource("MUMBO_MCP_ADMIN_TOOLS")},
		"mcp_auth_token":               map[string]any{"configured": strings.TrimSpace(cfg.MCPAuthToken) != "", "redacted": true, "source": cfg.FieldSource("MUMBO_MCP_AUTH_TOKEN")},
		"admin_enabled":                map[string]any{"value": cfg.AdminEnabled, "source": cfg.FieldSource("MUMBO_ADMIN_ENABLED")},
		"admin_listen_addr":            map[string]any{"value": cfg.AdminListenAddr, "source": cfg.FieldSource("MUMBO_ADMIN_LISTEN_ADDR")},
		"admin_bootstrap_token":        map[string]any{"configured": strings.TrimSpace(cfg.AdminBootstrapToken) != "", "redacted": true, "source": cfg.FieldSource("MUMBO_ADMIN_BOOTSTRAP_TOKEN")},
		"trusted_proxies":              map[string]any{"value": proxies, "source": cfg.FieldSource("MUMBO_TRUSTED_PROXIES")},
		"server_loopback_enabled":      map[string]any{"value": cfg.ServerLoopbackEnabled, "source": cfg.FieldSource("MUMBO_SERVER_LOOPBACK_ENABLED")},
		"auth_mode":                    map[string]any{"value": string(cfg.EffectiveAuthMode()), "source": cfg.FieldSource("MUMBO_AUTH_MODE")},
		"message_retention_seconds":    map[string]any{"value": int64(cfg.MessageRetentionTTL.Seconds()), "source": cfg.FieldSource("MUMBO_MESSAGE_RETENTION_TTL")},
		"attachment_retention_seconds": map[string]any{"value": int64(cfg.AttachmentRetentionTTL.Seconds()), "source": cfg.FieldSource("MUMBO_ATTACHMENT_RETENTION_TTL")},
		"attachment_backend":           map[string]any{"value": cfg.EffectiveAttachmentBackend(), "source": attachmentBackendSource(cfg)},
	}
}

func attachmentBackendSource(cfg config.Config) string {
	if strings.TrimSpace(cfg.AttachmentS3Bucket) != "" {
		return "env"
	}
	if cfg.FieldSource("MUMBO_ATTACHMENT_DIR") == "env" || cfg.FieldSource("MUMBO_DATA_PATH") == "env" {
		return "env"
	}
	return "default"
}

func findMCPParticipant(ctx context.Context, rm livekit.RoomManager, roomName, identity string) (livekit.ParticipantSnapshot, error) {
	list, err := rm.ListParticipants(ctx, roomName)
	if err != nil {
		return livekit.ParticipantSnapshot{}, err
	}
	for _, p := range list {
		if p.Identity == identity {
			return p, nil
		}
	}
	return livekit.ParticipantSnapshot{}, livekit.ErrParticipantNotFound
}

func resolveMCPModeration(tracker *presence.Tracker, roomName, identity string, liveMuted bool) presence.ModerationState {
	if tracker != nil {
		if st, ok := tracker.GetModerationState(roomName, identity); ok {
			return st
		}
	}
	return presence.ModerationState{Muted: liveMuted}
}

func setMCPRoomRecordingMetadata(ctx context.Context, rm livekit.RoomManager, roomName string, recording bool) bool {
	if rm == nil {
		return false
	}
	payload := map[string]any{mcpRecordingMetadataKey: recording}
	if rooms, err := rm.ListRooms(ctx); err == nil {
		for _, r := range rooms {
			if r.Name == roomName && strings.TrimSpace(r.Metadata) != "" {
				var existing map[string]any
				if json.Unmarshal([]byte(r.Metadata), &existing) == nil && existing != nil {
					payload = existing
					payload[mcpRecordingMetadataKey] = recording
				}
				break
			}
		}
	}
	raw, err := json.Marshal(payload)
	if err != nil {
		return false
	}
	_, err = rm.UpdateRoomMetadata(ctx, roomName, string(raw))
	return err == nil
}
