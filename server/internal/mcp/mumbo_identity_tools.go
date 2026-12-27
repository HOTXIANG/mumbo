package mcp

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/mumbo-org/mumbo/server/internal/acl"
	"github.com/mumbo-org/mumbo/server/internal/audit"
	"github.com/mumbo-org/mumbo/server/internal/auth"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/profile"
	"github.com/mumbo-org/mumbo/server/internal/rbac"
	"github.com/mumbo-org/mumbo/server/internal/users"
)

const maxModerationReasonLength = 512

func registerMumboIdentityTools(srv *Server, cfg config.Config) {
	// 1. get_user_profile (core)
	srv.RegisterTool(Tool{
		Name:        "get_user_profile",
		Description: "Return a user's public profile metadata (display name, bio, avatar metadata). Never returns raw avatar bytes.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"user_id"},
			"properties": map[string]any{
				"user_id": map[string]any{"type": "string", "minLength": 1, "maxLength": profile.MaxUserIDLength},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			UserID string `json:"user_id"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		userID, err := profile.ValidateUserID(in.UserID)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.Profiles == nil {
			return ToolErrorResult("profile store is not configured"), nil
		}
		prof, err := deps.Profiles.Get(ctx, userID)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		return ToolJSONResult(prof)
	})

	// 2. get_auth_status (core)
	srv.RegisterTool(Tool{
		Name:        "get_auth_status",
		Description: "Return instance authentication policy status without exposing passphrase hashes, access tokens, or refresh tokens.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"properties":           map[string]any{},
		},
	}, func(_ context.Context, _ json.RawMessage) (CallToolResult, error) {
		deps := srv.dependencies()
		mode := string(cfg.EffectiveAuthMode())
		hasPassphrase := strings.TrimSpace(cfg.InstancePassphraseHash) != ""
		requiresSession := cfg.EffectiveAuthMode() != auth.AuthModeOptional
		if deps.Auth != nil {
			mode = string(deps.Auth.Mode())
			hasPassphrase = deps.Auth.HasInstancePassphrase()
			requiresSession = deps.Auth.RequiresSessionForToken()
		}
		return ToolJSONResult(map[string]any{
			"mode":                       mode,
			"has_instance_passphrase":    hasPassphrase,
			"requires_session_for_token": requiresSession,
			"allow_local_accounts":       cfg.AuthAllowLocalAccounts,
		})
	})
}

func validateRolesExistInRBAC(ctx context.Context, store rbac.Store, roleIDs []string) error {
	if store == nil || len(roleIDs) == 0 {
		return nil
	}
	rolesMap, err := store.RolesMap(ctx)
	if err != nil {
		return err
	}
	for _, raw := range roleIDs {
		norm := rbac.NormalizeRoleID(raw)
		if _, ok := rolesMap[norm]; !ok {
			return fmt.Errorf("unknown role: %s", raw)
		}
	}
	return nil
}

func buildChannelRoleOverridesSnapshot(ctx context.Context, store *channel.Store, rbacStore rbac.Store, channelID string) (map[string]any, error) {
	path, err := store.Ancestors(channelID)
	if err != nil {
		return nil, err
	}
	allOverrides, err := rbacStore.ListChannelOverrides(ctx)
	if err != nil {
		return nil, err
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
	return map[string]any{
		"channel_id":          channelID,
		"inherit_parent":      current.InheritParent,
		"overrides":           overrides,
		"inherited_overrides": inherited,
		"version":             current.Version,
		"updated_at":          current.UpdatedAt,
	}, nil
}

func parseOptionalRFC3339(raw string, field string) (*time.Time, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return nil, nil
	}
	parsed, err := time.Parse(time.RFC3339, trimmed)
	if err != nil {
		return nil, fmt.Errorf("%s must be a valid RFC3339 timestamp: %w", field, err)
	}
	utc := parsed.UTC()
	return &utc, nil
}

func registerMumboIdentityAdminTools(srv *Server, store *channel.Store, eventLog *events.Log) {
	// --- RBAC (7) ---

	// 1. list_roles
	srv.RegisterTool(Tool{
		Name:        "list_roles",
		Description: "Admin-only: list all hierarchical server RBAC roles (built-in and custom).",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"properties":           map[string]any{},
		},
	}, func(ctx context.Context, _ json.RawMessage) (CallToolResult, error) {
		deps := srv.dependencies()
		if deps.RBAC == nil {
			return ToolErrorResult("RBAC store is not configured"), nil
		}
		roles, err := deps.RBAC.ListRoles(ctx)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		if roles == nil {
			roles = []rbac.Role{}
		}
		return ToolJSONResult(map[string]any{"roles": roles})
	})

	// 2. get_role
	srv.RegisterTool(Tool{
		Name:        "get_role",
		Description: "Admin-only: get a single server RBAC role by ID.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"role_id"},
			"properties": map[string]any{
				"role_id": map[string]any{"type": "string", "minLength": 1, "maxLength": rbac.MaxRoleIDLength},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			RoleID string `json:"role_id"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.RBAC == nil {
			return ToolErrorResult("RBAC store is not configured"), nil
		}
		role, err := deps.RBAC.GetRole(ctx, strings.TrimSpace(in.RoleID))
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		return ToolJSONResult(role)
	})

	// 3. create_role
	srv.RegisterTool(Tool{
		Name:        "create_role",
		Description: "Admin-only: create a custom hierarchical server RBAC role (rank 1..99).",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"id", "name", "rank"},
			"properties": map[string]any{
				"id":          map[string]any{"type": "string", "minLength": 1, "maxLength": rbac.MaxRoleIDLength},
				"name":        map[string]any{"type": "string", "minLength": 1, "maxLength": rbac.MaxRoleNameLength},
				"description": map[string]any{"type": "string", "maxLength": rbac.MaxRoleDescriptionLength},
				"rank":        map[string]any{"type": "integer", "minimum": rbac.MinCustomRank, "maximum": rbac.MaxCustomRank},
				"allow":       map[string]any{"type": "array", "items": map[string]any{"type": "string"}},
				"deny":        map[string]any{"type": "array", "items": map[string]any{"type": "string"}},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			ID          string           `json:"id"`
			Name        string           `json:"name"`
			Description string           `json:"description"`
			Rank        int              `json:"rank"`
			Allow       []acl.Permission `json:"allow"`
			Deny        []acl.Permission `json:"deny"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.RBAC == nil {
			return ToolErrorResult("RBAC store is not configured"), nil
		}
		created, err := deps.RBAC.CreateRole(ctx, rbac.CreateRoleInput{
			ID:          in.ID,
			Name:        in.Name,
			Description: in.Description,
			Rank:        in.Rank,
			Allow:       in.Allow,
			Deny:        in.Deny,
		})
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		meta := map[string]any{
			"role_id": created.ID,
			"rank":    created.Rank,
			"version": created.Version,
			"source":  "mcp",
		}
		eventLog.Record("role_created", created.ID, meta)
		recordMCPAudit(ctx, deps.Audit, "admin.role.create", created.ID, "", "success", meta)
		return ToolJSONResult(created)
	})

	// 4. update_role
	srv.RegisterTool(Tool{
		Name:        "update_role",
		Description: "Admin-only: update an existing server RBAC role with optional optimistic locking.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"role_id"},
			"properties": map[string]any{
				"role_id":          map[string]any{"type": "string", "minLength": 1, "maxLength": rbac.MaxRoleIDLength},
				"name":             map[string]any{"type": "string", "maxLength": rbac.MaxRoleNameLength},
				"description":      map[string]any{"type": "string", "maxLength": rbac.MaxRoleDescriptionLength},
				"rank":             map[string]any{"type": "integer", "minimum": rbac.MinCustomRank, "maximum": rbac.MaxCustomRank},
				"allow":            map[string]any{"type": "array", "items": map[string]any{"type": "string"}},
				"deny":             map[string]any{"type": "array", "items": map[string]any{"type": "string"}},
				"expected_version": map[string]any{"type": "integer", "minimum": 0},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			RoleID          string            `json:"role_id"`
			Name            *string           `json:"name"`
			Description     *string           `json:"description"`
			Rank            *int              `json:"rank"`
			Allow           *[]acl.Permission `json:"allow"`
			Deny            *[]acl.Permission `json:"deny"`
			ExpectedVersion int64             `json:"expected_version"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.RBAC == nil {
			return ToolErrorResult("RBAC store is not configured"), nil
		}
		updated, err := deps.RBAC.UpdateRole(ctx, strings.TrimSpace(in.RoleID), rbac.UpdateRoleInput{
			Name:            in.Name,
			Description:     in.Description,
			Rank:            in.Rank,
			Allow:           in.Allow,
			Deny:            in.Deny,
			ExpectedVersion: in.ExpectedVersion,
		})
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		meta := map[string]any{
			"role_id": updated.ID,
			"rank":    updated.Rank,
			"version": updated.Version,
			"source":  "mcp",
		}
		eventLog.Record("role_updated", updated.ID, meta)
		recordMCPAudit(ctx, deps.Audit, "admin.role.update", updated.ID, "", "success", meta)
		return ToolJSONResult(updated)
	})

	// 5. delete_role
	srv.RegisterTool(Tool{
		Name:        "delete_role",
		Description: "Admin-only: delete a custom server RBAC role (built-in system roles are protected).",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"role_id"},
			"properties": map[string]any{
				"role_id":          map[string]any{"type": "string", "minLength": 1, "maxLength": rbac.MaxRoleIDLength},
				"expected_version": map[string]any{"type": "integer", "minimum": 0},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			RoleID          string `json:"role_id"`
			ExpectedVersion int64  `json:"expected_version"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.RBAC == nil {
			return ToolErrorResult("RBAC store is not configured"), nil
		}
		normID := rbac.NormalizeRoleID(in.RoleID)
		if err := deps.RBAC.DeleteRole(ctx, strings.TrimSpace(in.RoleID), in.ExpectedVersion); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		meta := map[string]any{
			"role_id": normID,
			"source":  "mcp",
		}
		eventLog.Record("role_deleted", normID, meta)
		recordMCPAudit(ctx, deps.Audit, "admin.role.delete", normID, "", "success", meta)
		return ToolJSONResult(map[string]any{"deleted": true, "role_id": normID})
	})

	// 6. get_channel_role_overrides
	srv.RegisterTool(Tool{
		Name:        "get_channel_role_overrides",
		Description: "Admin-only: inspect explicit and inherited per-channel RBAC role overrides.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"channel_id"},
			"properties": map[string]any{
				"channel_id": map[string]any{"type": "string", "minLength": 1},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			ChannelID string `json:"channel_id"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		cid := strings.TrimSpace(in.ChannelID)
		if _, err := store.Get(cid); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.RBAC == nil {
			return ToolErrorResult("RBAC store is not configured"), nil
		}
		snap, err := buildChannelRoleOverridesSnapshot(ctx, store, deps.RBAC, cid)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		return ToolJSONResult(snap)
	})

	// 7. set_channel_role_overrides
	srv.RegisterTool(Tool{
		Name:        "set_channel_role_overrides",
		Description: "Admin-only: replace per-channel RBAC role overrides with optional optimistic locking.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"channel_id", "overrides"},
			"properties": map[string]any{
				"channel_id":       map[string]any{"type": "string", "minLength": 1},
				"inherit_parent":   map[string]any{"type": "boolean", "default": true},
				"expected_version": map[string]any{"type": "integer", "minimum": 0},
				"overrides": map[string]any{
					"type":     "array",
					"maxItems": rbac.MaxOverridesPerChannel,
					"items": map[string]any{
						"type":                 "object",
						"additionalProperties": false,
						"required":             []string{"role_id"},
						"properties": map[string]any{
							"role_id":             map[string]any{"type": "string", "minLength": 1, "maxLength": rbac.MaxRoleIDLength},
							"inherit_to_children": map[string]any{"type": "boolean"},
							"allow":               map[string]any{"type": "array", "items": map[string]any{"type": "string"}},
							"deny":                map[string]any{"type": "array", "items": map[string]any{"type": "string"}},
						},
					},
				},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			ChannelID       string                     `json:"channel_id"`
			InheritParent   *bool                      `json:"inherit_parent"`
			Overrides       []rbac.ChannelRoleOverride `json:"overrides"`
			ExpectedVersion int64                      `json:"expected_version"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		cid := strings.TrimSpace(in.ChannelID)
		if _, err := store.Get(cid); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.RBAC == nil {
			return ToolErrorResult("RBAC store is not configured"), nil
		}
		inheritParent := true
		if in.InheritParent != nil {
			inheritParent = *in.InheritParent
		}
		saved, err := deps.RBAC.PutChannelOverrides(ctx, rbac.PutChannelOverridesInput{
			ChannelID:       cid,
			InheritParent:   inheritParent,
			Overrides:       in.Overrides,
			ExpectedVersion: in.ExpectedVersion,
		})
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		snap, err := buildChannelRoleOverridesSnapshot(ctx, store, deps.RBAC, cid)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		meta := map[string]any{
			"channel_id":     cid,
			"inherit_parent": saved.InheritParent,
			"override_count": len(saved.Overrides),
			"version":        saved.Version,
			"source":         "mcp",
		}
		eventLog.Record("channel_role_overrides_updated", cid, meta)
		recordMCPAudit(ctx, deps.Audit, "admin.channel.role_overrides.update", cid, "", "success", meta)
		return ToolJSONResult(snap)
	})

	// --- Users (5) ---

	// 8. list_users
	srv.RegisterTool(Tool{
		Name:        "list_users",
		Description: "Admin-only: list registered users with optional search, role, status, and pagination filters. Never returns password hashes or session tokens.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"properties": map[string]any{
				"search": map[string]any{"type": "string", "maxLength": users.MaxIdentityLength},
				"role":   map[string]any{"type": "string", "maxLength": rbac.MaxRoleIDLength},
				"status": map[string]any{"type": "string", "enum": []string{string(users.StatusActive), string(users.StatusDeactivated)}},
				"limit":  map[string]any{"type": "integer", "minimum": 1, "maximum": users.MaxListLimit, "default": users.DefaultListLimit},
				"offset": map[string]any{"type": "integer", "minimum": 0, "default": 0},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			Search string       `json:"search"`
			Role   string       `json:"role"`
			Status users.Status `json:"status"`
			Limit  int          `json:"limit"`
			Offset int          `json:"offset"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.Users == nil {
			return ToolErrorResult("user store is not configured"), nil
		}
		res, err := deps.Users.List(ctx, users.ListQuery{
			Search: strings.TrimSpace(in.Search),
			Role:   strings.TrimSpace(in.Role),
			Status: users.Status(strings.TrimSpace(string(in.Status))),
			Limit:  in.Limit,
			Offset: in.Offset,
		})
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		if res.Users == nil {
			res.Users = []users.User{}
		}
		return ToolJSONResult(res)
	})

	// 9. get_user
	srv.RegisterTool(Tool{
		Name:        "get_user",
		Description: "Admin-only: get a registered user record by user ID. Never returns password hashes or session tokens.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"user_id"},
			"properties": map[string]any{
				"user_id": map[string]any{"type": "string", "minLength": 1, "maxLength": users.MaxUserIDLength},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			UserID string `json:"user_id"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.Users == nil {
			return ToolErrorResult("user store is not configured"), nil
		}
		u, err := deps.Users.Get(ctx, strings.TrimSpace(in.UserID))
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		return ToolJSONResult(u)
	})

	// 10. create_user
	srv.RegisterTool(Tool{
		Name:        "create_user",
		Description: "Admin-only: create a registered user directory entry with optional role assignments.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"identity"},
			"properties": map[string]any{
				"id":           map[string]any{"type": "string", "maxLength": users.MaxUserIDLength},
				"identity":     map[string]any{"type": "string", "minLength": 1, "maxLength": users.MaxIdentityLength},
				"display_name": map[string]any{"type": "string", "maxLength": users.MaxDisplayNameLength},
				"roles":        map[string]any{"type": "array", "maxItems": users.MaxRolesPerUser, "items": map[string]any{"type": "string"}},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			ID          string   `json:"id"`
			Identity    string   `json:"identity"`
			DisplayName string   `json:"display_name"`
			Roles       []string `json:"roles"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.Users == nil {
			return ToolErrorResult("user store is not configured"), nil
		}
		if err := validateRolesExistInRBAC(ctx, deps.RBAC, in.Roles); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		created, err := deps.Users.Create(ctx, users.CreateInput{
			ID:          in.ID,
			Identity:    in.Identity,
			DisplayName: in.DisplayName,
			Roles:       in.Roles,
		})
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		meta := map[string]any{
			"user_id":  created.ID,
			"identity": created.Identity,
			"roles":    created.Roles,
			"version":  created.Version,
			"source":   "mcp",
		}
		eventLog.Record("user_created", created.ID, meta)
		recordMCPAudit(ctx, deps.Audit, "admin.user.create", created.ID, "", "success", meta)
		return ToolJSONResult(created)
	})

	// 11. update_user
	srv.RegisterTool(Tool{
		Name:        "update_user",
		Description: "Admin-only: update a registered user's display name, roles, or status. Invokes SessionRevoker on deactivation when wired.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"user_id"},
			"properties": map[string]any{
				"user_id":          map[string]any{"type": "string", "minLength": 1, "maxLength": users.MaxUserIDLength},
				"display_name":     map[string]any{"type": "string", "maxLength": users.MaxDisplayNameLength},
				"roles":            map[string]any{"type": "array", "maxItems": users.MaxRolesPerUser, "items": map[string]any{"type": "string"}},
				"status":           map[string]any{"type": "string", "enum": []string{string(users.StatusActive), string(users.StatusDeactivated)}},
				"reason":           map[string]any{"type": "string", "maxLength": maxModerationReasonLength},
				"expected_version": map[string]any{"type": "integer", "minimum": 0},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			UserID          string        `json:"user_id"`
			DisplayName     *string       `json:"display_name"`
			Roles           *[]string     `json:"roles"`
			Status          *users.Status `json:"status"`
			Reason          string        `json:"reason"`
			ExpectedVersion int64         `json:"expected_version"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		reason := strings.TrimSpace(in.Reason)
		if utf8.RuneCountInString(reason) > maxModerationReasonLength {
			return ToolErrorResult("reason exceeds maximum length"), nil
		}
		deps := srv.dependencies()
		if deps.Users == nil {
			return ToolErrorResult("user store is not configured"), nil
		}
		if in.Roles != nil {
			if err := validateRolesExistInRBAC(ctx, deps.RBAC, *in.Roles); err != nil {
				return ToolErrorResult(err.Error()), nil
			}
		}
		updated, err := deps.Users.Update(ctx, strings.TrimSpace(in.UserID), users.UpdateInput{
			DisplayName:     in.DisplayName,
			Roles:           in.Roles,
			Status:          in.Status,
			ExpectedVersion: in.ExpectedVersion,
		})
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		revokedSessions := 0
		var revokeErr string
		action := "admin.user.update"
		if updated.Status == users.StatusDeactivated {
			action = "admin.user.deactivate"
			if deps.SessionRevoker != nil {
				n, rErr := deps.SessionRevoker.RevokeUserSessions(ctx, updated.ID, updated.Identity)
				if rErr != nil {
					revokeErr = rErr.Error()
				} else {
					revokedSessions = n
				}
			}
		}
		meta := map[string]any{
			"user_id":          updated.ID,
			"identity":         updated.Identity,
			"status":           string(updated.Status),
			"roles":            updated.Roles,
			"version":          updated.Version,
			"revoked_sessions": revokedSessions,
			"source":           "mcp",
		}
		if revokeErr != "" {
			meta["revoke_error"] = revokeErr
		}
		eventLog.Record(action, updated.ID, meta)
		recordMCPAudit(ctx, deps.Audit, action, updated.ID, reason, "success", meta)
		payload := map[string]any{
			"user":             updated,
			"revoked_sessions": revokedSessions,
		}
		if revokeErr != "" {
			payload["revoke_error"] = revokeErr
		}
		return ToolJSONResult(payload)
	})

	// 12. delete_user
	srv.RegisterTool(Tool{
		Name:        "delete_user",
		Description: "Admin-only: delete a registered user and invoke SessionRevoker when wired. Never returns password hashes or session tokens.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"user_id"},
			"properties": map[string]any{
				"user_id":          map[string]any{"type": "string", "minLength": 1, "maxLength": users.MaxUserIDLength},
				"reason":           map[string]any{"type": "string", "maxLength": maxModerationReasonLength},
				"expected_version": map[string]any{"type": "integer", "minimum": 0},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			UserID          string `json:"user_id"`
			Reason          string `json:"reason"`
			ExpectedVersion int64  `json:"expected_version"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		reason := strings.TrimSpace(in.Reason)
		if utf8.RuneCountInString(reason) > maxModerationReasonLength {
			return ToolErrorResult("reason exceeds maximum length"), nil
		}
		deps := srv.dependencies()
		if deps.Users == nil {
			return ToolErrorResult("user store is not configured"), nil
		}
		deleted, err := deps.Users.Delete(ctx, strings.TrimSpace(in.UserID), in.ExpectedVersion)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		revokedSessions := 0
		var revokeErr string
		if deps.SessionRevoker != nil {
			n, rErr := deps.SessionRevoker.RevokeUserSessions(ctx, deleted.ID, deleted.Identity)
			if rErr != nil {
				revokeErr = rErr.Error()
			} else {
				revokedSessions = n
			}
		}
		meta := map[string]any{
			"user_id":          deleted.ID,
			"identity":         deleted.Identity,
			"version":          deleted.Version,
			"revoked_sessions": revokedSessions,
			"source":           "mcp",
		}
		if revokeErr != "" {
			meta["revoke_error"] = revokeErr
		}
		eventLog.Record("user_deleted", deleted.ID, meta)
		recordMCPAudit(ctx, deps.Audit, "admin.user.delete", deleted.ID, reason, "success", meta)
		payload := map[string]any{
			"deleted":          true,
			"user_id":          deleted.ID,
			"identity":         deleted.Identity,
			"revoked_sessions": revokedSessions,
		}
		if revokeErr != "" {
			payload["revoke_error"] = revokeErr
		}
		return ToolJSONResult(payload)
	})

	// --- Profile / Avatar Moderation (3) ---

	// 13. update_user_profile
	srv.RegisterTool(Tool{
		Name:        "update_user_profile",
		Description: "Admin-only: update a user's display name or bio metadata. Never logs bio content.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"user_id"},
			"properties": map[string]any{
				"user_id":      map[string]any{"type": "string", "minLength": 1, "maxLength": profile.MaxUserIDLength},
				"display_name": map[string]any{"type": "string", "maxLength": profile.MaxDisplayNameLength},
				"bio":          map[string]any{"type": "string", "maxLength": profile.MaxBioBytes},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			UserID      string  `json:"user_id"`
			DisplayName *string `json:"display_name"`
			Bio         *string `json:"bio"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		if in.DisplayName == nil && in.Bio == nil {
			return ToolErrorResult("at least one of display_name or bio must be provided"), nil
		}
		userID, err := profile.ValidateUserID(in.UserID)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.Profiles == nil {
			return ToolErrorResult("profile store is not configured"), nil
		}
		updated, err := deps.Profiles.Patch(ctx, userID, profile.PatchInput{
			DisplayName: in.DisplayName,
			Bio:         in.Bio,
		})
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		// Never log raw bio content in events or audit logs.
		meta := map[string]any{
			"user_id":              userID,
			"updated_display_name": in.DisplayName != nil,
			"updated_bio":          in.Bio != nil,
			"source":               "mcp",
		}
		eventLog.Record("user_profile_updated", userID, meta)
		recordMCPAudit(ctx, deps.Audit, "admin.user.profile.update", userID, "", "success", meta)
		return ToolJSONResult(updated)
	})

	// 14. delete_user_avatar
	srv.RegisterTool(Tool{
		Name:        "delete_user_avatar",
		Description: "Admin-only: delete a user's stored avatar image and clear avatar metadata.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"user_id"},
			"properties": map[string]any{
				"user_id": map[string]any{"type": "string", "minLength": 1, "maxLength": profile.MaxUserIDLength},
				"reason":  map[string]any{"type": "string", "maxLength": maxModerationReasonLength},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			UserID string `json:"user_id"`
			Reason string `json:"reason"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		reason := strings.TrimSpace(in.Reason)
		if utf8.RuneCountInString(reason) > maxModerationReasonLength {
			return ToolErrorResult("reason exceeds maximum length"), nil
		}
		userID, err := profile.ValidateUserID(in.UserID)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.Avatars == nil {
			return ToolErrorResult("avatar storage is not configured"), nil
		}
		if deps.Profiles == nil {
			return ToolErrorResult("profile store is not configured"), nil
		}
		if err := deps.Avatars.Delete(ctx, userID); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		updated, err := deps.Profiles.ClearAvatarMeta(ctx, userID)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		meta := map[string]any{
			"user_id": userID,
			"source":  "mcp",
		}
		eventLog.Record("user_avatar_deleted", userID, meta)
		recordMCPAudit(ctx, deps.Audit, "admin.user.avatar.delete", userID, reason, "success", meta)
		return ToolJSONResult(map[string]any{
			"deleted": true,
			"user_id": userID,
			"profile": updated,
		})
	})

	// 15. reset_user_bio
	srv.RegisterTool(Tool{
		Name:        "reset_user_bio",
		Description: "Admin-only: reset a target user's bio with a redacted audit entry. Never logs old bio text.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"user_id"},
			"properties": map[string]any{
				"user_id": map[string]any{"type": "string", "minLength": 1, "maxLength": profile.MaxUserIDLength},
				"reason":  map[string]any{"type": "string", "maxLength": maxModerationReasonLength},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			UserID string `json:"user_id"`
			Reason string `json:"reason"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		reason := strings.TrimSpace(in.Reason)
		if utf8.RuneCountInString(reason) > maxModerationReasonLength {
			return ToolErrorResult("reason exceeds maximum length"), nil
		}
		userID, err := profile.ValidateUserID(in.UserID)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.Profiles == nil {
			return ToolErrorResult("profile store is not configured"), nil
		}
		res, err := deps.Profiles.ResetBio(ctx, userID)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		// Never log old bio text in event log or audit log.
		_, _ = audit.RecordAdminBioReset(ctx, deps.Audit, audit.AdminBioResetRecord{
			Actor:            "mcp",
			Role:             "admin",
			TargetUserID:     userID,
			Reason:           reason,
			HadBio:           res.HadBio,
			PreviousBioBytes: res.PreviousBioBytes,
		})
		eventLog.Record("user_bio_reset", userID, map[string]any{
			"target_user_id":     userID,
			"had_bio":            res.HadBio,
			"previous_bio_bytes": res.PreviousBioBytes,
			"bio_redacted":       true,
			"source":             "mcp",
		})
		return ToolJSONResult(map[string]any{
			"user_id":            userID,
			"had_bio":            res.HadBio,
			"previous_bio_bytes": res.PreviousBioBytes,
			"profile":            res.Profile,
		})
	})

	// --- Invites (6) ---

	// 16. list_invites
	srv.RegisterTool(Tool{
		Name:        "list_invites",
		Description: "Admin-only: list public invite code metadata with optional include_revoked and channel_id filters. Never exposes plaintext codes or hashes.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"properties": map[string]any{
				"include_revoked": map[string]any{"type": "boolean", "default": true},
				"channel_id":      map[string]any{"type": "string"},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			IncludeRevoked *bool  `json:"include_revoked"`
			ChannelID      string `json:"channel_id"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.Auth == nil {
			return ToolErrorResult("authentication service is not configured"), nil
		}
		includeRevoked := true
		if in.IncludeRevoked != nil {
			includeRevoked = *in.IncludeRevoked
		}
		invites, err := deps.Auth.ListInvites(ctx, includeRevoked)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		channelID := strings.TrimSpace(in.ChannelID)
		filtered := make([]auth.PublicInvite, 0, len(invites))
		for _, inv := range invites {
			if channelID != "" && inv.ChannelID != channelID {
				continue
			}
			filtered = append(filtered, inv)
		}
		return ToolJSONResult(map[string]any{
			"count":   len(filtered),
			"invites": filtered,
		})
	})

	// 17. get_invite
	srv.RegisterTool(Tool{
		Name:        "get_invite",
		Description: "Admin-only: get public metadata for a single invite code by ID. Never exposes plaintext codes or hashes.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"invite_id"},
			"properties": map[string]any{
				"invite_id": map[string]any{"type": "string", "minLength": 1},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			InviteID string `json:"invite_id"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.Auth == nil {
			return ToolErrorResult("authentication service is not configured"), nil
		}
		inv, err := deps.Auth.GetInvite(ctx, strings.TrimSpace(in.InviteID))
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		return ToolJSONResult(inv)
	})

	// 18. create_invite
	srv.RegisterTool(Tool{
		Name:        "create_invite",
		Description: "Admin-only: create a global or channel-scoped invite code. The plaintext code is returned ONLY in this direct response and is never written to event logs, audit logs, or mumbo://server/invites.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"properties": map[string]any{
				"label":      map[string]any{"type": "string", "maxLength": auth.MaxInviteLabelLength},
				"note":       map[string]any{"type": "string", "maxLength": auth.MaxInviteNoteLength},
				"max_uses":   map[string]any{"type": "integer", "minimum": 0},
				"expires_at": map[string]any{"type": "string", "description": "Optional RFC3339 expiration timestamp."},
				"channel_id": map[string]any{"type": "string", "description": "Optional target channel ID for a channel-scoped invite."},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			Label     string `json:"label"`
			Note      string `json:"note"`
			MaxUses   int    `json:"max_uses"`
			ExpiresAt string `json:"expires_at"`
			ChannelID string `json:"channel_id"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.Auth == nil {
			return ToolErrorResult("authentication service is not configured"), nil
		}
		exp, err := parseOptionalRFC3339(in.ExpiresAt, "expires_at")
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		channelID := strings.TrimSpace(in.ChannelID)
		if channelID != "" {
			if _, err := store.Get(channelID); err != nil {
				return ToolErrorResult(err.Error()), nil
			}
		}
		res, err := deps.Auth.CreateInvite(ctx, auth.CreateInviteInput{
			Label:     in.Label,
			Note:      in.Note,
			MaxUses:   in.MaxUses,
			ExpiresAt: exp,
			CreatedBy: "mcp",
			ChannelID: channelID,
		})
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		// Never write plaintext invite code or hash into event log or audit log.
		meta := map[string]any{
			"invite_id":  res.Invite.ID,
			"channel_id": res.Invite.ChannelID,
			"max_uses":   res.Invite.MaxUses,
			"has_expiry": res.Invite.ExpiresAt != nil,
			"version":    res.Invite.Version,
			"source":     "mcp",
		}
		eventLog.Record("invite_created", res.Invite.ID, meta)
		recordMCPAudit(ctx, deps.Audit, "invite.create", res.Invite.ID, "", "success", meta)
		return ToolJSONResult(res)
	})

	// 19. update_invite
	srv.RegisterTool(Tool{
		Name:        "update_invite",
		Description: "Admin-only: update invite code metadata with optional optimistic locking.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"invite_id"},
			"properties": map[string]any{
				"invite_id":        map[string]any{"type": "string", "minLength": 1},
				"label":            map[string]any{"type": "string", "maxLength": auth.MaxInviteLabelLength},
				"note":             map[string]any{"type": "string", "maxLength": auth.MaxInviteNoteLength},
				"max_uses":         map[string]any{"type": "integer", "minimum": 0},
				"expires_at":       map[string]any{"type": "string", "description": "Optional RFC3339 expiration timestamp."},
				"clear_expires_at": map[string]any{"type": "boolean"},
				"expected_version": map[string]any{"type": "integer", "minimum": 0},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			InviteID        string  `json:"invite_id"`
			Label           *string `json:"label"`
			Note            *string `json:"note"`
			MaxUses         *int    `json:"max_uses"`
			ExpiresAt       string  `json:"expires_at"`
			ClearExpiresAt  bool    `json:"clear_expires_at"`
			ExpectedVersion int64   `json:"expected_version"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.Auth == nil {
			return ToolErrorResult("authentication service is not configured"), nil
		}
		exp, err := parseOptionalRFC3339(in.ExpiresAt, "expires_at")
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		updated, err := deps.Auth.UpdateInvite(ctx, strings.TrimSpace(in.InviteID), auth.UpdateInviteInput{
			Label:           in.Label,
			Note:            in.Note,
			MaxUses:         in.MaxUses,
			ExpiresAt:       exp,
			ClearExpiresAt:  in.ClearExpiresAt,
			ExpectedVersion: in.ExpectedVersion,
		})
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		meta := map[string]any{
			"invite_id":  updated.ID,
			"max_uses":   updated.MaxUses,
			"has_expiry": updated.ExpiresAt != nil,
			"version":    updated.Version,
			"source":     "mcp",
		}
		eventLog.Record("invite_updated", updated.ID, meta)
		recordMCPAudit(ctx, deps.Audit, "invite.update", updated.ID, "", "success", meta)
		return ToolJSONResult(updated)
	})

	// 20. revoke_invite
	srv.RegisterTool(Tool{
		Name:        "revoke_invite",
		Description: "Admin-only: revoke an invite code immediately so it can no longer be consumed.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"invite_id"},
			"properties": map[string]any{
				"invite_id":        map[string]any{"type": "string", "minLength": 1},
				"expected_version": map[string]any{"type": "integer", "minimum": 0},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			InviteID        string `json:"invite_id"`
			ExpectedVersion int64  `json:"expected_version"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.Auth == nil {
			return ToolErrorResult("authentication service is not configured"), nil
		}
		updated, err := deps.Auth.RevokeInvite(ctx, strings.TrimSpace(in.InviteID), "mcp", in.ExpectedVersion)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		meta := map[string]any{
			"invite_id": updated.ID,
			"version":   updated.Version,
			"source":    "mcp",
		}
		eventLog.Record("invite_revoked", updated.ID, meta)
		recordMCPAudit(ctx, deps.Audit, "invite.revoke", updated.ID, "", "success", meta)
		return ToolJSONResult(updated)
	})

	// 21. delete_invite
	srv.RegisterTool(Tool{
		Name:        "delete_invite",
		Description: "Admin-only: permanently delete an invite code record.",
		InputSchema: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"required":             []string{"invite_id"},
			"properties": map[string]any{
				"invite_id":        map[string]any{"type": "string", "minLength": 1},
				"expected_version": map[string]any{"type": "integer", "minimum": 0},
			},
		},
	}, func(ctx context.Context, args json.RawMessage) (CallToolResult, error) {
		var in struct {
			InviteID        string `json:"invite_id"`
			ExpectedVersion int64  `json:"expected_version"`
		}
		if err := decodeToolArgs(args, &in); err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		deps := srv.dependencies()
		if deps.Auth == nil {
			return ToolErrorResult("authentication service is not configured"), nil
		}
		deleted, err := deps.Auth.DeleteInvite(ctx, strings.TrimSpace(in.InviteID), in.ExpectedVersion)
		if err != nil {
			return ToolErrorResult(err.Error()), nil
		}
		meta := map[string]any{
			"invite_id": deleted.ID,
			"version":   deleted.Version,
			"source":    "mcp",
		}
		eventLog.Record("invite_deleted", deleted.ID, meta)
		recordMCPAudit(ctx, deps.Audit, "invite.delete", deleted.ID, "", "success", meta)
		return ToolJSONResult(map[string]any{
			"deleted":   true,
			"invite_id": deleted.ID,
			"version":   deleted.Version,
		})
	})
}

func registerMumboIdentityAdminResources(srv *Server) {
	register := func(uri, name, desc string, build func(ctx context.Context) any) {
		srv.RegisterResource(Resource{
			URI:         uri,
			Name:        name,
			Description: desc,
			MimeType:    "application/json",
		}, func(ctx context.Context) (ResourceContents, error) {
			raw, err := json.MarshalIndent(build(ctx), "", "  ")
			if err != nil {
				return ResourceContents{}, err
			}
			return ResourceContents{URI: uri, MimeType: "application/json", Text: string(raw)}, nil
		})
	}

	register("mumbo://server/rbac", "RBAC Roles & Overrides", "Server RBAC roles and per-channel role permission overrides.", func(ctx context.Context) any {
		deps := srv.dependencies()
		if deps.RBAC == nil {
			return map[string]any{
				"roles":             []rbac.Role{},
				"channel_overrides": map[string]rbac.ChannelRoleOverrides{},
			}
		}
		roles, err := deps.RBAC.ListRoles(ctx)
		if err != nil {
			return map[string]any{"error": err.Error()}
		}
		if roles == nil {
			roles = []rbac.Role{}
		}
		overrides, err := deps.RBAC.ListChannelOverrides(ctx)
		if err != nil {
			return map[string]any{"error": err.Error()}
		}
		if overrides == nil {
			overrides = map[string]rbac.ChannelRoleOverrides{}
		}
		return map[string]any{
			"roles":             roles,
			"channel_overrides": overrides,
		}
	})

	register("mumbo://server/users", "Registered Users", "Redacted registered user directory without password hashes or session tokens.", func(ctx context.Context) any {
		deps := srv.dependencies()
		if deps.Users == nil {
			return users.ListResult{Users: []users.User{}, Total: 0}
		}
		res, err := deps.Users.List(ctx, users.ListQuery{Limit: users.MaxListLimit})
		if err != nil {
			return map[string]any{"error": err.Error()}
		}
		if res.Users == nil {
			res.Users = []users.User{}
		}
		return res
	})

	register("mumbo://server/invites", "Invite Metadata", "Public invite metadata without plaintext invite codes or hashes.", func(ctx context.Context) any {
		deps := srv.dependencies()
		if deps.Auth == nil {
			return map[string]any{"count": 0, "invites": []auth.PublicInvite{}}
		}
		invites, err := deps.Auth.ListInvites(ctx, true)
		if err != nil {
			return map[string]any{"error": err.Error()}
		}
		if invites == nil {
			invites = []auth.PublicInvite{}
		}
		return map[string]any{
			"count":   len(invites),
			"invites": invites,
		}
	})
}

func registerMumboIdentityPrompts(srv *Server) {
	srv.RegisterPrompt(Prompt{
		Name:        "audit_rbac_and_invites",
		Description: "Audit RBAC roles, channel role overrides, registered users, auth mode, invite metadata, and redaction invariants.",
	}, func(_ context.Context, _ map[string]string) (GetPromptResult, error) {
		return GetPromptResult{
			Description: "Audit RBAC hierarchy, registered users, profile moderation, and invite link hygiene.",
			Messages: []PromptMessage{
				{
					Role: "user",
					Content: ContentBlock{
						Type: "text",
						Text: "Audit identity, RBAC, and invites via MCP: (1) call get_auth_status and confirm no passphrase hash or token is exposed; (2) when admin tools are enabled, call list_roles, list_users, and list_invites(include_revoked=true), and read mumbo://server/rbac, mumbo://server/users, and mumbo://server/invites; (3) verify built-in system roles remain intact, deactivated users have revoked sessions, and channel role overrides are scoped as intended; (4) inspect list_events and list_audit_log to confirm zero plaintext invite codes, password hashes, session tokens, or old bio text appear in logs or resources.",
					},
				},
			},
		}, nil
	})
}
