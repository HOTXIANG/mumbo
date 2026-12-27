package api

import (
	"context"
	"errors"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/acl"
	"github.com/mumbo-org/mumbo/server/internal/auth"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/rbac"
)

const (
	defaultInviteTTL  = 24 * time.Hour
	minInviteTTL      = time.Minute
	maxInviteTTL      = 7 * 24 * time.Hour
	defaultInviteUses = 10
	maxInviteUses     = 100

	// Each account may create inviteCreateLimit invites per inviteCreateWindow.
	inviteCreateLimit  = 10
	inviteCreateWindow = time.Hour
)

type createChannelInviteRequest struct {
	ExpiresInSeconds *int64 `json:"expires_in_seconds,omitempty"`
	MaxUses          *int   `json:"max_uses,omitempty"`
}

type createChannelInviteResponse struct {
	auth.CreateInviteResult
	Link string `json:"link"`
}

type channelInviteListResponse struct {
	Invites []auth.PublicInvite `json:"invites"`
}

// authenticateInviteAccount requires an account session that is neither a guest,
// banned, nor deactivated. A channel join token is not enough.
func (s *Server) authenticateInviteAccount(w http.ResponseWriter, r *http.Request, target string) (auth.PublicUser, bool) {
	setAuthSecurityHeaders(w)
	if s.auth == nil {
		writeError(w, http.StatusServiceUnavailable, "auth_unavailable", "authentication service is not configured")
		return auth.PublicUser{}, false
	}
	token, _ := extractBearerToken(r)
	me, err := s.auth.AuthenticateAccessToken(r.Context(), token)
	if err != nil {
		s.writeAuthError(w, err, "authenticate session")
		return auth.PublicUser{}, false
	}
	if me.User.Provider == auth.ProviderGuest {
		writeError(w, http.StatusForbidden, "account_required", "guests cannot manage invites")
		return auth.PublicUser{}, false
	}
	if !s.enforceMessageAccessPolicy(w, r, "invite", target, me.User.ID) {
		return auth.PublicUser{}, false
	}
	if _, deactivated := s.resolveRBACSubject(r.Context(), me.User.ID, nil, false); deactivated {
		writeError(w, http.StatusForbidden, "user_deactivated", "user account is deactivated")
		return auth.PublicUser{}, false
	}
	return me.User, true
}

// inviteChannel loads the path's channel and writes the error response when ok is false.
func (s *Server) inviteChannel(w http.ResponseWriter, r *http.Request) (ch channel.Channel, ok bool) {
	id := strings.TrimSpace(r.PathValue("id"))
	ch, err := s.channels.Get(id)
	if err != nil {
		if errors.Is(err, channel.ErrNotFound) {
			writeError(w, http.StatusNotFound, "channel_not_found", err.Error())
			return ch, false
		}
		s.logger.Error("lookup channel failed", "channel_id", id, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to look up channel")
		return ch, false
	}
	return ch, true
}

func (s *Server) handleCreateChannelInvite(w http.ResponseWriter, r *http.Request) {
	user, ok := s.authenticateInviteAccount(w, r, r.PathValue("id"))
	if !ok {
		return
	}
	ch, ok := s.inviteChannel(w, r)
	if !ok {
		return
	}

	// Registered accounts that administrators have not added to the user
	// directory count as members. Directory roles win when there is an entry.
	subject := acl.Subject{Identity: user.ID}
	if user.Provider == auth.ProviderLocal {
		subject.Roles = []string{rbac.RoleMember}
	}
	perms, err := s.evaluateChannelPermissions(r.Context(), ch.ID, subject)
	if err != nil {
		s.logger.Error("invite permission evaluation failed", "channel_id", ch.ID, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to evaluate channel permissions")
		return
	}
	if !perms.Enter || !perms.CreateInvite {
		writeError(w, http.StatusForbidden, "permission_denied", "create invite permission denied by ACL")
		return
	}

	var req createChannelInviteRequest
	if err := decodeOptionalJSON(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	ttl, uses := defaultInviteTTL, defaultInviteUses
	if req.ExpiresInSeconds != nil {
		// Compare in seconds: converting a huge value to a Duration would overflow.
		seconds := *req.ExpiresInSeconds
		if seconds < int64(minInviteTTL/time.Second) || seconds > int64(maxInviteTTL/time.Second) {
			writeError(w, http.StatusBadRequest, "invalid_request", "expires_in_seconds must be between 60 and 604800")
			return
		}
		ttl = time.Duration(seconds) * time.Second
	}
	if req.MaxUses != nil {
		uses = *req.MaxUses
		if uses < 1 || uses > maxInviteUses {
			writeError(w, http.StatusBadRequest, "invalid_request", "max_uses must be between 1 and 100")
			return
		}
	}
	if allowed, retryAfter := s.inviteLimiter.Allow(user.ID); !allowed {
		secs := retryAfterSeconds(retryAfter)
		w.Header().Set("Retry-After", strconv.Itoa(secs))
		s.eventLog.Record("rate_limited", "invite_create", map[string]any{
			"scope":               "invite_create",
			"method":              r.Method,
			"retry_after_seconds": secs,
		})
		writeError(w, http.StatusTooManyRequests, "rate_limited", "too many invites created; retry later")
		return
	}

	expiresAt := time.Now().Add(ttl)
	res, err := s.auth.CreateInvite(r.Context(), auth.CreateInviteInput{
		MaxUses:   uses,
		ExpiresAt: &expiresAt,
		CreatedBy: user.ID,
		ChannelID: ch.ID,
	})
	if err != nil {
		s.writeAuthError(w, err, "create invite")
		return
	}
	// The channel may have been deleted before the invite was stored, in which
	// case the deletion listener did not see it.
	if _, err := s.channels.Get(ch.ID); err != nil {
		s.revokeChannelInvites(ch.ID)
		writeError(w, http.StatusNotFound, "channel_not_found", channel.ErrNotFound.Error())
		return
	}

	s.recordInviteChange(r, user.ID, "create", res.Invite)
	writeJSON(w, http.StatusCreated, createChannelInviteResponse{
		CreateInviteResult: res,
		Link:               inviteLink(r, ch.ID, res.Code),
	})
}

func (s *Server) handleListChannelInvites(w http.ResponseWriter, r *http.Request) {
	user, ok := s.authenticateInviteAccount(w, r, r.PathValue("id"))
	if !ok {
		return
	}
	ch, ok := s.inviteChannel(w, r)
	if !ok {
		return
	}
	invites, err := s.auth.ListChannelInvites(r.Context(), ch.ID, user.ID)
	if err != nil {
		s.writeAuthError(w, err, "list invites")
		return
	}
	writeJSON(w, http.StatusOK, channelInviteListResponse{Invites: invites})
}

func (s *Server) handleRevokeOwnInvite(w http.ResponseWriter, r *http.Request) {
	id := strings.TrimSpace(r.PathValue("id"))
	user, ok := s.authenticateInviteAccount(w, r, id)
	if !ok {
		return
	}
	inv, err := s.auth.RevokeOwnInvite(r.Context(), id, user.ID)
	if err != nil {
		s.writeAuthError(w, err, "revoke invite")
		return
	}
	s.recordInviteChange(r, user.ID, "revoke", inv)
	w.WriteHeader(http.StatusNoContent)
}

// recordInviteChange writes the audit entry and event. Neither holds the code.
func (s *Server) recordInviteChange(r *http.Request, actor, action string, inv auth.PublicInvite) {
	meta := map[string]any{
		"invite_id":  inv.ID,
		"channel_id": inv.ChannelID,
		"max_uses":   inv.MaxUses,
		"version":    inv.Version,
	}
	s.recordAudit(r, actor, "user", "invite."+action, inv.ID, "", "success", meta)
	s.eventLog.Record("invite_"+action+"d", inv.ID, meta)
}

// revokeInvitesOfDeletedChannel runs for every way a channel can be deleted.
func (s *Server) revokeInvitesOfDeletedChannel(ev channel.ChangeEvent) {
	if ev.Type == channel.EventDeleted {
		s.revokeChannelInvites(ev.ChannelID)
	}
}

func (s *Server) revokeChannelInvites(channelID string) {
	if s.auth == nil {
		return
	}
	ids, err := s.auth.RevokeChannelInvites(context.Background(), channelID, "channel_deleted")
	if err != nil {
		s.logger.Error("revoke invites of deleted channel failed", "channel_id", channelID, "error", "auth store error")
		return
	}
	for _, id := range ids {
		s.eventLog.Record("invite_revoked", id, map[string]any{
			"invite_id":  id,
			"channel_id": channelID,
			"reason":     "channel_deleted",
		})
	}
}

// inviteLink builds the join link on the address the caller used. The forwarded
// scheme needs no trusted proxy because only the caller sees the result.
func inviteLink(r *http.Request, channelID, code string) string {
	scheme := "http"
	if r.TLS != nil || strings.EqualFold(r.Header.Get("X-Forwarded-Proto"), "https") {
		scheme = "https"
	}
	link := url.URL{
		Scheme:   scheme,
		Host:     r.Host,
		Path:     "/join",
		RawQuery: "channel=" + url.QueryEscape(channelID) + "&invite=" + url.QueryEscape(code),
	}
	return link.String()
}
