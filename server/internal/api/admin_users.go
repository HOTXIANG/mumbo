package api

import (
	"context"
	"errors"
	"net/http"
	"strconv"
	"strings"
	"unicode/utf8"

	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/rbac"
	"github.com/mumbo-org/mumbo/server/internal/users"
)

// WithUserStore wires a custom users.Store for registered user management.
func WithUserStore(store users.Store) Option {
	return func(s *Server) {
		s.users = store
	}
}

// WithSessionRevoker wires an optional users.SessionRevoker invoked when a
// registered user is deactivated or deleted.
func WithSessionRevoker(revoker users.SessionRevoker) Option {
	return func(s *Server) {
		s.sessionRevoker = revoker
	}
}

func (s *Server) registerAdminUserRoutes(mux *http.ServeMux) {
	if s.admin == nil {
		return
	}
	if s.users == nil {
		s.users = users.NewMemoryStore()
	}
	wrapRead := func(minRole adminauth.Role, h http.HandlerFunc) http.Handler {
		return adminSecurityHeadersMiddleware(s.admin.RequireRole(minRole, h))
	}
	wrapMutate := func(minRole adminauth.Role, action string, h http.HandlerFunc) http.Handler {
		limited := s.rateLimitMiddleware(action, s.adminMutationLimiter, h)
		return adminSecurityHeadersMiddleware(s.admin.RequireRole(minRole, limited))
	}

	mux.Handle("GET /api/v1/admin/users", wrapRead(adminauth.RoleViewer, s.handleAdminListUsers))
	mux.Handle("POST /api/v1/admin/users", wrapMutate(adminauth.RoleAdmin, "admin_user_create", s.handleAdminCreateUser))
	mux.Handle("GET /api/v1/admin/users/{userId}", wrapRead(adminauth.RoleViewer, s.handleAdminGetUser))
	mux.Handle("PATCH /api/v1/admin/users/{userId}", wrapMutate(adminauth.RoleAdmin, "admin_user_update", s.handleAdminUpdateUser))
	mux.Handle("DELETE /api/v1/admin/users/{userId}", wrapMutate(adminauth.RoleAdmin, "admin_user_delete", s.handleAdminDeleteUser))
}

type adminCreateUserRequest struct {
	ID          string   `json:"id,omitempty"`
	Identity    string   `json:"identity"`
	DisplayName string   `json:"display_name,omitempty"`
	Roles       []string `json:"roles,omitempty"`
}

type adminUpdateUserRequest struct {
	DisplayName *string       `json:"display_name,omitempty"`
	Roles       *[]string     `json:"roles,omitempty"`
	Status      *users.Status `json:"status,omitempty"`
	Reason      string        `json:"reason,omitempty"`
	Version     int64         `json:"version,omitempty"`
}

type adminDeleteUserRequest struct {
	Reason  string `json:"reason,omitempty"`
	Version int64  `json:"version,omitempty"`
}

type adminUserMutationResponse struct {
	users.User
	RevokedSessions   int            `json:"revoked_sessions"`
	DisconnectedRooms []string       `json:"disconnected_rooms"`
	SyncedRooms       int            `json:"synced_rooms"`
	SyncErrors        []aclSyncError `json:"sync_errors"`
}

type adminDeleteUserResponse struct {
	Deleted           bool           `json:"deleted"`
	UserID            string         `json:"user_id"`
	Identity          string         `json:"identity"`
	RevokedSessions   int            `json:"revoked_sessions"`
	DisconnectedRooms []string       `json:"disconnected_rooms"`
	SyncErrors        []aclSyncError `json:"sync_errors"`
}

func (s *Server) handleAdminListUsers(w http.ResponseWriter, r *http.Request) {
	q := users.ListQuery{
		Search: strings.TrimSpace(r.URL.Query().Get("q")),
		Role:   strings.TrimSpace(r.URL.Query().Get("role")),
		Status: users.Status(strings.TrimSpace(r.URL.Query().Get("status"))),
	}
	if rawLimit := strings.TrimSpace(r.URL.Query().Get("limit")); rawLimit != "" {
		v, err := strconv.Atoi(rawLimit)
		if err != nil || v <= 0 {
			writeError(w, http.StatusBadRequest, "invalid_request", "limit must be a positive integer")
			return
		}
		q.Limit = v
	}
	if rawOffset := strings.TrimSpace(r.URL.Query().Get("offset")); rawOffset != "" {
		v, err := strconv.Atoi(rawOffset)
		if err != nil || v < 0 {
			writeError(w, http.StatusBadRequest, "invalid_request", "offset must be a non-negative integer")
			return
		}
		q.Offset = v
	}

	result, err := s.users.List(r.Context(), q)
	if err != nil {
		s.writeUserError(w, err, "list users")
		return
	}
	writeJSON(w, http.StatusOK, result)
}

func (s *Server) handleAdminGetUser(w http.ResponseWriter, r *http.Request) {
	userID := strings.TrimSpace(r.PathValue("userId"))
	u, err := s.users.Get(r.Context(), userID)
	if err != nil {
		s.writeUserError(w, err, "get user")
		return
	}
	setETag(w, u.Version)
	writeJSON(w, http.StatusOK, u)
}

func (s *Server) handleAdminCreateUser(w http.ResponseWriter, r *http.Request) {
	principal, _ := adminauth.PrincipalFromContext(r.Context())
	var req adminCreateUserRequest
	if err := decodeJSON(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if len(req.Roles) > 0 {
		if err := s.validateRolesExist(r.Context(), req.Roles); err != nil {
			writeError(w, http.StatusBadRequest, "invalid_role", err.Error())
			return
		}
	}

	created, err := s.users.Create(r.Context(), users.CreateInput{
		ID:          req.ID,
		Identity:    req.Identity,
		DisplayName: req.DisplayName,
		Roles:       req.Roles,
	})
	if err != nil {
		s.writeUserError(w, err, "create user")
		return
	}

	meta := map[string]any{
		"user_id":  created.ID,
		"identity": created.Identity,
		"roles":    created.Roles,
		"version":  created.Version,
	}
	s.recordAudit(r, principal.Subject, string(principal.Role), "admin.user.create", created.ID, "", "success", meta)
	s.emitPolicyAudit(r.Context(), "user_created", principal, created.ID, meta)
	setETag(w, created.Version)
	writeJSON(w, http.StatusCreated, created)
}

func (s *Server) handleAdminUpdateUser(w http.ResponseWriter, r *http.Request) {
	principal, _ := adminauth.PrincipalFromContext(r.Context())
	userID := strings.TrimSpace(r.PathValue("userId"))

	var req adminUpdateUserRequest
	if err := decodeJSON(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	reason := strings.TrimSpace(req.Reason)
	if utf8.RuneCountInString(reason) > maxModerationReasonLen {
		writeError(w, http.StatusBadRequest, "invalid_request", "reason exceeds maximum length")
		return
	}

	expectedVersion, err := resolveExpectedVersion(r.Header.Get("If-Match"), req.Version)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if req.Roles != nil {
		if err := s.validateRolesExist(r.Context(), *req.Roles); err != nil {
			writeError(w, http.StatusBadRequest, "invalid_role", err.Error())
			return
		}
	}

	updated, err := s.users.Update(r.Context(), userID, users.UpdateInput{
		DisplayName:     req.DisplayName,
		Roles:           req.Roles,
		Status:          req.Status,
		ExpectedVersion: expectedVersion,
	})
	if err != nil {
		s.writeUserError(w, err, "update user")
		return
	}

	revokedSessions := 0
	disconnectedRooms := []string{}
	syncedRooms := 0
	syncErrors := []aclSyncError{}
	action := "admin.user.update"

	if updated.Status == users.StatusDeactivated {
		action = "admin.user.deactivate"
		revokedSessions, disconnectedRooms, syncErrors = s.revokeAndDisconnectUser(r.Context(), updated.ID, updated.Identity, "user_deactivated")
	} else if req.Roles != nil {
		syncedRooms, syncErrors = s.syncIdentityPermissions(r.Context(), updated.Identity)
	}

	meta := map[string]any{
		"user_id":            updated.ID,
		"identity":           updated.Identity,
		"status":             string(updated.Status),
		"roles":              updated.Roles,
		"version":            updated.Version,
		"revoked_sessions":   revokedSessions,
		"disconnected_rooms": len(disconnectedRooms),
		"synced_rooms":       syncedRooms,
		"sync_error_count":   len(syncErrors),
	}
	s.recordAudit(r, principal.Subject, string(principal.Role), action, updated.ID, reason, "success", meta)
	s.emitPolicyAudit(r.Context(), action, principal, updated.ID, meta)
	setETag(w, updated.Version)
	writeJSON(w, http.StatusOK, adminUserMutationResponse{
		User:              updated,
		RevokedSessions:   revokedSessions,
		DisconnectedRooms: disconnectedRooms,
		SyncedRooms:       syncedRooms,
		SyncErrors:        syncErrors,
	})
}

func (s *Server) handleAdminDeleteUser(w http.ResponseWriter, r *http.Request) {
	principal, _ := adminauth.PrincipalFromContext(r.Context())
	userID := strings.TrimSpace(r.PathValue("userId"))

	var req adminDeleteUserRequest
	if err := decodeOptionalJSON(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	reason := strings.TrimSpace(req.Reason)
	if utf8.RuneCountInString(reason) > maxModerationReasonLen {
		writeError(w, http.StatusBadRequest, "invalid_request", "reason exceeds maximum length")
		return
	}

	queryVersion, err := parseQueryVersion(r)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if req.Version > 0 && queryVersion > 0 && req.Version != queryVersion {
		writeError(w, http.StatusBadRequest, "invalid_request", "version query parameter does not match request body version")
		return
	}
	explicitVersion := req.Version
	if explicitVersion == 0 {
		explicitVersion = queryVersion
	}
	expectedVersion, err := resolveExpectedVersion(r.Header.Get("If-Match"), explicitVersion)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}

	deleted, err := s.users.Delete(r.Context(), userID, expectedVersion)
	if err != nil {
		s.writeUserError(w, err, "delete user")
		return
	}

	revokedSessions, disconnectedRooms, syncErrors := s.revokeAndDisconnectUser(r.Context(), deleted.ID, deleted.Identity, "user_deleted")

	meta := map[string]any{
		"user_id":            deleted.ID,
		"identity":           deleted.Identity,
		"version":            deleted.Version,
		"revoked_sessions":   revokedSessions,
		"disconnected_rooms": len(disconnectedRooms),
		"sync_error_count":   len(syncErrors),
	}
	s.recordAudit(r, principal.Subject, string(principal.Role), "admin.user.delete", deleted.ID, reason, "success", meta)
	s.emitPolicyAudit(r.Context(), "user_deleted", principal, deleted.ID, meta)
	writeJSON(w, http.StatusOK, adminDeleteUserResponse{
		Deleted:           true,
		UserID:            deleted.ID,
		Identity:          deleted.Identity,
		RevokedSessions:   revokedSessions,
		DisconnectedRooms: disconnectedRooms,
		SyncErrors:        syncErrors,
	})
}

func (s *Server) validateRolesExist(ctx context.Context, roleIDs []string) error {
	if s.rbac == nil {
		return nil
	}
	rolesMap, err := s.rbac.RolesMap(ctx)
	if err != nil {
		return err
	}
	for _, raw := range roleIDs {
		norm := rbac.NormalizeRoleID(raw)
		if _, ok := rolesMap[norm]; !ok {
			return errors.New("unknown role: " + raw)
		}
	}
	return nil
}

func (s *Server) revokeAndDisconnectUser(ctx context.Context, userID, identity, reason string) (int, []string, []aclSyncError) {
	revoked := 0
	syncErrors := []aclSyncError{}

	if s.sessionRevoker != nil {
		n, err := s.sessionRevoker.RevokeUserSessions(ctx, userID, identity)
		if err != nil {
			syncErrors = append(syncErrors, aclSyncError{
				Identity: identity,
				Action:   "revoke_sessions",
				Error:    err.Error(),
			})
		} else {
			revoked = n
		}
	}

	disconnectedRooms, roomErrs := s.disconnectIdentityFromActiveRooms(ctx, identity, reason)
	syncErrors = append(syncErrors, roomErrs...)
	return revoked, disconnectedRooms, syncErrors
}

func (s *Server) disconnectIdentityFromActiveRooms(ctx context.Context, identity, reason string) ([]string, []aclSyncError) {
	disconnected := []string{}
	syncErrors := []aclSyncError{}
	if s.rooms == nil {
		return disconnected, syncErrors
	}

	roomNames := make(map[string]string) // roomName -> channelID
	if s.channels != nil {
		for _, ch := range s.channels.List() {
			roomNames[ch.RoomName()] = ch.ID
		}
	}
	if s.presence != nil {
		for _, p := range s.presence.ListParticipants() {
			if strings.EqualFold(strings.TrimSpace(p.Identity), strings.TrimSpace(identity)) && p.RoomName != "" {
				if _, exists := roomNames[p.RoomName]; !exists {
					roomNames[p.RoomName] = p.ChannelID
				}
			}
		}
	}

	listCtx, listCancel := context.WithTimeout(ctx, roomCallTimeout)
	liveRooms, err := s.rooms.ListRooms(listCtx)
	listCancel()
	if err == nil {
		for _, lr := range liveRooms {
			rn := strings.TrimSpace(lr.Name)
			if rn == "" {
				continue
			}
			if _, exists := roomNames[rn]; !exists {
				roomNames[rn] = s.resolveChannelIDSafe(rn)
			}
		}
	}

	for roomName, chID := range roomNames {
		pCtx, pCancel := context.WithTimeout(ctx, roomCallTimeout)
		participants, pErr := s.rooms.ListParticipants(pCtx, roomName)
		pCancel()
		if pErr != nil {
			if livekit.IsUncreatedRoomError(pErr) || errors.Is(pErr, livekit.ErrRoomNotFound) {
				continue
			}
			syncErrors = append(syncErrors, aclSyncError{
				ChannelID: chID,
				RoomName:  roomName,
				Identity:  identity,
				Action:    "list_participants",
				Error:     pErr.Error(),
			})
			continue
		}
		for _, p := range participants {
			if livekit.IsMixerIdentity(p.Identity) || !strings.EqualFold(strings.TrimSpace(p.Identity), strings.TrimSpace(identity)) {
				continue
			}
			rmCtx, rmCancel := context.WithTimeout(ctx, roomCallTimeout)
			rmErr := s.rooms.RemoveParticipant(rmCtx, roomName, p.Identity)
			rmCancel()
			if rmErr != nil && !errors.Is(rmErr, livekit.ErrParticipantNotFound) && !livekit.IsUncreatedRoomError(rmErr) {
				syncErrors = append(syncErrors, aclSyncError{
					ChannelID: chID,
					RoomName:  roomName,
					Identity:  p.Identity,
					Action:    "remove_participant",
					Error:     rmErr.Error(),
				})
				continue
			}
			if s.presence != nil {
				s.presence.RemoveParticipant(roomName, p.Identity)
			}
			if s.eventLog != nil {
				s.eventLog.Record("user_session_disconnected", chID, map[string]any{
					"channel_id": chID,
					"room_name":  roomName,
					"identity":   p.Identity,
					"reason":     reason,
				})
			}
			disconnected = append(disconnected, roomName)
		}
	}
	return disconnected, syncErrors
}

func (s *Server) writeUserError(w http.ResponseWriter, err error, op string) {
	switch {
	case errors.Is(err, users.ErrInvalidInput):
		writeError(w, http.StatusBadRequest, "invalid_user", err.Error())
	case errors.Is(err, users.ErrAlreadyExists):
		writeError(w, http.StatusConflict, "user_already_exists", err.Error())
	case errors.Is(err, users.ErrConflict):
		writeError(w, http.StatusConflict, "version_conflict", err.Error())
	case errors.Is(err, users.ErrNotFound):
		writeError(w, http.StatusNotFound, "not_found", err.Error())
	default:
		s.logger.Error(op+" failed", "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to "+op)
	}
}
