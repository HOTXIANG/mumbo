package api

import (
	"errors"
	"net/http"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/mumbo-org/mumbo/server/internal/auth"
)

const maxAuthBodyBytes = 16 << 10 // 16 KiB

// WithAuthStore wires a pluggable auth.Store for users, token families,
// refresh tokens, and invite codes.
func WithAuthStore(store auth.Store) Option {
	return func(s *Server) {
		s.authStore = store
	}
}

// WithAuthService wires a pre-constructed auth.Service.
func WithAuthService(svc *auth.Service) Option {
	return func(s *Server) {
		s.auth = svc
	}
}

// WithAuthRateLimiter overrides the per-IP sliding-window limiter for
// POST /api/v1/auth/session and POST /api/v1/auth/refresh.
func WithAuthRateLimiter(limitPerMin int, now func() time.Time) Option {
	return func(s *Server) {
		s.authLimiter = newClientRateLimiter(limitPerMin, defaultRateLimitWindow, now)
	}
}

func (s *Server) initAuthService() {
	if s.auth != nil {
		return
	}
	if s.authStore == nil {
		s.authStore = auth.NewMemoryStore()
	}
	svc, err := auth.NewService(auth.Options{
		Store:                  s.authStore,
		Mode:                   s.cfg.EffectiveAuthMode(),
		InstancePassphraseHash: s.cfg.InstancePassphraseHash,
		AccessTokenTTL:         s.cfg.AuthAccessTokenTTL,
		RefreshTokenTTL:        s.cfg.AuthRefreshTokenTTL,
		AllowLocalAccounts:     s.cfg.AuthAllowLocalAccounts,
	})
	if err != nil {
		s.logger.Error("failed to initialize auth service", "error", err)
		return
	}
	s.auth = svc
}

type authRefreshRequest struct {
	RefreshToken string `json:"refresh_token"`
}

type authLogoutRequest struct {
	RefreshToken string `json:"refresh_token,omitempty"`
}

func setAuthSecurityHeaders(w http.ResponseWriter) {
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")
}

func extractBearerToken(r *http.Request) (string, bool) {
	raw := strings.TrimSpace(r.Header.Get("Authorization"))
	if raw == "" {
		return "", false
	}
	if len(raw) < 7 || !strings.EqualFold(raw[:7], "bearer ") {
		return "", true
	}
	return strings.TrimSpace(raw[7:]), true
}

func (s *Server) handleCreateAuthSession(w http.ResponseWriter, r *http.Request) {
	setAuthSecurityHeaders(w)
	if s.auth == nil {
		writeError(w, http.StatusServiceUnavailable, "auth_unavailable", "authentication service is not configured")
		return
	}

	var req auth.SessionRequest
	if err := decodeJSONLimit(w, r, &req, maxAuthBodyBytes); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}

	res, err := s.auth.CreateSession(r.Context(), req)
	if err != nil {
		s.writeAuthError(w, err, "create auth session")
		return
	}

	data := map[string]any{
		"user_id":     res.User.ID,
		"auth_method": res.AuthMethod,
		"family_id":   res.FamilyID,
		"source":      "http",
	}
	if res.InviteID != "" {
		data["invite_id"] = res.InviteID
	}
	if s.eventLog != nil {
		s.eventLog.Record("auth_session_created", res.User.ID, data)
	}
	writeJSON(w, http.StatusCreated, res)
}

func (s *Server) handleRefreshAuthSession(w http.ResponseWriter, r *http.Request) {
	setAuthSecurityHeaders(w)
	if s.auth == nil {
		writeError(w, http.StatusServiceUnavailable, "auth_unavailable", "authentication service is not configured")
		return
	}

	var req authRefreshRequest
	if err := decodeJSONLimit(w, r, &req, maxAuthBodyBytes); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}

	res, err := s.auth.RefreshSession(r.Context(), req.RefreshToken)
	if err != nil {
		if errors.Is(err, auth.ErrRefreshTokenReused) && s.eventLog != nil {
			s.eventLog.Record("auth_refresh_reused", "session", map[string]any{
				"reason": "refresh_token_reuse",
				"source": "http",
			})
		}
		s.writeAuthError(w, err, "refresh auth session")
		return
	}

	if s.eventLog != nil {
		s.eventLog.Record("auth_session_refreshed", res.User.ID, map[string]any{
			"user_id":   res.User.ID,
			"family_id": res.FamilyID,
			"source":    "http",
		})
	}
	writeJSON(w, http.StatusOK, res)
}

func (s *Server) handleLogoutAuthSession(w http.ResponseWriter, r *http.Request) {
	setAuthSecurityHeaders(w)
	if s.auth == nil {
		writeError(w, http.StatusServiceUnavailable, "auth_unavailable", "authentication service is not configured")
		return
	}

	accessToken, _ := extractBearerToken(r)
	var req authLogoutRequest
	if err := decodeOptionalJSON(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}

	revokedFamily, err := s.auth.Logout(r.Context(), accessToken, req.RefreshToken)
	if err != nil {
		s.logger.Error("auth logout failed", "error", "auth store error")
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to revoke session")
		return
	}

	if revokedFamily != "" && s.eventLog != nil {
		s.eventLog.Record("auth_session_logout", revokedFamily, map[string]any{
			"family_id": revokedFamily,
			"source":    "http",
		})
	}
	w.WriteHeader(http.StatusNoContent)
}

func (s *Server) handleAuthMe(w http.ResponseWriter, r *http.Request) {
	setAuthSecurityHeaders(w)
	if s.auth == nil {
		writeError(w, http.StatusServiceUnavailable, "auth_unavailable", "authentication service is not configured")
		return
	}

	token, hasHeader := extractBearerToken(r)
	if !hasHeader || token == "" {
		writeError(w, http.StatusUnauthorized, "unauthorized", "valid bearer session token is required")
		return
	}

	me, err := s.auth.AuthenticateAccessToken(r.Context(), token)
	if err != nil {
		s.writeAuthError(w, err, "authenticate session")
		return
	}
	writeJSON(w, http.StatusOK, me)
}

// resolveTokenIdentity enforces hybrid auth session binding and instance access
// policy before minting or refreshing a LiveKit channel join token.
// Returns (effectiveIdentity, effectiveDisplayName, boundUserID, ok).
func (s *Server) resolveTokenIdentity(
	w http.ResponseWriter,
	r *http.Request,
	reqIdentity, reqDisplayName, reqPassphrase string,
) (identity, displayName, userID string, ok bool) {
	displayName = strings.TrimSpace(reqDisplayName)

	rawToken, hasAuthHeader := extractBearerToken(r)
	if hasAuthHeader {
		if rawToken == "" || s.auth == nil {
			writeError(w, http.StatusUnauthorized, "unauthorized", "valid bearer session token is required")
			return "", "", "", false
		}
		me, err := s.auth.AuthenticateAccessToken(r.Context(), rawToken)
		if err != nil {
			s.writeAuthError(w, err, "authenticate channel token request")
			return "", "", "", false
		}
		if displayName == "" {
			displayName = me.User.DisplayName
		}
		if utf8.RuneCountInString(displayName) > maxDisplayNameLen {
			writeError(w, http.StatusBadRequest, "invalid_display_name", "display_name exceeds maximum length")
			return "", "", "", false
		}
		// Strictly bind LiveKit JWT identity to the authenticated stable user_id.
		return me.User.ID, displayName, me.User.ID, true
	}

	if s.auth != nil {
		if s.auth.RequiresSessionForToken() {
			writeError(w, http.StatusUnauthorized, "auth_required", "authenticated session is required; call POST /api/v1/auth/session first")
			return "", "", "", false
		}
		if s.auth.HasInstancePassphrase() {
			if err := s.auth.VerifyInstancePassphrase(reqPassphrase); err != nil {
				s.writeAuthError(w, err, "verify instance passphrase")
				return "", "", "", false
			}
		}
	}

	identity = strings.TrimSpace(reqIdentity)
	if identity == "" {
		writeError(w, http.StatusBadRequest, "invalid_identity", "identity is required")
		return "", "", "", false
	}
	if utf8.RuneCountInString(identity) > maxIdentityLength {
		writeError(w, http.StatusBadRequest, "invalid_identity", "identity exceeds maximum length")
		return "", "", "", false
	}
	if isReservedIdentity(identity) {
		writeError(w, http.StatusForbidden, "identity_reserved", "identity belongs to a registered account; sign in to use it")
		return "", "", "", false
	}
	if utf8.RuneCountInString(displayName) > maxDisplayNameLen {
		writeError(w, http.StatusBadRequest, "invalid_display_name", "display_name exceeds maximum length")
		return "", "", "", false
	}
	return identity, displayName, "", true
}

func (s *Server) writeAuthError(w http.ResponseWriter, err error, op string) {
	switch {
	case errors.Is(err, auth.ErrInvalidInput):
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
	case errors.Is(err, auth.ErrFederationNotImplemented):
		writeError(w, http.StatusNotImplemented, "federation_not_implemented", err.Error())
	case errors.Is(err, auth.ErrLocalAccountsDisabled):
		writeError(w, http.StatusForbidden, "local_accounts_disabled", err.Error())
	case errors.Is(err, auth.ErrPassphraseRequired):
		writeError(w, http.StatusForbidden, "passphrase_required", err.Error())
	case errors.Is(err, auth.ErrInvalidPassphrase):
		writeError(w, http.StatusForbidden, "invalid_passphrase", err.Error())
	case errors.Is(err, auth.ErrInviteRequired):
		writeError(w, http.StatusForbidden, "invite_required", err.Error())
	case errors.Is(err, auth.ErrInvalidInvite):
		writeError(w, http.StatusForbidden, "invalid_invite", err.Error())
	case errors.Is(err, auth.ErrInviteExpired):
		writeError(w, http.StatusForbidden, "invite_expired", err.Error())
	case errors.Is(err, auth.ErrInviteRevoked):
		writeError(w, http.StatusForbidden, "invite_revoked", err.Error())
	case errors.Is(err, auth.ErrInviteExhausted):
		writeError(w, http.StatusForbidden, "invite_exhausted", err.Error())
	case errors.Is(err, auth.ErrInviteNotFound):
		writeError(w, http.StatusNotFound, "invite_not_found", err.Error())
	case errors.Is(err, auth.ErrUsernameTaken):
		writeError(w, http.StatusConflict, "username_taken", err.Error())
	case errors.Is(err, auth.ErrConflict):
		writeError(w, http.StatusConflict, "version_conflict", err.Error())
	case errors.Is(err, auth.ErrInvalidCredentials):
		writeError(w, http.StatusUnauthorized, "invalid_credentials", err.Error())
	case errors.Is(err, auth.ErrRefreshTokenReused):
		writeError(w, http.StatusUnauthorized, "refresh_token_reused", err.Error())
	case errors.Is(err, auth.ErrRefreshTokenExpired):
		writeError(w, http.StatusUnauthorized, "refresh_token_expired", err.Error())
	case errors.Is(err, auth.ErrRefreshTokenInvalid):
		writeError(w, http.StatusUnauthorized, "invalid_refresh_token", err.Error())
	case errors.Is(err, auth.ErrSessionRevoked):
		writeError(w, http.StatusUnauthorized, "session_revoked", err.Error())
	case errors.Is(err, auth.ErrUnauthorized):
		writeError(w, http.StatusUnauthorized, "unauthorized", err.Error())
	default:
		s.logger.Error(op+" failed", "error", "auth internal error")
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to "+op)
	}
}
