package api

import (
	"errors"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	"github.com/mumbo-org/mumbo/server/internal/adminui"
)

const maxAdminLoginBodyBytes = 16 << 10 // 16 KiB

type adminLoginRequest struct {
	Token string `json:"token"`
}

type adminSessionResponse struct {
	Subject    string     `json:"subject"`
	Role       string     `json:"role"`
	AuthMethod string     `json:"auth_method"`
	CSRFToken  string     `json:"csrf_token,omitempty"`
	ExpiresAt  *time.Time `json:"expires_at,omitempty"`
}

func (s *Server) registerAdminRoutes(mux *http.ServeMux) {
	if s.admin == nil {
		return
	}
	wrap := func(h http.Handler) http.Handler {
		return adminSecurityHeadersMiddleware(h)
	}
	mux.Handle("POST /api/v1/admin/auth/login", wrap(http.HandlerFunc(s.handleAdminLogin)))
	mux.Handle("POST /api/v1/admin/auth/logout", wrap(s.admin.RequireRole(adminauth.RoleViewer, http.HandlerFunc(s.handleAdminLogout))))
	mux.Handle("GET /api/v1/admin/auth/me", wrap(s.admin.RequireRole(adminauth.RoleViewer, http.HandlerFunc(s.handleAdminMe))))
	mux.Handle("GET /api/v1/admin/config", wrap(s.admin.RequireRole(adminauth.RoleViewer, http.HandlerFunc(s.handleAdminConfig))))
	mux.Handle("GET /api/v1/admin/overview", wrap(s.admin.RequireRole(adminauth.RoleViewer, http.HandlerFunc(s.handleAdminOverview))))
	mux.Handle("DELETE /api/v1/admin/users/{id}/bio", wrap(s.admin.RequireRole(adminauth.RoleModerator, http.HandlerFunc(s.handleAdminResetUserBio))))
	if s.metrics != nil {
		mux.Handle("GET /metrics", wrap(s.admin.RequireRole(adminauth.RoleViewer, s.metrics.Handler())))
	}
	s.registerAdminRoomRoutes(mux)
	s.registerAdminChannelRoutes(mux)
	s.registerAdminNodeRoutes(mux)
	s.registerAdminAgentRoutes(mux)
	s.registerAdminDiagnosticRoutes(mux)
	s.registerAdminMediaRoutes(mux)
	s.registerAdminAttachmentRoutes(mux)
	s.registerAdminRetentionRoutes(mux)
}

func adminSecurityHeadersMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		adminui.SetSecurityHeaders(w.Header())
		w.Header().Set("Cache-Control", adminui.CacheControlNoStore)
		next.ServeHTTP(w, r)
	})
}

func (s *Server) handleAdminLogin(w http.ResponseWriter, r *http.Request) {
	if !adminauth.IsAllowedOrigin(r.Header.Get("Origin"), r.Host) {
		s.recordAudit(r, "anonymous", "", "admin.login", "session", "forbidden_origin", "denied", nil)
		writeError(w, http.StatusForbidden, "forbidden_origin", "Origin header is not allowed")
		return
	}

	var req adminLoginRequest
	if err := decodeJSONLimit(w, r, &req, maxAdminLoginBodyBytes); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}

	sess, err := s.admin.Login(r.Context(), r, req.Token)
	if err != nil {
		var rlErr *adminauth.RateLimitError
		switch {
		case errors.As(err, &rlErr):
			seconds := int(rlErr.RetryAfter.Seconds())
			if seconds < 1 {
				seconds = 1
			}
			w.Header().Set("Retry-After", strconv.Itoa(seconds))
			s.recordAudit(r, "anonymous", "", "admin.login", "session", "rate_limited", "denied", nil)
			writeError(w, http.StatusTooManyRequests, "rate_limited", "too many login attempts; retry later")
		case errors.Is(err, adminauth.ErrInvalidCredentials):
			s.recordAudit(r, "anonymous", "", "admin.login", "session", "invalid_credentials", "denied", nil)
			writeError(w, http.StatusUnauthorized, "invalid_credentials", "invalid admin credentials")
		default:
			s.logger.Error("admin login failed", "error", "session store error")
			s.recordAudit(r, "anonymous", "", "admin.login", "session", "internal_error", "error", nil)
			writeError(w, http.StatusInternalServerError, "internal_error", "failed to create admin session")
		}
		return
	}

	s.admin.SetSessionCookie(w, r, sess.ID, sess.ExpiresAt)
	s.recordAudit(r, sess.Subject, string(sess.Role), "admin.login", "session", "", "success", map[string]any{
		"auth_method": string(sess.AuthMethod),
	})
	expiresAt := sess.ExpiresAt.UTC()
	writeJSON(w, http.StatusOK, adminSessionResponse{
		Subject:    sess.Subject,
		Role:       string(sess.Role),
		AuthMethod: string(sess.AuthMethod),
		CSRFToken:  sess.CSRFToken,
		ExpiresAt:  &expiresAt,
	})
}

func (s *Server) handleAdminLogout(w http.ResponseWriter, r *http.Request) {
	if err := s.admin.Logout(r.Context(), r); err != nil {
		s.logger.Error("admin logout failed", "error", "session store error")
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to terminate admin session")
		return
	}
	if principal, ok := adminauth.PrincipalFromContext(r.Context()); ok {
		s.recordAudit(r, principal.Subject, string(principal.Role), "admin.logout", "session", "", "success", map[string]any{
			"auth_method": string(principal.AuthMethod),
		})
	}
	s.admin.ClearSessionCookie(w, r)
	w.WriteHeader(http.StatusNoContent)
}

func (s *Server) handleAdminMe(w http.ResponseWriter, r *http.Request) {
	principal, ok := adminauth.PrincipalFromContext(r.Context())
	if !ok {
		writeError(w, http.StatusUnauthorized, "unauthorized", "authentication required")
		return
	}
	resp := adminSessionResponse{
		Subject:    principal.Subject,
		Role:       string(principal.Role),
		AuthMethod: string(principal.AuthMethod),
		CSRFToken:  strings.TrimSpace(principal.CSRFToken),
	}
	if !principal.ExpiresAt.IsZero() {
		expiresAt := principal.ExpiresAt.UTC()
		resp.ExpiresAt = &expiresAt
	}
	writeJSON(w, http.StatusOK, resp)
}
