package api

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strings"

	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	"github.com/mumbo-org/mumbo/server/internal/attachments"
)

const maxAdminAttachmentDeleteBodyBytes = 16 << 10 // 16 KiB

type adminDeleteAttachmentRequest struct {
	Reason string `json:"reason"`
}

type adminDeleteAttachmentResponse struct {
	ID      string `json:"id"`
	Deleted bool   `json:"deleted"`
}

func (s *Server) registerAdminAttachmentRoutes(mux *http.ServeMux) {
	if s.admin == nil {
		return
	}
	wrap := func(h http.Handler) http.Handler {
		return adminSecurityHeadersMiddleware(h)
	}
	mux.Handle("GET /api/v1/admin/attachments/stats", wrap(s.admin.RequireRole(adminauth.RoleViewer, http.HandlerFunc(s.handleAdminAttachmentStats))))
	mux.Handle("DELETE /api/v1/admin/attachments/{id}", wrap(s.admin.RequireRole(adminauth.RoleModerator, http.HandlerFunc(s.handleAdminDeleteAttachment))))
}

func (s *Server) handleAdminAttachmentStats(w http.ResponseWriter, r *http.Request) {
	if s.attachments == nil {
		writeJSON(w, http.StatusOK, attachments.Stats{
			Backend:          "none",
			MaxTotalBytes:    s.cfg.AttachmentMaxTotalBytes,
			MaxUploaderBytes: s.cfg.AttachmentMaxUploaderBytes,
			ByMIMEType:       map[string]int64{},
			BytesByMIMEType:  map[string]int64{},
			ByScope: map[string]int64{
				string(attachments.ScopeChannel): 0,
				string(attachments.ScopeTree):    0,
				string(attachments.ScopeDirect):  0,
				"unbound":                        0,
			},
		})
		return
	}

	provider, ok := s.attachments.(attachments.StatsProvider)
	if !ok {
		writeJSON(w, http.StatusOK, attachments.Stats{
			Backend:          "unknown",
			MaxTotalBytes:    s.cfg.AttachmentMaxTotalBytes,
			MaxUploaderBytes: s.cfg.AttachmentMaxUploaderBytes,
			ByMIMEType:       map[string]int64{},
			BytesByMIMEType:  map[string]int64{},
			ByScope: map[string]int64{
				string(attachments.ScopeChannel): 0,
				string(attachments.ScopeTree):    0,
				string(attachments.ScopeDirect):  0,
				"unbound":                        0,
			},
		})
		return
	}

	stats, err := provider.Stats(r.Context())
	if err != nil {
		s.logger.Error("failed to collect attachment stats", "error", "storage stats error")
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to collect attachment storage statistics")
		return
	}
	if stats.ByMIMEType == nil {
		stats.ByMIMEType = map[string]int64{}
	}
	if stats.BytesByMIMEType == nil {
		stats.BytesByMIMEType = map[string]int64{}
	}
	if stats.ByScope == nil {
		stats.ByScope = map[string]int64{}
	}
	writeJSON(w, http.StatusOK, stats)
}

func (s *Server) handleAdminDeleteAttachment(w http.ResponseWriter, r *http.Request) {
	principal, ok := adminauth.PrincipalFromContext(r.Context())
	if !ok {
		writeError(w, http.StatusUnauthorized, "unauthorized", "authentication required")
		return
	}

	id := strings.TrimSpace(r.PathValue("id"))
	if !attachments.IsValidID(id) {
		writeError(w, http.StatusBadRequest, "invalid_attachment_id", "invalid attachment id")
		return
	}

	var req adminDeleteAttachmentRequest
	if r.Body != nil {
		rawBody, readErr := io.ReadAll(http.MaxBytesReader(w, r.Body, maxAdminAttachmentDeleteBodyBytes))
		if readErr != nil {
			writeError(w, http.StatusBadRequest, "invalid_request", "failed to read request body")
			return
		}
		if len(bytes.TrimSpace(rawBody)) > 0 {
			dec := json.NewDecoder(bytes.NewReader(rawBody))
			dec.DisallowUnknownFields()
			if decErr := dec.Decode(&req); decErr != nil {
				writeError(w, http.StatusBadRequest, "invalid_request", decErr.Error())
				return
			}
			if decErr := dec.Decode(&struct{}{}); !errors.Is(decErr, io.EOF) {
				writeError(w, http.StatusBadRequest, "invalid_request", "request body must contain a single JSON object")
				return
			}
		}
	}

	if s.attachments == nil {
		writeError(w, http.StatusNotFound, "attachment_not_found", "attachment not found")
		return
	}

	meta, err := s.attachments.GetMetadata(r.Context(), id)
	if err != nil {
		switch {
		case errors.Is(err, attachments.ErrInvalidID):
			writeError(w, http.StatusBadRequest, "invalid_attachment_id", "invalid attachment id")
		case errors.Is(err, attachments.ErrExpired):
			writeError(w, http.StatusGone, "attachment_expired", "attachment has expired")
		case errors.Is(err, attachments.ErrNotFound):
			writeError(w, http.StatusNotFound, "attachment_not_found", "attachment not found")
		default:
			s.logger.Error("failed to read attachment metadata for admin takedown", "attachment_id", id)
			writeError(w, http.StatusInternalServerError, "internal_error", "failed to load attachment metadata")
		}
		return
	}

	if err := s.attachments.Delete(r.Context(), id); err != nil {
		s.logger.Error("failed to delete attachment for admin takedown", "attachment_id", id)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to delete attachment")
		return
	}

	reason := strings.TrimSpace(req.Reason)
	scope := string(meta.Scope)
	if scope == "" {
		scope = "unbound"
	}

	// Build privacy-safe audit and event metadata: strictly omit DM participant
	// identities (recipient_identity, uploader_identity) and message references.
	auditMeta := map[string]any{
		"mime_type":  meta.MIMEType,
		"size_bytes": meta.SizeBytes,
		"scope":      scope,
		"referenced": meta.Referenced,
		"encrypted":  meta.Encrypted,
	}
	if meta.Scope != attachments.ScopeDirect && meta.ChannelID != "" {
		auditMeta["channel_id"] = meta.ChannelID
	}

	s.recordAudit(r, principal.Subject, string(principal.Role), "admin.attachment.delete", id, reason, "success", auditMeta)

	if s.eventLog != nil {
		eventData := map[string]any{
			"attachment_id": id,
			"scope":         scope,
			"mime_type":     meta.MIMEType,
			"size_bytes":    meta.SizeBytes,
			"referenced":    meta.Referenced,
			"encrypted":     meta.Encrypted,
			"actor":         principal.Subject,
		}
		if meta.Scope != attachments.ScopeDirect && meta.ChannelID != "" {
			eventData["channel_id"] = meta.ChannelID
		}
		s.eventLog.Record("attachment_deleted", id, eventData)
	}

	writeJSON(w, http.StatusOK, adminDeleteAttachmentResponse{
		ID:      id,
		Deleted: true,
	})
}
