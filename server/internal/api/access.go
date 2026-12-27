package api

import (
	"context"
	"errors"
	"net/http"
	"net/netip"
	"strings"

	"github.com/mumbo-org/mumbo/server/internal/acl"
	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	"github.com/mumbo-org/mumbo/server/internal/auth"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/policy"
	"github.com/mumbo-org/mumbo/server/internal/rbac"
)

// channelViewer is an authenticated caller asking to see channel content.
// tokenRoom is the room its join token was issued for.
type channelViewer struct {
	identity   string
	tokenRoom  string
	clientAddr netip.Addr
}

// channelAccessDenial explains why a viewer may not use a channel.
type channelAccessDenial struct {
	code    string
	message string
}

func (s *Server) newChannelViewer(r *http.Request, identity, tokenRoom string) channelViewer {
	v := channelViewer{identity: identity, tokenRoom: tokenRoom}
	if addr, ok := policy.ParseClientAddr(adminauth.ClientIP(r, s.cfg.TrustedProxies)); ok {
		v.clientAddr = addr
	}
	return v
}

// checkChannelContentAccess decides whether viewer may see the content of ch.
// Password-protected channels require a join token issued for that channel,
// because only the token endpoint checks the password. Self-chosen guest names
// are never treated as proof of membership.
func (s *Server) checkChannelContentAccess(ctx context.Context, viewer channelViewer, ch channel.Channel) (acl.EffectivePermissions, *channelAccessDenial, error) {
	if viewer.identity == "" {
		return acl.EffectivePermissions{}, &channelAccessDenial{"unauthorized", "valid bearer join token is required"}, nil
	}
	if _, deactivated := s.resolveRBACSubject(ctx, viewer.identity, nil, false); deactivated {
		return acl.EffectivePermissions{}, &channelAccessDenial{"user_deactivated", "user account is deactivated"}, nil
	}
	if s.policy != nil {
		decision, err := s.policy.CheckAccess(ctx, viewer.identity, viewer.clientAddr)
		if err != nil {
			return acl.EffectivePermissions{}, nil, err
		}
		if !decision.Allowed {
			return acl.EffectivePermissions{}, &channelAccessDenial{decision.Code, decision.Reason}, nil
		}
	}
	perms, err := s.evaluateChannelPermissions(ctx, ch.ID, acl.Subject{Identity: viewer.identity})
	if err != nil {
		return acl.EffectivePermissions{}, nil, err
	}
	if !perms.Enter {
		return perms, &channelAccessDenial{"permission_denied", "channel enter permission denied by ACL"}, nil
	}
	if ch.HasPassword && viewer.tokenRoom != ch.RoomName() {
		return perms, &channelAccessDenial{"channel_membership_required", "a join token for this password-protected channel is required"}, nil
	}
	return perms, nil, nil
}

// requireChannelContentAccess enforces checkChannelContentAccess on an HTTP
// request, optionally also requiring the text_message permission.
func (s *Server) requireChannelContentAccess(w http.ResponseWriter, r *http.Request, viewer channelViewer, ch channel.Channel, requireText bool) bool {
	perms, denial, err := s.checkChannelContentAccess(r.Context(), viewer, ch)
	if err != nil {
		s.logger.Error("channel access check failed", "channel_id", ch.ID, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to evaluate channel access")
		return false
	}
	if denial == nil && requireText && !perms.TextMessage {
		denial = &channelAccessDenial{"permission_denied", "text message permission denied by ACL"}
	}
	if denial == nil {
		return true
	}
	if s.eventLog != nil {
		s.eventLog.Record("channel_access_denied", ch.ID, map[string]any{
			"channel_id": ch.ID,
			"code":       denial.code,
		})
	}
	writeError(w, http.StatusForbidden, denial.code, denial.message)
	return false
}

// canReceivePublicEvent reports whether an SSE subscriber may receive ev.
// Access is evaluated for every delivery, so ACL, password, and ban changes
// apply to connections that are already open. Errors fail closed.
func (s *Server) canReceivePublicEvent(ctx context.Context, viewer channelViewer, ev PublicEvent) bool {
	switch ev.Type {
	case PublicEventChannelCreated, PublicEventChannelUpdated, PublicEventChannelDeleted,
		PublicEventPresenceUpdated,
		PublicEventLiveStreamStarted, PublicEventLiveStreamUpdated, PublicEventLiveStreamEnded,
		PublicEventDirectMessageCreated, PublicEventDirectMessageUpdated, PublicEventDirectMessageDeleted:
		return true
	}
	// Every other type counts as channel content, so new types are filtered
	// unless listed above. Direct events are routed to their participants by the hub.
	if (ev.ReadCursor != nil && ev.ReadCursor.Scope == "direct") ||
		(ev.Typing != nil && ev.Typing.Scope == "direct") ||
		(ev.Reaction != nil && ev.Reaction.Scope == "direct") {
		return true
	}
	if viewer.identity == "" || s.channels == nil {
		return false
	}
	ch, err := s.channels.Get(ev.ChannelID)
	if err != nil {
		return false
	}
	_, denial, err := s.checkChannelContentAccess(ctx, viewer, ch)
	if err != nil {
		s.logger.Error("event stream access check failed", "channel_id", ch.ID, "error", err)
		return false
	}
	return denial == nil
}

// authenticateChannelManager requires a login session. Join tokens are not
// accepted: in optional auth mode a guest can request one under any unregistered
// name. Callers check the permission with requireChannelManagePermission.
func (s *Server) authenticateChannelManager(w http.ResponseWriter, r *http.Request) (string, bool) {
	raw, _ := extractBearerToken(r)
	if raw == "" || s.auth == nil {
		writeError(w, http.StatusUnauthorized, "auth_required", "an authenticated session is required to manage channels")
		return "", false
	}
	me, err := s.auth.AuthenticateAccessToken(r.Context(), raw)
	if err != nil {
		s.writeAuthError(w, err, "authenticate channel manager")
		return "", false
	}
	identity := me.User.ID
	if _, deactivated := s.resolveRBACSubject(r.Context(), identity, nil, false); deactivated {
		writeError(w, http.StatusForbidden, "user_deactivated", "user account is deactivated")
		return "", false
	}
	if !s.enforceMessageAccessPolicy(w, r, "channel_manage", "channels", identity) {
		return "", false
	}
	return identity, true
}

// requireChannelManagePermission checks write_acl for identity on channelID.
func (s *Server) requireChannelManagePermission(w http.ResponseWriter, r *http.Request, identity, channelID, notFoundCode string) bool {
	perms, err := s.evaluateChannelPermissions(r.Context(), channelID, acl.Subject{Identity: identity})
	if err != nil {
		if errors.Is(err, channel.ErrNotFound) {
			writeError(w, http.StatusNotFound, notFoundCode, err.Error())
			return false
		}
		s.logger.Error("channel management permission check failed", "channel_id", channelID, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to evaluate channel permissions")
		return false
	}
	if perms.WriteACL {
		return true
	}
	if s.eventLog != nil {
		s.eventLog.Record("channel_manage_denied", channelID, map[string]any{
			"channel_id": channelID,
			"actor":      identity,
			"code":       "permission_denied",
		})
	}
	writeError(w, http.StatusForbidden, "permission_denied", "channel management permission denied")
	return false
}

// isReservedIdentity reports whether a self-chosen guest identity would collide
// with a server-issued account ID. Role and ACL lookups ignore case, so this
// check does too.
func isReservedIdentity(identity string) bool {
	return strings.HasPrefix(strings.ToLower(strings.TrimSpace(identity)), auth.UserIDPrefix)
}

// evaluateSubject evaluates channel permissions for subject. A guest name proves
// nothing about who is calling, so unless the identity is a server-issued
// account ID (or trusted is set), roles and ACL rules attached to it can only
// restrict the caller: the result never exceeds what an unknown guest has.
func evaluateSubject(
	path []channel.Channel,
	roles map[string]rbac.Role,
	overrides map[string]rbac.ChannelRoleOverrides,
	acls map[string]acl.ChannelACL,
	subject rbac.Subject,
	trusted bool,
) acl.EffectivePermissions {
	perms := rbac.Evaluate(path, roles, overrides, acls, subject)
	if trusted || isReservedIdentity(subject.Identity) {
		return perms
	}
	guest := rbac.Evaluate(path, roles, overrides, acls, rbac.Subject{})
	for _, p := range acl.AllPermissions() {
		perms.Set(p, perms.Get(p) && guest.Get(p))
	}
	return perms
}

// directMessagesAllowed reports whether identity may use direct messages.
// Self-chosen guest names prove nothing about who is calling, so by default
// only server-issued account identities qualify.
func (s *Server) directMessagesAllowed(ctx context.Context, identity string) (bool, error) {
	if s.cfg.GuestDirectMessages {
		return true, nil
	}
	if s.auth == nil {
		return false, nil
	}
	return s.auth.HasUser(ctx, identity)
}

func (s *Server) requireDirectMessagesAllowed(w http.ResponseWriter, r *http.Request, identity string) bool {
	allowed, err := s.directMessagesAllowed(r.Context(), identity)
	if err != nil {
		s.logger.Error("direct message account check failed", "error", "auth store error")
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to verify account")
		return false
	}
	if !allowed {
		writeError(w, http.StatusForbidden, "account_required", "direct messages require a signed-in session")
		return false
	}
	return true
}

// authenticateDirectMessageCaller authenticates a join token and requires an
// identity that is allowed to use direct messages.
func (s *Server) authenticateDirectMessageCaller(w http.ResponseWriter, r *http.Request) (string, bool) {
	identity, ok := s.authenticateJoinToken(w, r)
	if !ok || !s.requireDirectMessagesAllowed(w, r, identity) {
		return "", false
	}
	return identity, true
}

// accessibleBroadcastTargets drops descendant channels the sender may not post
// to. The root channel is checked separately and rejects the whole request.
func (s *Server) accessibleBroadcastTargets(ctx context.Context, viewer channelViewer, rootID string, targets []string) ([]string, error) {
	out := make([]string, 0, len(targets))
	for _, id := range targets {
		if id == rootID {
			out = append(out, id)
			continue
		}
		ch, err := s.channels.Get(id)
		if errors.Is(err, channel.ErrNotFound) {
			continue
		}
		if err != nil {
			return nil, err
		}
		perms, denial, err := s.checkChannelContentAccess(ctx, viewer, ch)
		if err != nil {
			return nil, err
		}
		if denial == nil && perms.TextMessage {
			out = append(out, id)
		}
	}
	return out, nil
}
