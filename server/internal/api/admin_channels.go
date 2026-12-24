package api

import (
	"errors"
	"net/http"
	"strings"

	"github.com/HOTXIANG/mumbo/server/internal/adminauth"
	"github.com/HOTXIANG/mumbo/server/internal/channel"
)

func (s *Server) registerAdminChannelRoutes(mux *http.ServeMux) {
	mux.Handle("PATCH /api/v1/admin/channels/{id}", adminSecurityHeadersMiddleware(
		s.admin.RequireRole(adminauth.RoleModerator, http.HandlerFunc(s.handleAdminPatchChannel)),
	))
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

	changedFields := make([]string, 0, 8)
	if req.Name != nil {
		changedFields = append(changedFields, "name")
	}
	if req.Description != nil {
		changedFields = append(changedFields, "description")
	}
	if req.Position != nil {
		changedFields = append(changedFields, "position")
	}
	if req.MaxUsers != nil {
		changedFields = append(changedFields, "max_users")
	}
	if req.E2EEEnabled != nil {
		changedFields = append(changedFields, "e2ee_enabled")
	}
	if req.ParentID != nil {
		changedFields = append(changedFields, "parent_id")
	}
	if req.AudioProfile != nil {
		changedFields = append(changedFields, "audio_profile")
	}
	if req.AllowScreenShare != nil {
		changedFields = append(changedFields, "allow_screen_share")
	}
	if req.AllowVideo != nil {
		changedFields = append(changedFields, "allow_video")
	}

	s.emitAudit(r.Context(), AuditEntry{
		Action:     "channel_updated",
		TargetType: "channel",
		TargetID:   updated.ID,
		RoomName:   updated.RoomName(),
		Metadata: map[string]any{
			"changed_fields": changedFields,
			"source":         "admin",
		},
	})
	writeJSON(w, http.StatusOK, updated)
}
