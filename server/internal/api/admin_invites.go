package api

import (
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	"github.com/mumbo-org/mumbo/server/internal/auth"
)

func (s *Server) registerAdminInviteRoutes(mux *http.ServeMux) {
	if s.admin == nil {
		return
	}
	s.initAuthService()
	wrap := func(minRole adminauth.Role, h http.HandlerFunc) http.Handler {
		return adminSecurityHeadersMiddleware(s.admin.RequireRole(minRole, h))
	}
	mux.Handle("GET /api/v1/admin/invites", wrap(adminauth.RoleViewer, s.handleAdminListInvites))
	mux.Handle("POST /api/v1/admin/invites", wrap(adminauth.RoleAdmin, s.handleAdminCreateInvite))
	mux.Handle("GET /api/v1/admin/invites/{id}", wrap(adminauth.RoleViewer, s.handleAdminGetInvite))
	mux.Handle("PATCH /api/v1/admin/invites/{id}", wrap(adminauth.RoleAdmin, s.handleAdminUpdateInvite))
	mux.Handle("POST /api/v1/admin/invites/{id}/revoke", wrap(adminauth.RoleAdmin, s.handleAdminRevokeInvite))
	mux.Handle("DELETE /api/v1/admin/invites/{id}", wrap(adminauth.RoleAdmin, s.handleAdminDeleteInvite))
}

type adminInviteListResponse struct {
	Invites []auth.PublicInvite `json:"invites"`
}

type adminCreateInviteRequest struct {
	Label     string     `json:"label,omitempty"`
	Note      string     `json:"note,omitempty"`
	MaxUses   int        `json:"max_uses,omitempty"`
	ExpiresAt *time.Time `json:"expires_at,omitempty"`
}

type adminUpdateInviteRequest struct {
	Label     *string      `json:"label,omitempty"`
	Note      *string      `json:"note,omitempty"`
	MaxUses   *int         `json:"max_uses,omitempty"`
	ExpiresAt optionalTime `json:"expires_at"`
	Version   int64        `json:"version,omitempty"`
}

func (s *Server) handleAdminListInvites(w http.ResponseWriter, r *http.Request) {
	if s.auth == nil {
		writeError(w, http.StatusServiceUnavailable, "auth_unavailable", "authentication service is not configured")
		return
	}
	includeRevoked := true
	if raw := strings.TrimSpace(r.URL.Query().Get("include_revoked")); raw != "" {
		parsed, err := strconv.ParseBool(raw)
		if err != nil {
			writeError(w, http.StatusBadRequest, "invalid_request", "include_revoked must be a boolean")
			return
		}
		includeRevoked = parsed
	}

	invites, err := s.auth.ListInvites(r.Context(), includeRevoked)
	if err != nil {
		s.writeAuthError(w, err, "list invites")
		return
	}
	writeJSON(w, http.StatusOK, adminInviteListResponse{Invites: invites})
}

func (s *Server) handleAdminGetInvite(w http.ResponseWriter, r *http.Request) {
	if s.auth == nil {
		writeError(w, http.StatusServiceUnavailable, "auth_unavailable", "authentication service is not configured")
		return
	}
	id := strings.TrimSpace(r.PathValue("id"))
	inv, err := s.auth.GetInvite(r.Context(), id)
	if err != nil {
		s.writeAuthError(w, err, "get invite")
		return
	}
	setETag(w, inv.Version)
	writeJSON(w, http.StatusOK, inv)
}

func (s *Server) handleAdminCreateInvite(w http.ResponseWriter, r *http.Request) {
	if s.auth == nil {
		writeError(w, http.StatusServiceUnavailable, "auth_unavailable", "authentication service is not configured")
		return
	}
	principal, _ := adminauth.PrincipalFromContext(r.Context())

	var req adminCreateInviteRequest
	if err := decodeOptionalJSON(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}

	res, err := s.auth.CreateInvite(r.Context(), auth.CreateInviteInput{
		Label:     req.Label,
		Note:      req.Note,
		MaxUses:   req.MaxUses,
		ExpiresAt: req.ExpiresAt,
		CreatedBy: principal.Subject,
	})
	if err != nil {
		s.writeAuthError(w, err, "create invite")
		return
	}

	// Never log or record the plaintext invite code.
	meta := map[string]any{
		"invite_id":  res.Invite.ID,
		"max_uses":   res.Invite.MaxUses,
		"has_expiry": res.Invite.ExpiresAt != nil,
		"version":    res.Invite.Version,
	}
	s.recordAudit(r, principal.Subject, string(principal.Role), "invite.create", res.Invite.ID, "", "success", meta)
	if s.eventLog != nil {
		s.eventLog.Record("invite_created", res.Invite.ID, meta)
	}
	setETag(w, res.Invite.Version)
	writeJSON(w, http.StatusCreated, res)
}

func (s *Server) handleAdminUpdateInvite(w http.ResponseWriter, r *http.Request) {
	if s.auth == nil {
		writeError(w, http.StatusServiceUnavailable, "auth_unavailable", "authentication service is not configured")
		return
	}
	principal, _ := adminauth.PrincipalFromContext(r.Context())
	id := strings.TrimSpace(r.PathValue("id"))

	var req adminUpdateInviteRequest
	if err := decodeJSON(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	expectedVersion, err := resolveExpectedVersion(r.Header.Get("If-Match"), req.Version)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}

	input := auth.UpdateInviteInput{
		Label:           req.Label,
		Note:            req.Note,
		MaxUses:         req.MaxUses,
		ExpectedVersion: expectedVersion,
	}
	if req.ExpiresAt.Set {
		if req.ExpiresAt.Value == nil {
			input.ClearExpiresAt = true
		} else {
			input.ExpiresAt = req.ExpiresAt.Value
		}
	}

	updated, err := s.auth.UpdateInvite(r.Context(), id, input)
	if err != nil {
		s.writeAuthError(w, err, "update invite")
		return
	}

	meta := map[string]any{
		"invite_id":  updated.ID,
		"max_uses":   updated.MaxUses,
		"has_expiry": updated.ExpiresAt != nil,
		"version":    updated.Version,
	}
	s.recordAudit(r, principal.Subject, string(principal.Role), "invite.update", updated.ID, "", "success", meta)
	if s.eventLog != nil {
		s.eventLog.Record("invite_updated", updated.ID, meta)
	}
	setETag(w, updated.Version)
	writeJSON(w, http.StatusOK, updated)
}

func (s *Server) handleAdminRevokeInvite(w http.ResponseWriter, r *http.Request) {
	if s.auth == nil {
		writeError(w, http.StatusServiceUnavailable, "auth_unavailable", "authentication service is not configured")
		return
	}
	principal, _ := adminauth.PrincipalFromContext(r.Context())
	id := strings.TrimSpace(r.PathValue("id"))

	queryVersion, err := parseQueryVersion(r)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	expectedVersion, err := resolveExpectedVersion(r.Header.Get("If-Match"), queryVersion)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}

	updated, err := s.auth.RevokeInvite(r.Context(), id, principal.Subject, expectedVersion)
	if err != nil {
		s.writeAuthError(w, err, "revoke invite")
		return
	}

	meta := map[string]any{
		"invite_id": updated.ID,
		"version":   updated.Version,
	}
	s.recordAudit(r, principal.Subject, string(principal.Role), "invite.revoke", updated.ID, "", "success", meta)
	if s.eventLog != nil {
		s.eventLog.Record("invite_revoked", updated.ID, meta)
	}
	setETag(w, updated.Version)
	writeJSON(w, http.StatusOK, updated)
}

func (s *Server) handleAdminDeleteInvite(w http.ResponseWriter, r *http.Request) {
	if s.auth == nil {
		writeError(w, http.StatusServiceUnavailable, "auth_unavailable", "authentication service is not configured")
		return
	}
	principal, _ := adminauth.PrincipalFromContext(r.Context())
	id := strings.TrimSpace(r.PathValue("id"))

	queryVersion, err := parseQueryVersion(r)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	expectedVersion, err := resolveExpectedVersion(r.Header.Get("If-Match"), queryVersion)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}

	deleted, err := s.auth.DeleteInvite(r.Context(), id, expectedVersion)
	if err != nil {
		s.writeAuthError(w, err, "delete invite")
		return
	}

	meta := map[string]any{
		"invite_id": deleted.ID,
		"version":   deleted.Version,
	}
	s.recordAudit(r, principal.Subject, string(principal.Role), "invite.delete", deleted.ID, "", "success", meta)
	if s.eventLog != nil {
		s.eventLog.Record("invite_deleted", deleted.ID, meta)
	}
	w.WriteHeader(http.StatusNoContent)
}
