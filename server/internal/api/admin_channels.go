package api

import (
	"errors"
	"net/http"
	"strings"

	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	"github.com/mumbo-org/mumbo/server/internal/channel"
)

func (s *Server) registerAdminChannelRoutes(mux *http.ServeMux) {
	mux.Handle("POST /api/v1/admin/channels", adminSecurityHeadersMiddleware(
		s.admin.RequireRole(adminauth.RoleAdmin, http.HandlerFunc(s.handleAdminCreateChannel)),
	))
	mux.Handle("DELETE /api/v1/admin/channels/{id}", adminSecurityHeadersMiddleware(
		s.admin.RequireRole(adminauth.RoleAdmin, http.HandlerFunc(s.handleAdminDeleteChannel)),
	))
	mux.Handle("PATCH /api/v1/admin/channels/{id}", adminSecurityHeadersMiddleware(
		s.admin.RequireRole(adminauth.RoleModerator, http.HandlerFunc(s.handleAdminPatchChannel)),
	))
}

func (s *Server) handleAdminCreateChannel(w http.ResponseWriter, r *http.Request) {
	if s.channels == nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "channel store is not configured")
		return
	}
	var req channel.CreateRequest
	if err := decodeJSON(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	s.createChannel(w, r, req, "admin")
}

func (s *Server) handleAdminDeleteChannel(w http.ResponseWriter, r *http.Request) {
	id := strings.TrimSpace(r.PathValue("id"))
	if id == "" {
		writeError(w, http.StatusBadRequest, "invalid_channel_id", "channel id is required")
		return
	}
	if s.channels == nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "channel store is not configured")
		return
	}
	s.deleteChannel(w, r, id, "admin")
}

func (s *Server) handleAdminPatchChannel(w http.ResponseWriter, r *http.Request) {
	id := strings.TrimSpace(r.PathValue("id"))
	if id == "" {
		writeError(w, http.StatusBadRequest, "invalid_channel_id", "channel id is required")
		return
	}
	if s.channels == nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "channel store is not configured")
		return
	}

	var req channel.UpdateRequest
	if err := decodeJSON(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if req.VoiceNodeID != nil || req.StreamNodeID != nil {
		if principal, ok := adminauth.PrincipalFromContext(r.Context()); !ok || !principal.Role.Allows(adminauth.RoleAdmin) {
			writeError(w, http.StatusForbidden, "forbidden", "admin role is required to update media node bindings")
			return
		}
		var vid, sid string
		if req.VoiceNodeID != nil {
			vid = *req.VoiceNodeID
		}
		if req.StreamNodeID != nil {
			sid = *req.StreamNodeID
		}
		if !s.validateChannelNodeBindings(w, vid, sid) {
			return
		}
	}

	updated, err := s.channels.Update(id, req)
	if err != nil {
		switch {
		case errors.Is(err, channel.ErrRootProtected):
			writeError(w, http.StatusBadRequest, "root_channel_protected", err.Error())
		case errors.Is(err, channel.ErrCycleDetected):
			writeError(w, http.StatusBadRequest, "channel_cycle", err.Error())
		case errors.Is(err, channel.ErrInvalidInput):
			writeError(w, http.StatusBadRequest, "invalid_channel", err.Error())
		case errors.Is(err, channel.ErrNotFound):
			writeError(w, http.StatusNotFound, "channel_not_found", err.Error())
		case errors.Is(err, channel.ErrParentNotFound):
			writeError(w, http.StatusNotFound, "parent_not_found", err.Error())
		case errors.Is(err, channel.ErrDuplicateName):
			writeError(w, http.StatusConflict, "duplicate_channel_name", err.Error())
		default:
			s.logger.Error("update channel failed", "channel_id", id, "error", err)
			writeError(w, http.StatusInternalServerError, "internal_error", "failed to update channel")
		}
		return
	}

	s.emitAudit(r.Context(), AuditEntry{
		Action:     "channel_updated",
		TargetType: "channel",
		TargetID:   updated.ID,
		RoomName:   updated.RoomName(),
		Metadata: map[string]any{
			"changed_fields": channelChangedFields(req),
			"has_password":   updated.HasPassword,
			"source":         "admin",
		},
	})
	writeJSON(w, http.StatusOK, updated)
}
