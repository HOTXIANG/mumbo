package api

import (
	"context"
	"errors"
	"maps"
	"net/http"
	"slices"
	"strings"
	"unicode/utf8"

	"github.com/HOTXIANG/mumbo/server/internal/adminauth"
	"github.com/HOTXIANG/mumbo/server/internal/channel"
	"github.com/HOTXIANG/mumbo/server/internal/livekit"
)

// WithTokenMinter wires a LiveKit TokenMinter for dedicated admin listeners
// serving POST /api/v1/admin/channels/{id}/token.
func WithTokenMinter(minter livekit.TokenMinter) Option {
	return func(s *Server) {
		s.minter = minter
	}
}

func (s *Server) registerAdminGrantRoutes(mux *http.ServeMux) {
	wrap := adminSecurityHeadersMiddleware
	mux.Handle("PUT /api/v1/admin/rooms/{roomName}/metadata", wrap(s.admin.RequireRole(adminauth.RoleModerator, http.HandlerFunc(s.handleAdminUpdateRoomMetadata))))
	mux.Handle("POST /api/v1/admin/rooms/{roomName}/participants/{identity}/subscriptions", wrap(s.admin.RequireRole(adminauth.RoleModerator, http.HandlerFunc(s.handleAdminUpdateSubscriptions))))
	mux.Handle("POST /api/v1/admin/channels/{id}/token", wrap(s.admin.RequireRole(adminauth.RoleAdmin, http.HandlerFunc(s.handleAdminCreateToken))))
}

type adminUpdateRoomMetadataRequest struct {
	Metadata *string `json:"metadata"`
	Reason   string  `json:"reason"`
}

type adminRoomMetadataResponse struct {
	RoomName string `json:"room_name"`
	Metadata string `json:"metadata"`
	OK       bool   `json:"ok"`
}

type adminUpdateSubscriptionsRequest struct {
	TrackSIDs []string `json:"track_sids"`
	Subscribe *bool    `json:"subscribe"`
	Reason    string   `json:"reason"`
}

type adminUpdateSubscriptionsResponse struct {
	RoomName  string   `json:"room_name"`
	Identity  string   `json:"identity"`
	TrackSIDs []string `json:"track_sids"`
	Subscribe bool     `json:"subscribe"`
	OK        bool     `json:"ok"`
}

type adminCreateTokenRequest struct {
	Identity             string            `json:"identity"`
	DisplayName          string            `json:"display_name"`
	Metadata             string            `json:"metadata"`
	Attributes           map[string]string `json:"attributes,omitempty"`
	CanPublish           *bool             `json:"can_publish,omitempty"`
	CanSubscribe         *bool             `json:"can_subscribe,omitempty"`
	CanPublishData       *bool             `json:"can_publish_data,omitempty"`
	CanPublishSources    []string          `json:"can_publish_sources,omitempty"`
	CanUpdateOwnMetadata *bool             `json:"can_update_own_metadata,omitempty"`
	CanSubscribeMetrics  *bool             `json:"can_subscribe_metrics,omitempty"`
	Hidden               bool              `json:"hidden,omitempty"`
	Agent                bool              `json:"agent,omitempty"`
	Recorder             bool              `json:"recorder,omitempty"`
}

func (s *Server) handleAdminUpdateRoomMetadata(w http.ResponseWriter, r *http.Request) {
	roomName := strings.TrimSpace(r.PathValue("roomName"))
	if roomName == "" {
		writeError(w, http.StatusBadRequest, "invalid_room_name", "room name is required")
		return
	}

	var req adminUpdateRoomMetadataRequest
	if err := decodeJSON(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if req.Metadata == nil {
		writeError(w, http.StatusBadRequest, "invalid_metadata", "metadata field is required")
		return
	}
	if err := livekit.ValidateMetadata(*req.Metadata); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_metadata", err.Error())
		return
	}
	reason, ok := validateReason(w, req.Reason)
	if !ok {
		return
	}
	if s.rooms == nil {
		writeError(w, http.StatusServiceUnavailable, "livekit_unavailable", "LiveKit room manager is not configured")
		return
	}

	ctx, cancel := context.WithTimeout(r.Context(), roomCallTimeout)
	defer cancel()
	snap, err := s.rooms.UpdateRoomMetadata(ctx, roomName, *req.Metadata)
	if err != nil {
		switch {
		case errors.Is(err, livekit.ErrRoomNotFound):
			writeError(w, http.StatusNotFound, "room_not_found", "live room not found")
		case errors.Is(err, livekit.ErrInvalidMetadata):
			writeError(w, http.StatusBadRequest, "invalid_metadata", err.Error())
		default:
			s.logger.Error("livekit UpdateRoomMetadata failed", "room_name", roomName, "error", err)
			writeError(w, http.StatusBadGateway, "livekit_error", "LiveKit room metadata update failed")
		}
		return
	}

	resultMeta := *req.Metadata
	if snap != nil {
		resultMeta = snap.Metadata
	}
	s.metrics.RecordModerationAction("update_metadata")
	s.emitAudit(r.Context(), AuditEntry{
		Action:     "room_metadata_updated",
		TargetType: "room",
		TargetID:   roomName,
		RoomName:   roomName,
		Reason:     reason,
		Metadata: map[string]any{
			"metadata_bytes": len(resultMeta),
		},
	})
	writeJSON(w, http.StatusOK, adminRoomMetadataResponse{
		RoomName: roomName,
		Metadata: resultMeta,
		OK:       true,
	})
}

func (s *Server) handleAdminUpdateSubscriptions(w http.ResponseWriter, r *http.Request) {
	roomName, identity, ok := parseRoomParticipantPath(w, r)
	if !ok {
		return
	}

	var req adminUpdateSubscriptionsRequest
	if err := decodeJSON(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if req.Subscribe == nil {
		writeError(w, http.StatusBadRequest, "invalid_request", "subscribe field is required")
		return
	}
	if len(req.TrackSIDs) == 0 {
		writeError(w, http.StatusBadRequest, "invalid_request", "track_sids must contain at least one track SID")
		return
	}
	cleanSIDs := make([]string, 0, len(req.TrackSIDs))
	seen := make(map[string]struct{}, len(req.TrackSIDs))
	for _, raw := range req.TrackSIDs {
		sid := strings.TrimSpace(raw)
		if sid == "" {
			writeError(w, http.StatusBadRequest, "invalid_request", "track_sids must not contain empty values")
			return
		}
		if _, dup := seen[sid]; dup {
			continue
		}
		seen[sid] = struct{}{}
		cleanSIDs = append(cleanSIDs, sid)
	}
	reason, ok := validateReason(w, req.Reason)
	if !ok {
		return
	}
	if s.rooms == nil {
		writeError(w, http.StatusServiceUnavailable, "livekit_unavailable", "LiveKit room manager is not configured")
		return
	}

	ctx, cancel := context.WithTimeout(r.Context(), roomCallTimeout)
	defer cancel()
	if err := s.rooms.UpdateSubscriptions(ctx, roomName, identity, cleanSIDs, *req.Subscribe); err != nil {
		switch {
		case errors.Is(err, livekit.ErrInvalidSubscriptionRequest):
			writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		default:
			writeLiveKitModerationError(w, s.logger, "update_subscriptions", roomName, identity, err)
		}
		return
	}

	s.metrics.RecordModerationAction("update_subscriptions")
	s.emitAudit(r.Context(), AuditEntry{
		Action:     "participant_subscriptions_updated",
		TargetType: "participant",
		TargetID:   identity,
		RoomName:   roomName,
		Reason:     reason,
		Metadata: map[string]any{
			"subscribe":       *req.Subscribe,
			"track_sid_count": len(cleanSIDs),
		},
	})
	writeJSON(w, http.StatusOK, adminUpdateSubscriptionsResponse{
		RoomName:  roomName,
		Identity:  identity,
		TrackSIDs: cleanSIDs,
		Subscribe: *req.Subscribe,
		OK:        true,
	})
}

func (s *Server) handleAdminCreateToken(w http.ResponseWriter, r *http.Request) {
	id := strings.TrimSpace(r.PathValue("id"))
	if id == "" {
		writeError(w, http.StatusBadRequest, "invalid_channel_id", "channel id is required")
		return
	}
	if s.channels == nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "channel store is not configured")
		return
	}
	if s.minter == nil {
		writeError(w, http.StatusServiceUnavailable, "token_minter_unavailable", "LiveKit token minter is not configured")
		return
	}

	ch, err := s.channels.Get(id)
	if err != nil {
		if errors.Is(err, channel.ErrNotFound) {
			writeError(w, http.StatusNotFound, "channel_not_found", err.Error())
			return
		}
		s.logger.Error("lookup channel failed", "channel_id", id, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to look up channel")
		return
	}

	var req adminCreateTokenRequest
	if err := decodeJSON(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if ch.E2EEEnabled && (req.Agent || req.Recorder) {
		writeError(w, http.StatusConflict, "e2ee_incompatible_grant", "agent and recorder tokens cannot join E2EE-enabled channels")
		return
	}

	identity := strings.TrimSpace(req.Identity)
	if identity == "" || utf8.RuneCountInString(identity) > maxIdentityLength {
		writeError(w, http.StatusBadRequest, "invalid_identity", "identity is required and must not exceed maximum length")
		return
	}
	displayName := strings.TrimSpace(req.DisplayName)
	if utf8.RuneCountInString(displayName) > maxDisplayNameLen {
		writeError(w, http.StatusBadRequest, "invalid_display_name", "display_name exceeds maximum length")
		return
	}
	if err := livekit.ValidateMetadata(req.Metadata); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_metadata", err.Error())
		return
	}
	attrs, err := livekit.ValidateAttributes(req.Attributes)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_attributes", err.Error())
		return
	}
	sources, err := livekit.NormalizePublishSources(req.CanPublishSources)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_publish_sources", err.Error())
		return
	}

	res, err := s.minter.MintJoinToken(livekit.TokenRequest{
		Identity:             identity,
		DisplayName:          displayName,
		RoomName:             ch.RoomName(),
		Metadata:             req.Metadata,
		Attributes:           attrs,
		CanPublish:           req.CanPublish,
		CanSubscribe:         req.CanSubscribe,
		CanPublishData:       req.CanPublishData,
		CanPublishSources:    sources,
		CanUpdateOwnMetadata: req.CanUpdateOwnMetadata,
		CanSubscribeMetrics:  req.CanSubscribeMetrics,
		Hidden:               req.Hidden,
		Agent:                req.Agent,
		Recorder:             req.Recorder,
	})
	if err != nil {
		s.metrics.RecordTokenMint(false)
		switch {
		case errors.Is(err, livekit.ErrInvalidMetadata):
			writeError(w, http.StatusBadRequest, "invalid_metadata", err.Error())
		case errors.Is(err, livekit.ErrInvalidAttributes):
			writeError(w, http.StatusBadRequest, "invalid_attributes", err.Error())
		case errors.Is(err, livekit.ErrInvalidPublishSource):
			writeError(w, http.StatusBadRequest, "invalid_publish_sources", err.Error())
		default:
			s.logger.Error("mint privileged livekit token failed", "channel_id", ch.ID, "error", err)
			writeError(w, http.StatusInternalServerError, "token_mint_failed", "failed to issue join token")
		}
		return
	}

	s.metrics.RecordTokenMint(true)
	auditMeta := map[string]any{
		"channel_id": ch.ID,
		"hidden":     req.Hidden,
		"agent":      req.Agent,
		"recorder":   req.Recorder,
	}
	if len(sources) > 0 {
		auditMeta["can_publish_sources"] = sources
	}
	if len(attrs) > 0 {
		auditMeta["attribute_keys"] = slices.Sorted(maps.Keys(attrs))
	}
	s.emitAudit(r.Context(), AuditEntry{
		Action:     "privileged_token_minted",
		TargetType: "participant",
		TargetID:   res.Identity,
		RoomName:   res.RoomName,
		Metadata:   auditMeta,
	})
	audioProfile := channel.EffectiveAudioProfile(ch.AudioProfile)
	audioPreset := audioProfile.Preset()
	writeJSON(w, http.StatusOK, joinTokenResponse{
		URL:          s.cfg.LiveKitURL,
		Token:        res.Token,
		ChannelID:    ch.ID,
		RoomName:     res.RoomName,
		Identity:     res.Identity,
		DisplayName:  res.DisplayName,
		AudioProfile: audioProfile,
		AudioPreset:  &audioPreset,
		E2EEEnabled:  ch.E2EEEnabled,
		E2EEMode:     ch.E2EEMode,
		ExpiresAt:    res.ExpiresAt,
	})
}
