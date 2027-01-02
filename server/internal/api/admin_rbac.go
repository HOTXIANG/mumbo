package api

import (
	"context"
	"errors"
	"net/http"
	"strings"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/acl"
	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/rbac"
)

const defaultAdminMutationRateLimitPerMin = 60

// WithRBACStore wires a custom rbac.Store for hierarchical roles and channel overrides.
func WithRBACStore(store rbac.Store) Option {
	return func(s *Server) {
		s.rbac = store
	}
}

// WithAdminMutationRateLimiter overrides the per-IP sliding-window limiter for
// mutating admin RBAC and user management endpoints. A non-positive limitPerMin disables limiting.
func WithAdminMutationRateLimiter(limitPerMin int, now func() time.Time) Option {
	return func(s *Server) {
		s.adminMutationLimiter = newClientRateLimiter(limitPerMin, defaultRateLimitWindow, now)
	}
}

func (s *Server) registerAdminRBACRoutes(mux *http.ServeMux) {
	if s.admin == nil {
		return
	}
	if s.rbac == nil {
		s.rbac = rbac.NewMemoryStore()
	}
	wrapRead := func(minRole adminauth.Role, h http.HandlerFunc) http.Handler {
		return adminSecurityHeadersMiddleware(s.admin.RequireRole(minRole, h))
	}
	wrapMutate := func(minRole adminauth.Role, action string, h http.HandlerFunc) http.Handler {
		limited := s.rateLimitMiddleware(action, s.adminMutationLimiter, h)
		return adminSecurityHeadersMiddleware(s.admin.RequireRole(minRole, limited))
	}

	mux.Handle("GET /api/v1/admin/roles", wrapRead(adminauth.RoleViewer, s.handleAdminListRoles))
	mux.Handle("POST /api/v1/admin/roles", wrapMutate(adminauth.RoleAdmin, "admin_role_create", s.handleAdminCreateRole))
	mux.Handle("GET /api/v1/admin/roles/{roleId}", wrapRead(adminauth.RoleViewer, s.handleAdminGetRole))
	mux.Handle("PATCH /api/v1/admin/roles/{roleId}", wrapMutate(adminauth.RoleAdmin, "admin_role_update", s.handleAdminUpdateRole))
	mux.Handle("DELETE /api/v1/admin/roles/{roleId}", wrapMutate(adminauth.RoleAdmin, "admin_role_delete", s.handleAdminDeleteRole))

	mux.Handle("GET /api/v1/admin/channels/{id}/role-overrides", wrapRead(adminauth.RoleViewer, s.handleAdminGetChannelRoleOverrides))
	mux.Handle("PUT /api/v1/admin/channels/{id}/role-overrides", wrapMutate(adminauth.RoleAdmin, "admin_channel_role_overrides_put", s.handleAdminPutChannelRoleOverrides))
}

type adminRolesListResponse struct {
	Roles []rbac.Role `json:"roles"`
}

type adminCreateRoleRequest struct {
	ID          string           `json:"id"`
	Name        string           `json:"name"`
	Description string           `json:"description,omitempty"`
	Rank        int              `json:"rank"`
	Allow       []acl.Permission `json:"allow,omitempty"`
	Deny        []acl.Permission `json:"deny,omitempty"`
}

type adminUpdateRoleRequest struct {
	Name        *string           `json:"name,omitempty"`
	Description *string           `json:"description,omitempty"`
	Rank        *int              `json:"rank,omitempty"`
	Allow       *[]acl.Permission `json:"allow,omitempty"`
	Deny        *[]acl.Permission `json:"deny,omitempty"`
	Version     int64             `json:"version,omitempty"`
}

type adminRoleMutationResponse struct {
	rbac.Role
	SyncedParticipants int            `json:"synced_participants"`
	SyncErrors         []aclSyncError `json:"sync_errors"`
}

type adminDeleteRoleRequest struct {
	Version int64 `json:"version,omitempty"`
}

type adminDeleteRoleResponse struct {
	Deleted            bool           `json:"deleted"`
	RoleID             string         `json:"role_id"`
	SyncedParticipants int            `json:"synced_participants"`
	SyncErrors         []aclSyncError `json:"sync_errors"`
}

type adminChannelRoleOverridesResponse struct {
	ChannelID          string                              `json:"channel_id"`
	InheritParent      bool                                `json:"inherit_parent"`
	Overrides          []rbac.ChannelRoleOverride          `json:"overrides"`
	InheritedOverrides []rbac.InheritedChannelRoleOverride `json:"inherited_overrides"`
	Version            int64                               `json:"version"`
	UpdatedAt          time.Time                           `json:"updated_at"`
}

type adminPutChannelRoleOverridesRequest struct {
	InheritParent *bool                      `json:"inherit_parent,omitempty"`
	Overrides     []rbac.ChannelRoleOverride `json:"overrides"`
	Version       int64                      `json:"version,omitempty"`
}

type adminPutChannelRoleOverridesResponse struct {
	adminChannelRoleOverridesResponse
	AffectedChannelIDs []string       `json:"affected_channel_ids"`
	SyncedParticipants int            `json:"synced_participants"`
	SyncErrors         []aclSyncError `json:"sync_errors"`
}

func (s *Server) handleAdminListRoles(w http.ResponseWriter, r *http.Request) {
	roles, err := s.rbac.ListRoles(r.Context())
	if err != nil {
		s.writeRBACError(w, err, "list roles")
		return
	}
	writeJSON(w, http.StatusOK, adminRolesListResponse{Roles: roles})
}

func (s *Server) handleAdminGetRole(w http.ResponseWriter, r *http.Request) {
	roleID := strings.TrimSpace(r.PathValue("roleId"))
	role, err := s.rbac.GetRole(r.Context(), roleID)
	if err != nil {
		s.writeRBACError(w, err, "get role")
		return
	}
	setETag(w, role.Version)
	writeJSON(w, http.StatusOK, role)
}

func (s *Server) handleAdminCreateRole(w http.ResponseWriter, r *http.Request) {
	principal, _ := adminauth.PrincipalFromContext(r.Context())
	var req adminCreateRoleRequest
	if err := decodeJSON(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}

	created, err := s.rbac.CreateRole(r.Context(), rbac.CreateRoleInput{
		ID:          req.ID,
		Name:        req.Name,
		Description: req.Description,
		Rank:        req.Rank,
		Allow:       req.Allow,
		Deny:        req.Deny,
	})
	if err != nil {
		s.writeRBACError(w, err, "create role")
		return
	}

	meta := map[string]any{
		"role_id": created.ID,
		"rank":    created.Rank,
		"version": created.Version,
	}
	s.recordAudit(r, principal.Subject, string(principal.Role), "admin.role.create", created.ID, "", "success", meta)
	s.emitPolicyAudit(r.Context(), "role_created", principal, created.ID, meta)
	setETag(w, created.Version)
	writeJSON(w, http.StatusCreated, created)
}

func (s *Server) handleAdminUpdateRole(w http.ResponseWriter, r *http.Request) {
	principal, _ := adminauth.PrincipalFromContext(r.Context())
	roleID := strings.TrimSpace(r.PathValue("roleId"))

	var req adminUpdateRoleRequest
	if err := decodeJSON(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}

	expectedVersion, err := resolveExpectedVersion(r.Header.Get("If-Match"), req.Version)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}

	updated, err := s.rbac.UpdateRole(r.Context(), roleID, rbac.UpdateRoleInput{
		Name:            req.Name,
		Description:     req.Description,
		Rank:            req.Rank,
		Allow:           req.Allow,
		Deny:            req.Deny,
		ExpectedVersion: expectedVersion,
	})
	if err != nil {
		s.writeRBACError(w, err, "update role")
		return
	}

	syncedCount, syncErrors := s.syncAllChannelsPermissions(r.Context())
	meta := map[string]any{
		"role_id":             updated.ID,
		"rank":                updated.Rank,
		"version":             updated.Version,
		"synced_participants": syncedCount,
		"sync_error_count":    len(syncErrors),
	}
	s.recordAudit(r, principal.Subject, string(principal.Role), "admin.role.update", updated.ID, "", "success", meta)
	s.emitPolicyAudit(r.Context(), "role_updated", principal, updated.ID, meta)
	setETag(w, updated.Version)
	writeJSON(w, http.StatusOK, adminRoleMutationResponse{
		Role:               updated,
		SyncedParticipants: syncedCount,
		SyncErrors:         syncErrors,
	})
}

func (s *Server) handleAdminDeleteRole(w http.ResponseWriter, r *http.Request) {
	principal, _ := adminauth.PrincipalFromContext(r.Context())
	roleID := strings.TrimSpace(r.PathValue("roleId"))

	var req adminDeleteRoleRequest
	if err := decodeOptionalJSON(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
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

	if err := s.rbac.DeleteRole(r.Context(), roleID, expectedVersion); err != nil {
		s.writeRBACError(w, err, "delete role")
		return
	}

	syncedCount, syncErrors := s.syncAllChannelsPermissions(r.Context())
	meta := map[string]any{
		"role_id":             rbac.NormalizeRoleID(roleID),
		"synced_participants": syncedCount,
		"sync_error_count":    len(syncErrors),
	}
	s.recordAudit(r, principal.Subject, string(principal.Role), "admin.role.delete", rbac.NormalizeRoleID(roleID), "", "success", meta)
	s.emitPolicyAudit(r.Context(), "role_deleted", principal, rbac.NormalizeRoleID(roleID), meta)
	writeJSON(w, http.StatusOK, adminDeleteRoleResponse{
		Deleted:            true,
		RoleID:             rbac.NormalizeRoleID(roleID),
		SyncedParticipants: syncedCount,
		SyncErrors:         syncErrors,
	})
}

func (s *Server) handleAdminGetChannelRoleOverrides(w http.ResponseWriter, r *http.Request) {
	id := strings.TrimSpace(r.PathValue("id"))
	if id == "" {
		writeError(w, http.StatusBadRequest, "invalid_channel_id", "channel id is required")
		return
	}
	if s.channels == nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "channel store is not configured")
		return
	}
	if _, err := s.channels.Get(id); err != nil {
		if errors.Is(err, channel.ErrNotFound) {
			writeError(w, http.StatusNotFound, "channel_not_found", err.Error())
			return
		}
		s.logger.Error("lookup channel for role overrides failed", "channel_id", id, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to look up channel")
		return
	}

	resp, err := s.buildChannelRoleOverridesResponse(r.Context(), id)
	if err != nil {
		s.writeRBACError(w, err, "get channel role overrides")
		return
	}
	if resp.Version > 0 {
		setETag(w, resp.Version)
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleAdminPutChannelRoleOverrides(w http.ResponseWriter, r *http.Request) {
	principal, _ := adminauth.PrincipalFromContext(r.Context())
	id := strings.TrimSpace(r.PathValue("id"))
	if id == "" {
		writeError(w, http.StatusBadRequest, "invalid_channel_id", "channel id is required")
		return
	}
	if s.channels == nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "channel store is not configured")
		return
	}
	if _, err := s.channels.Get(id); err != nil {
		if errors.Is(err, channel.ErrNotFound) {
			writeError(w, http.StatusNotFound, "channel_not_found", err.Error())
			return
		}
		s.logger.Error("lookup channel for role overrides update failed", "channel_id", id, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to look up channel")
		return
	}

	var req adminPutChannelRoleOverridesRequest
	if err := decodeJSON(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	expectedVersion, err := resolveExpectedVersion(r.Header.Get("If-Match"), req.Version)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}

	inheritParent := true
	if req.InheritParent != nil {
		inheritParent = *req.InheritParent
	}

	saved, err := s.rbac.PutChannelOverrides(r.Context(), rbac.PutChannelOverridesInput{
		ChannelID:       id,
		InheritParent:   inheritParent,
		Overrides:       req.Overrides,
		ExpectedVersion: expectedVersion,
	})
	if err != nil {
		s.writeRBACError(w, err, "update channel role overrides")
		return
	}

	affectedIDs, syncedCount, syncErrors := s.syncChannelACLs(r.Context(), id)
	base, err := s.buildChannelRoleOverridesResponse(r.Context(), id)
	if err != nil {
		s.writeRBACError(w, err, "build channel role overrides response")
		return
	}

	meta := map[string]any{
		"channel_id":          id,
		"inherit_parent":      saved.InheritParent,
		"override_count":      len(saved.Overrides),
		"version":             saved.Version,
		"affected_channels":   len(affectedIDs),
		"synced_participants": syncedCount,
		"sync_error_count":    len(syncErrors),
	}
	s.recordAudit(r, principal.Subject, string(principal.Role), "admin.channel.role_overrides.update", id, "", "success", meta)
	s.emitPolicyAudit(r.Context(), "channel_role_overrides_updated", principal, id, meta)
	setETag(w, saved.Version)
	writeJSON(w, http.StatusOK, adminPutChannelRoleOverridesResponse{
		adminChannelRoleOverridesResponse: base,
		AffectedChannelIDs:                affectedIDs,
		SyncedParticipants:                syncedCount,
		SyncErrors:                        syncErrors,
	})
}

func (s *Server) buildChannelRoleOverridesResponse(ctx context.Context, channelID string) (adminChannelRoleOverridesResponse, error) {
	path, err := s.channels.Ancestors(channelID)
	if err != nil {
		return adminChannelRoleOverridesResponse{}, err
	}
	allOverrides := map[string]rbac.ChannelRoleOverrides{}
	if s.rbac != nil {
		loaded, err := s.rbac.ListChannelOverrides(ctx)
		if err != nil {
			return adminChannelRoleOverridesResponse{}, err
		}
		allOverrides = loaded
	}
	current := rbac.DefaultChannelRoleOverrides(channelID)
	if stored, ok := allOverrides[channelID]; ok {
		current = stored
	}
	overrides := current.Overrides
	if overrides == nil {
		overrides = []rbac.ChannelRoleOverride{}
	}
	inherited := rbac.CollectInheritedOverrides(path, allOverrides)
	if inherited == nil {
		inherited = []rbac.InheritedChannelRoleOverride{}
	}
	return adminChannelRoleOverridesResponse{
		ChannelID:          channelID,
		InheritParent:      current.InheritParent,
		Overrides:          overrides,
		InheritedOverrides: inherited,
		Version:            current.Version,
		UpdatedAt:          current.UpdatedAt,
	}, nil
}

func (s *Server) syncAllChannelsPermissions(ctx context.Context) (int, []aclSyncError) {
	syncErrors := []aclSyncError{}
	if s.rooms == nil || s.channels == nil {
		return 0, syncErrors
	}
	list := s.channels.List()
	if len(list) == 0 {
		return 0, syncErrors
	}
	_, synced, errs := s.syncChannelACLs(ctx, channel.RootChannelID)
	return synced, errs
}

func (s *Server) syncIdentityPermissions(ctx context.Context, identity string) (int, []aclSyncError) {
	syncErrors := []aclSyncError{}
	if s.rooms == nil || s.channels == nil {
		return 0, syncErrors
	}
	rolesMap, overridesMap, aclMap, err := s.loadPermissionState(ctx)
	if err != nil {
		syncErrors = append(syncErrors, aclSyncError{
			Identity: identity,
			Action:   "load_permission_state",
			Error:    err.Error(),
		})
		return 0, syncErrors
	}

	synced := 0
	for _, ch := range s.channels.List() {
		listCtx, listCancel := context.WithTimeout(ctx, roomCallTimeout)
		participants, err := s.rooms.ListParticipants(listCtx, ch.RoomName())
		listCancel()
		if err != nil {
			if livekit.IsUncreatedRoomError(err) || errors.Is(err, livekit.ErrRoomNotFound) {
				continue
			}
			syncErrors = append(syncErrors, aclSyncError{
				ChannelID: ch.ID,
				RoomName:  ch.RoomName(),
				Identity:  identity,
				Action:    "list_participants",
				Error:     err.Error(),
			})
			continue
		}
		for _, p := range participants {
			if livekit.IsMixerIdentity(p.Identity) || !strings.EqualFold(strings.TrimSpace(p.Identity), strings.TrimSpace(identity)) {
				continue
			}
			path, err := s.channels.Ancestors(ch.ID)
			if err != nil {
				path = []channel.Channel{ch}
			}
			subj, deactivated := s.resolveRBACSubject(ctx, p.Identity, nil, false)
			if deactivated {
				if err := s.removeLiveParticipant(ctx, ch, p.Identity, "user_deactivated"); err != nil {
					syncErrors = append(syncErrors, *err)
				} else {
					synced++
				}
				continue
			}
			perms := evaluateSubject(path, rolesMap, overridesMap, aclMap, subj, false)
			if syncErrs := s.applyParticipantPermissions(ctx, ch, p, perms); len(syncErrs) > 0 {
				syncErrors = append(syncErrors, syncErrs...)
			} else {
				synced++
			}
		}
	}
	return synced, syncErrors
}

func (s *Server) writeRBACError(w http.ResponseWriter, err error, op string) {
	switch {
	case errors.Is(err, rbac.ErrInvalidInput):
		writeError(w, http.StatusBadRequest, "invalid_rbac", err.Error())
	case errors.Is(err, rbac.ErrSystemRoleProtected):
		writeError(w, http.StatusBadRequest, "system_role_protected", err.Error())
	case errors.Is(err, rbac.ErrAlreadyExists):
		writeError(w, http.StatusConflict, "role_already_exists", err.Error())
	case errors.Is(err, rbac.ErrConflict):
		writeError(w, http.StatusConflict, "version_conflict", err.Error())
	case errors.Is(err, rbac.ErrNotFound), errors.Is(err, channel.ErrNotFound):
		writeError(w, http.StatusNotFound, "not_found", err.Error())
	default:
		s.logger.Error(op+" failed", "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to "+op)
	}
}
