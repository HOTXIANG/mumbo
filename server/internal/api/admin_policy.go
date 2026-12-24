package api

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"net/netip"
	"strconv"
	"strings"
	"time"

	"github.com/HOTXIANG/mumbo/server/internal/adminauth"
	"github.com/HOTXIANG/mumbo/server/internal/config"
	"github.com/HOTXIANG/mumbo/server/internal/events"
	"github.com/HOTXIANG/mumbo/server/internal/policy"
)

// DisconnectHook is an optional callback invoked when a ban is created with
// disconnect_active=true. Implementations (such as issue #41) remove matching
// active participants and return the number of disconnected sessions.
type DisconnectHook func(ctx context.Context, ban policy.Ban) (int, error)

// PolicyAuditEvent represents a redacted ban/allowlist mutation event emitted
// to an optional audit callback (such as issue #42).
type PolicyAuditEvent struct {
	Action    string         `json:"action"`
	Actor     string         `json:"actor"`
	ActorRole string         `json:"actor_role"`
	Target    string         `json:"target"`
	Details   map[string]any `json:"details,omitempty"`
	Timestamp time.Time      `json:"timestamp"`
}

// PolicyAuditHook is an optional callback invoked after ban/allowlist mutations.
type PolicyAuditHook func(ctx context.Context, event PolicyAuditEvent)

// WithPolicyStore wires a custom policy.Store (for example, JSON file-backed or SQL).
func WithPolicyStore(store policy.Store) Option {
	return func(s *Server) {
		s.policy = store
	}
}

// WithDisconnectHook wires an optional active-session kick hook invoked when
// POST /api/v1/admin/bans receives disconnect_active=true.
func WithDisconnectHook(hook DisconnectHook) Option {
	return func(s *Server) {
		s.disconnectHook = hook
	}
}

// WithPolicyAuditHook wires an optional audit callback for ban/allowlist mutations.
func WithPolicyAuditHook(hook PolicyAuditHook) Option {
	return func(s *Server) {
		s.policyAuditHook = hook
	}
}

// NewAdminHandlerWithOptions constructs a dedicated /api/v1/admin/* handler with
// optional dependencies such as a shared policy.Store and integration hooks.
func NewAdminHandlerWithOptions(cfg config.Config, svc *adminauth.Service, logger *slog.Logger, opts ...Option) http.Handler {
	if !cfg.AdminReady() {
		return nil
	}
	if logger == nil {
		logger = slog.New(slog.NewTextHandler(io.Discard, nil))
	}
	if svc == nil {
		var err error
		svc, err = adminauth.NewService(adminauth.Options{
			BootstrapToken: cfg.AdminBootstrapToken,
			TrustedProxies: cfg.TrustedProxies,
			CookiePath:     adminauth.DefaultCookiePath,
			CookieSecure:   cfg.AdminCookieSecure,
		})
		if err != nil {
			logger.Warn("admin listener disabled due to invalid admin auth configuration")
			return nil
		}
	}
	s := &Server{
		cfg:    cfg,
		admin:  svc,
		logger: logger,
	}
	for _, opt := range opts {
		if opt != nil {
			opt(s)
		}
	}
	if s.eventLog == nil {
		s.eventLog = events.NewLog(events.DefaultLogCapacity)
	}
	if s.policy == nil {
		s.policy = policy.NewMemoryStore()
	}
	mux := http.NewServeMux()
	s.registerAdminRoutes(mux)
	s.registerAdminPolicyRoutes(mux)
	return s.loggingMiddleware(mux)
}

func (s *Server) registerAdminPolicyRoutes(mux *http.ServeMux) {
	if s.admin == nil {
		return
	}
	if s.policy == nil {
		s.policy = policy.NewMemoryStore()
	}
	wrap := func(minRole adminauth.Role, h http.HandlerFunc) http.Handler {
		return adminSecurityHeadersMiddleware(s.admin.RequireRole(minRole, h))
	}
	mux.Handle("GET /api/v1/admin/bans", wrap(adminauth.RoleViewer, s.handleAdminListBans))
	mux.Handle("POST /api/v1/admin/bans", wrap(adminauth.RoleModerator, s.handleAdminCreateBan))
	mux.Handle("GET /api/v1/admin/bans/{id}", wrap(adminauth.RoleViewer, s.handleAdminGetBan))
	mux.Handle("PATCH /api/v1/admin/bans/{id}", wrap(adminauth.RoleModerator, s.handleAdminUpdateBan))
	mux.Handle("DELETE /api/v1/admin/bans/{id}", wrap(adminauth.RoleModerator, s.handleAdminDeleteBan))

	mux.Handle("GET /api/v1/admin/allowlist", wrap(adminauth.RoleViewer, s.handleAdminGetAllowlist))
	mux.Handle("PUT /api/v1/admin/allowlist", wrap(adminauth.RoleAdmin, s.handleAdminSetAllowlistMode))
	mux.Handle("POST /api/v1/admin/allowlist/{identity}", wrap(adminauth.RoleAdmin, s.handleAdminUpsertAllowlistEntry))
	mux.Handle("DELETE /api/v1/admin/allowlist/{identity}", wrap(adminauth.RoleAdmin, s.handleAdminDeleteAllowlistEntry))
}

type banListResponse struct {
	Bans []policy.Ban `json:"bans"`
}

type createBanRequest struct {
	Identity         string     `json:"identity"`
	IPCIDR           string     `json:"ip_cidr"`
	Reason           string     `json:"reason"`
	ExpiresAt        *time.Time `json:"expires_at"`
	DisconnectActive bool       `json:"disconnect_active"`
}

type createBanResponse struct {
	policy.Ban
	DisconnectedCount *int `json:"disconnected_count,omitempty"`
}

type optionalTime struct {
	Set   bool
	Value *time.Time
}

func (o *optionalTime) UnmarshalJSON(data []byte) error {
	o.Set = true
	trimmed := bytes.TrimSpace(data)
	if bytes.Equal(trimmed, []byte("null")) {
		o.Value = nil
		return nil
	}
	var t time.Time
	if err := json.Unmarshal(trimmed, &t); err != nil {
		return err
	}
	utc := t.UTC()
	o.Value = &utc
	return nil
}

type updateBanRequest struct {
	Identity  *string      `json:"identity"`
	IPCIDR    *string      `json:"ip_cidr"`
	Reason    *string      `json:"reason"`
	ExpiresAt optionalTime `json:"expires_at"`
	Version   int64        `json:"version"`
}

type setAllowlistModeRequest struct {
	Mode    string `json:"mode"`
	Version int64  `json:"version"`
}

type upsertAllowlistEntryRequest struct {
	Note    string `json:"note"`
	Version int64  `json:"version"`
}

type upsertAllowlistEntryResponse struct {
	policy.AllowlistEntry
	AllowlistVersion int64 `json:"allowlist_version"`
}

func (s *Server) handleAdminListBans(w http.ResponseWriter, r *http.Request) {
	principal, _ := adminauth.PrincipalFromContext(r.Context())
	includeExpired := false
	if raw := strings.TrimSpace(r.URL.Query().Get("include_expired")); raw != "" {
		parsed, err := strconv.ParseBool(raw)
		if err != nil {
			writeError(w, http.StatusBadRequest, "invalid_request", "include_expired must be a boolean")
			return
		}
		includeExpired = parsed
	}

	bans, err := s.policy.ListBans(r.Context(), includeExpired)
	if err != nil {
		s.logger.Error("list bans failed", "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to list bans")
		return
	}
	if !principal.Role.Allows(adminauth.RoleAdmin) {
		for i := range bans {
			bans[i].IPCIDR = policy.MaskIPCIDR(bans[i].IPCIDR)
		}
	}
	writeJSON(w, http.StatusOK, banListResponse{Bans: bans})
}

func (s *Server) handleAdminGetBan(w http.ResponseWriter, r *http.Request) {
	principal, _ := adminauth.PrincipalFromContext(r.Context())
	id := strings.TrimSpace(r.PathValue("id"))
	ban, err := s.policy.GetBan(r.Context(), id)
	if err != nil {
		s.writePolicyError(w, err, "get ban")
		return
	}
	setETag(w, ban.Version)
	writeJSON(w, http.StatusOK, redactBanForRole(ban, principal.Role))
}

func (s *Server) handleAdminCreateBan(w http.ResponseWriter, r *http.Request) {
	principal, _ := adminauth.PrincipalFromContext(r.Context())
	var req createBanRequest
	if err := decodeJSON(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}

	if strings.TrimSpace(req.IPCIDR) != "" && !principal.Role.Allows(adminauth.RoleAdmin) {
		writeError(w, http.StatusForbidden, "forbidden", "admin role is required to create IP/CIDR bans")
		return
	}

	ban, err := s.policy.CreateBan(r.Context(), policy.CreateBanInput{
		Identity:  req.Identity,
		IPCIDR:    req.IPCIDR,
		Reason:    req.Reason,
		ExpiresAt: req.ExpiresAt,
		CreatedBy: principal.Subject,
	})
	if err != nil {
		s.writePolicyError(w, err, "create ban")
		return
	}

	resp := createBanResponse{Ban: redactBanForRole(ban, principal.Role)}
	if req.DisconnectActive {
		disconnected := 0
		if s.disconnectHook != nil {
			n, hookErr := s.disconnectHook(r.Context(), ban)
			if hookErr != nil {
				s.logger.Warn("disconnect hook failed after ban creation",
					"ban_id", ban.ID,
					"error", hookErr,
				)
				if s.eventLog != nil {
					s.eventLog.Record("ban_disconnect_failed", ban.ID, map[string]any{
						"ban_id": ban.ID,
					})
				}
			} else {
				disconnected = n
			}
		}
		resp.DisconnectedCount = &disconnected
	}

	s.emitPolicyAudit(r.Context(), "ban_created", principal, ban.ID, map[string]any{
		"ban_id":            ban.ID,
		"identity":          ban.Identity,
		"ip_cidr_masked":    policy.MaskIPCIDR(ban.IPCIDR),
		"version":           ban.Version,
		"disconnect_active": req.DisconnectActive,
	})
	setETag(w, ban.Version)
	writeJSON(w, http.StatusCreated, resp)
}

func (s *Server) handleAdminUpdateBan(w http.ResponseWriter, r *http.Request) {
	principal, _ := adminauth.PrincipalFromContext(r.Context())
	id := strings.TrimSpace(r.PathValue("id"))
	existing, err := s.policy.GetBan(r.Context(), id)
	if err != nil {
		s.writePolicyError(w, err, "update ban")
		return
	}

	var req updateBanRequest
	if err := decodeJSON(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}

	if (existing.IPCIDR != "" || req.IPCIDR != nil) && !principal.Role.Allows(adminauth.RoleAdmin) {
		writeError(w, http.StatusForbidden, "forbidden", "admin role is required to modify IP/CIDR bans")
		return
	}

	expectedVersion, err := resolveExpectedVersion(r.Header.Get("If-Match"), req.Version)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if expectedVersion == 0 && !principal.Role.Allows(adminauth.RoleAdmin) {
		expectedVersion = existing.Version
	}

	input := policy.UpdateBanInput{
		Identity:        req.Identity,
		IPCIDR:          req.IPCIDR,
		Reason:          req.Reason,
		ExpectedVersion: expectedVersion,
	}
	if req.ExpiresAt.Set {
		if req.ExpiresAt.Value == nil {
			input.ClearExpiresAt = true
		} else {
			input.ExpiresAt = req.ExpiresAt.Value
		}
	}

	updated, err := s.policy.UpdateBan(r.Context(), id, input)
	if err != nil {
		s.writePolicyError(w, err, "update ban")
		return
	}

	s.emitPolicyAudit(r.Context(), "ban_updated", principal, updated.ID, map[string]any{
		"ban_id":         updated.ID,
		"identity":       updated.Identity,
		"ip_cidr_masked": policy.MaskIPCIDR(updated.IPCIDR),
		"version":        updated.Version,
	})
	setETag(w, updated.Version)
	writeJSON(w, http.StatusOK, redactBanForRole(updated, principal.Role))
}

func (s *Server) handleAdminDeleteBan(w http.ResponseWriter, r *http.Request) {
	principal, _ := adminauth.PrincipalFromContext(r.Context())
	id := strings.TrimSpace(r.PathValue("id"))
	existing, err := s.policy.GetBan(r.Context(), id)
	if err != nil {
		s.writePolicyError(w, err, "delete ban")
		return
	}
	if existing.IPCIDR != "" && !principal.Role.Allows(adminauth.RoleAdmin) {
		writeError(w, http.StatusForbidden, "forbidden", "admin role is required to delete IP/CIDR bans")
		return
	}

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
	if expectedVersion == 0 && !principal.Role.Allows(adminauth.RoleAdmin) {
		expectedVersion = existing.Version
	}

	deleted, err := s.policy.DeleteBan(r.Context(), id, expectedVersion)
	if err != nil {
		s.writePolicyError(w, err, "delete ban")
		return
	}

	s.emitPolicyAudit(r.Context(), "ban_deleted", principal, deleted.ID, map[string]any{
		"ban_id":         deleted.ID,
		"identity":       deleted.Identity,
		"ip_cidr_masked": policy.MaskIPCIDR(deleted.IPCIDR),
		"version":        deleted.Version,
	})
	w.WriteHeader(http.StatusNoContent)
}

func (s *Server) handleAdminGetAllowlist(w http.ResponseWriter, r *http.Request) {
	state, err := s.policy.GetAllowlist(r.Context())
	if err != nil {
		s.logger.Error("get allowlist failed", "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to get allowlist")
		return
	}
	setETag(w, state.Version)
	writeJSON(w, http.StatusOK, state)
}

func (s *Server) handleAdminSetAllowlistMode(w http.ResponseWriter, r *http.Request) {
	principal, _ := adminauth.PrincipalFromContext(r.Context())
	var req setAllowlistModeRequest
	if err := decodeJSON(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	expectedVersion, err := resolveExpectedVersion(r.Header.Get("If-Match"), req.Version)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}

	state, err := s.policy.SetAllowlistMode(r.Context(), policy.SetAllowlistModeInput{
		Mode:            policy.AllowlistMode(strings.TrimSpace(req.Mode)),
		ExpectedVersion: expectedVersion,
	})
	if err != nil {
		s.writePolicyError(w, err, "update allowlist mode")
		return
	}

	s.emitPolicyAudit(r.Context(), "allowlist_mode_updated", principal, "allowlist", map[string]any{
		"mode":    string(state.Mode),
		"version": state.Version,
	})
	setETag(w, state.Version)
	writeJSON(w, http.StatusOK, state)
}

func (s *Server) handleAdminUpsertAllowlistEntry(w http.ResponseWriter, r *http.Request) {
	principal, _ := adminauth.PrincipalFromContext(r.Context())
	identity := strings.TrimSpace(r.PathValue("identity"))
	var req upsertAllowlistEntryRequest
	if err := decodeOptionalJSON(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	expectedVersion, err := resolveExpectedVersion(r.Header.Get("If-Match"), req.Version)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}

	entry, created, stateVersion, err := s.policy.UpsertAllowlistEntry(r.Context(), policy.UpsertAllowlistInput{
		Identity:        identity,
		Note:            req.Note,
		CreatedBy:       principal.Subject,
		ExpectedVersion: expectedVersion,
	})
	if err != nil {
		s.writePolicyError(w, err, "upsert allowlist entry")
		return
	}

	action := "allowlist_entry_updated"
	status := http.StatusOK
	if created {
		action = "allowlist_entry_created"
		status = http.StatusCreated
	}
	s.emitPolicyAudit(r.Context(), action, principal, entry.Identity, map[string]any{
		"identity":          entry.Identity,
		"version":           entry.Version,
		"allowlist_version": stateVersion,
	})
	setETag(w, entry.Version)
	writeJSON(w, status, upsertAllowlistEntryResponse{
		AllowlistEntry:   entry,
		AllowlistVersion: stateVersion,
	})
}

func (s *Server) handleAdminDeleteAllowlistEntry(w http.ResponseWriter, r *http.Request) {
	principal, _ := adminauth.PrincipalFromContext(r.Context())
	identity := strings.TrimSpace(r.PathValue("identity"))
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

	stateVersion, err := s.policy.DeleteAllowlistEntry(r.Context(), identity, expectedVersion)
	if err != nil {
		s.writePolicyError(w, err, "delete allowlist entry")
		return
	}

	s.emitPolicyAudit(r.Context(), "allowlist_entry_deleted", principal, identity, map[string]any{
		"identity":          identity,
		"allowlist_version": stateVersion,
	})
	w.WriteHeader(http.StatusNoContent)
}

func (s *Server) enforceTokenAccessPolicy(w http.ResponseWriter, r *http.Request, channelID, identity string) bool {
	if s.policy == nil {
		return true
	}
	rawClientIP := adminauth.ClientIP(r, s.cfg.TrustedProxies)
	var clientAddr netip.Addr
	if parsed, ok := policy.ParseClientAddr(rawClientIP); ok {
		clientAddr = parsed
	}

	decision, err := s.policy.CheckAccess(r.Context(), identity, clientAddr)
	if err != nil {
		s.logger.Error("access policy check failed", "channel_id", channelID, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to evaluate access policy")
		return false
	}
	if decision.Allowed {
		return true
	}

	if s.eventLog != nil {
		s.eventLog.Record("token_denied", channelID, map[string]any{
			"channel_id": channelID,
			"identity":   identity,
			"code":       decision.Code,
			"ban_id":     decision.BanID,
		})
	}
	writeError(w, http.StatusForbidden, decision.Code, decision.Reason)
	return false
}

func (s *Server) emitPolicyAudit(ctx context.Context, action string, principal adminauth.Principal, target string, details map[string]any) {
	if s.eventLog != nil {
		s.eventLog.Record(action, target, details)
	}
	if s.policyAuditHook != nil {
		s.policyAuditHook(ctx, PolicyAuditEvent{
			Action:    action,
			Actor:     principal.Subject,
			ActorRole: string(principal.Role),
			Target:    target,
			Details:   details,
			Timestamp: time.Now().UTC(),
		})
	}
}

func (s *Server) writePolicyError(w http.ResponseWriter, err error, op string) {
	switch {
	case errors.Is(err, policy.ErrInvalidInput):
		code := "invalid_request"
		if strings.Contains(err.Error(), "ip_cidr") {
			code = "invalid_ip_cidr"
		}
		writeError(w, http.StatusBadRequest, code, err.Error())
	case errors.Is(err, policy.ErrNotFound):
		writeError(w, http.StatusNotFound, "not_found", err.Error())
	case errors.Is(err, policy.ErrConflict):
		writeError(w, http.StatusConflict, "version_conflict", err.Error())
	default:
		s.logger.Error(op+" failed", "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to "+op)
	}
}

func redactBanForRole(ban policy.Ban, role adminauth.Role) policy.Ban {
	if role.Allows(adminauth.RoleAdmin) {
		return ban
	}
	ban.IPCIDR = policy.MaskIPCIDR(ban.IPCIDR)
	return ban
}

func setETag(w http.ResponseWriter, version int64) {
	w.Header().Set("ETag", `"`+strconv.FormatInt(version, 10)+`"`)
}

func parseIfMatchVersion(header string) (int64, error) {
	raw := strings.TrimSpace(header)
	if raw == "" || raw == "*" {
		return 0, nil
	}
	raw = strings.TrimPrefix(raw, "W/")
	raw = strings.TrimPrefix(raw, "w/")
	raw = strings.Trim(raw, `"`)
	if raw == "" {
		return 0, errors.New("invalid If-Match header")
	}
	v, err := strconv.ParseInt(raw, 10, 64)
	if err != nil || v <= 0 {
		return 0, errors.New("invalid If-Match version")
	}
	return v, nil
}

func parseQueryVersion(r *http.Request) (int64, error) {
	raw := strings.TrimSpace(r.URL.Query().Get("version"))
	if raw == "" {
		return 0, nil
	}
	v, err := strconv.ParseInt(raw, 10, 64)
	if err != nil || v <= 0 {
		return 0, errors.New("version query parameter must be a positive integer")
	}
	return v, nil
}

func resolveExpectedVersion(ifMatch string, explicitVersion int64) (int64, error) {
	if explicitVersion < 0 {
		return 0, errors.New("version must be a positive integer")
	}
	etagVersion, err := parseIfMatchVersion(ifMatch)
	if err != nil {
		return 0, err
	}
	if etagVersion > 0 && explicitVersion > 0 && etagVersion != explicitVersion {
		return 0, errors.New("If-Match header does not match version parameter")
	}
	if etagVersion > 0 {
		return etagVersion, nil
	}
	return explicitVersion, nil
}

func decodeOptionalJSON(w http.ResponseWriter, r *http.Request, dst any) error {
	if r.Body == nil || r.ContentLength == 0 {
		return nil
	}
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxJSONBodyBytes))
	if err != nil {
		return err
	}
	if len(bytes.TrimSpace(body)) == 0 {
		return nil
	}
	dec := json.NewDecoder(bytes.NewReader(body))
	dec.DisallowUnknownFields()
	if err := dec.Decode(dst); err != nil {
		return err
	}
	if err := dec.Decode(&struct{}{}); !errors.Is(err, io.EOF) {
		return errors.New("request body must contain a single JSON object")
	}
	return nil
}
