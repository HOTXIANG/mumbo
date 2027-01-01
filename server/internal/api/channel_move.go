package api

import (
	"errors"
	"net/http"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/mumbo-org/mumbo/server/internal/acl"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
)

const (
	defaultChannelMoveRateLimitPerMin = 60
	aclMoveActorRole                  = "acl_move"
)

type moveChannelParticipantRequest struct {
	TargetChannelID string `json:"target_channel_id"`
	Reason          string `json:"reason"`
	Password        string `json:"password"`
}

// WithChannelMoveRateLimiter overrides the per-IP sliding-window limiter for
// POST /api/v1/channels/{id}/participants/{identity}/move. A non-positive
// limitPerMin disables limiting.
func WithChannelMoveRateLimiter(limitPerMin int, now func() time.Time) Option {
	return func(s *Server) {
		s.channelMoveLimiter = newClientRateLimiter(limitPerMin, defaultRateLimitWindow, now)
	}
}

func (s *Server) handleMoveChannelParticipant(w http.ResponseWriter, r *http.Request) {
	// Caller identity comes strictly from the verified HS256 LiveKit join JWT sub;
	// headers (X-Mumbo-Identity), query params, and JSON body fields are never trusted.
	callerIdentity, callerRoom, ok := s.authenticateJoinTokenWithRoom(w, r)
	if !ok {
		return
	}
	if livekit.IsLoopbackRoom(callerRoom) {
		writeError(w, http.StatusForbidden, "forbidden", "loopback tokens cannot move participants")
		return
	}

	sourceChannelID := strings.TrimSpace(r.PathValue("id"))
	if sourceChannelID == "" {
		writeError(w, http.StatusBadRequest, "invalid_channel_id", "source channel id is required")
		return
	}
	identity := strings.TrimSpace(r.PathValue("identity"))
	if identity == "" || utf8.RuneCountInString(identity) > maxIdentityLength {
		writeError(w, http.StatusBadRequest, "invalid_identity", "participant identity is invalid")
		return
	}
	if rejectReservedMixerIdentity(w, identity) {
		return
	}

	var req moveChannelParticipantRequest
	if err := decodeJSON(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	targetChannelID := strings.TrimSpace(req.TargetChannelID)
	if targetChannelID == "" {
		writeError(w, http.StatusBadRequest, "invalid_request", "target_channel_id is required")
		return
	}
	reason, ok := validateReason(w, req.Reason)
	if !ok {
		return
	}

	if !s.enforceMessageAccessPolicy(w, r, "channel_move", sourceChannelID, callerIdentity) {
		return
	}
	if _, deactivated := s.resolveRBACSubject(r.Context(), callerIdentity, nil, false); deactivated {
		if s.eventLog != nil {
			s.eventLog.Record("channel_move_denied", sourceChannelID, map[string]any{
				"channel_id": sourceChannelID,
				"actor":      callerIdentity,
				"code":       "user_deactivated",
			})
		}
		writeError(w, http.StatusForbidden, "user_deactivated", "user account is deactivated")
		return
	}

	if s.channels == nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "channel store is not configured")
		return
	}
	source, err := s.channels.Get(sourceChannelID)
	if err != nil {
		if errors.Is(err, channel.ErrNotFound) {
			writeError(w, http.StatusNotFound, "channel_not_found", err.Error())
			return
		}
		s.logger.Error("lookup source channel failed", "channel_id", sourceChannelID, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to look up source channel")
		return
	}
	target, err := s.channels.Get(targetChannelID)
	if err != nil {
		if errors.Is(err, channel.ErrNotFound) {
			writeError(w, http.StatusNotFound, "channel_not_found", err.Error())
			return
		}
		s.logger.Error("lookup target channel failed", "channel_id", targetChannelID, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to look up target channel")
		return
	}
	if target.RoomName() == source.RoomName() {
		writeError(w, http.StatusBadRequest, "invalid_request", "participant is already in target channel")
		return
	}

	callerSubject := acl.Subject{Identity: callerIdentity}
	sourcePerms, err := s.evaluateChannelPermissions(r.Context(), source.ID, callerSubject)
	if err != nil {
		s.logger.Error("source channel ACL evaluation failed", "channel_id", source.ID, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to evaluate source channel ACL")
		return
	}
	if !sourcePerms.Move {
		if s.eventLog != nil {
			s.eventLog.Record("channel_move_denied", source.ID, map[string]any{
				"channel_id":        source.ID,
				"target_channel_id": target.ID,
				"actor":             callerIdentity,
				"code":              "move_permission_denied",
			})
		}
		writeError(w, http.StatusForbidden, "move_permission_denied", "move permission denied on source channel")
		return
	}
	targetCallerPerms, err := s.evaluateChannelPermissions(r.Context(), target.ID, callerSubject)
	if err != nil {
		s.logger.Error("target channel ACL evaluation failed", "channel_id", target.ID, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to evaluate target channel ACL")
		return
	}
	if !targetCallerPerms.Move {
		if s.eventLog != nil {
			s.eventLog.Record("channel_move_denied", target.ID, map[string]any{
				"channel_id":        source.ID,
				"target_channel_id": target.ID,
				"actor":             callerIdentity,
				"code":              "move_permission_denied",
			})
		}
		writeError(w, http.StatusForbidden, "move_permission_denied", "move permission denied on target channel")
		return
	}

	targetPerms, ok := s.enforceChannelEnterACL(w, r, target.ID, identity)
	if !ok {
		return
	}

	// Never log, echo, or audit req.Password.
	if err := target.VerifyPassword(req.Password); err != nil {
		if errors.Is(err, channel.ErrPasswordRequired) {
			writeError(w, http.StatusForbidden, "channel_password_required", "target channel password is required")
			return
		}
		writeError(w, http.StatusForbidden, "invalid_channel_password", "invalid target channel password")
		return
	}

	if target.MaxUsers > 0 && s.presence != nil {
		if !s.presence.HasParticipant(target.RoomName(), identity) &&
			s.presence.RoomParticipantCount(target.RoomName()) >= target.MaxUsers {
			writeError(w, http.StatusConflict, "channel_full", "target channel has reached max_users capacity")
			return
		}
	}

	if s.rooms == nil {
		writeError(w, http.StatusServiceUnavailable, "livekit_unavailable", "LiveKit room manager is not configured")
		return
	}

	s.executeParticipantMove(w, r, source.RoomName(), identity, target, reason, callerIdentity, aclMoveActorRole, &targetPerms)
}
