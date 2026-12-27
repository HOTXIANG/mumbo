package api

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strings"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	"github.com/mumbo-org/mumbo/server/internal/attachments"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/retention"
)

const maxAdminRetentionBodyBytes = 16 << 10 // 16 KiB

// WithRetentionStore wires a persisted or in-memory retention.Store into the HTTP server.
func WithRetentionStore(store retention.Store) Option {
	return func(s *Server) {
		s.retention = store
	}
}

// WithRetentionCoordinator wires a shared retention.Coordinator across main,
// background sweepers, and dedicated admin listeners.
func WithRetentionCoordinator(coord *retention.Coordinator) Option {
	return func(s *Server) {
		s.retentionCoord = coord
	}
}

type retentionPolicyInfo struct {
	MessageRetentionSeconds    int64 `json:"message_retention_seconds"`
	AttachmentRetentionSeconds int64 `json:"attachment_retention_seconds"`
	MaxRetentionSeconds        int64 `json:"max_retention_seconds"`
}

type adminRetentionLastSweep struct {
	PurgedMessages    int       `json:"purged_messages"`
	PurgedAttachments int       `json:"purged_attachments"`
	FreedBytes        int64     `json:"freed_bytes"`
	SweptAt           time.Time `json:"swept_at"`
}

type adminRetentionResponse struct {
	MessageRetentionSeconds          int64                    `json:"message_retention_seconds"`
	AttachmentRetentionSeconds       int64                    `json:"attachment_retention_seconds"`
	MinRetentionSeconds              int64                    `json:"min_retention_seconds"`
	MaxRetentionSeconds              int64                    `json:"max_retention_seconds"`
	MessageCleanupIntervalSeconds    int64                    `json:"message_cleanup_interval_seconds"`
	AttachmentCleanupIntervalSeconds int64                    `json:"attachment_cleanup_interval_seconds"`
	Source                           string                   `json:"source"`
	UpdatedAt                        *time.Time               `json:"updated_at,omitempty"`
	UpdatedBy                        string                   `json:"updated_by,omitempty"`
	LastSweep                        *adminRetentionLastSweep `json:"last_sweep"`
}

type adminRetentionPatchRequest struct {
	MessageRetentionSeconds    *int64 `json:"message_retention_seconds"`
	AttachmentRetentionSeconds *int64 `json:"attachment_retention_seconds"`
}

type adminRetentionSweepResponse struct {
	PurgedMessages    int       `json:"purged_messages"`
	PurgedAttachments int       `json:"purged_attachments"`
	FreedBytes        int64     `json:"freed_bytes"`
	SweptAt           time.Time `json:"swept_at"`
}

func (s *Server) retentionMaxTTL() time.Duration {
	if s.cfg.RetentionMaxTTL >= config.MinRetentionTTL {
		return s.cfg.RetentionMaxTTL
	}
	return config.DefaultRetentionMaxTTL
}

func (s *Server) defaultMessageRetentionTTL() time.Duration {
	maxTTL := s.retentionMaxTTL()
	ttl := s.cfg.MessageRetentionTTL
	if ttl <= 0 {
		ttl = config.DefaultMessageRetentionTTL
	}
	ttl, _ = retention.ClampTTL(ttl, config.MinRetentionTTL, maxTTL)
	return ttl
}

func (s *Server) defaultAttachmentRetentionTTL() time.Duration {
	maxTTL := s.retentionMaxTTL()
	ttl := s.cfg.AttachmentRetentionTTL
	if ttl <= 0 {
		ttl = config.DefaultAttachmentRetentionTTL
	}
	ttl, _ = retention.ClampTTL(ttl, config.MinRetentionTTL, maxTTL)
	return ttl
}

type resolvedRetentionPolicy struct {
	msgTTL    time.Duration
	attTTL    time.Duration
	maxTTL    time.Duration
	msgSource string
	attSource string
	source    string
	updatedAt *time.Time
	updatedBy string
}

func (s *Server) resolveEffectiveRetention(ctx context.Context) (resolvedRetentionPolicy, error) {
	maxTTL := s.retentionMaxTTL()
	res := resolvedRetentionPolicy{
		msgTTL:    s.defaultMessageRetentionTTL(),
		attTTL:    s.defaultAttachmentRetentionTTL(),
		maxTTL:    maxTTL,
		msgSource: s.cfg.FieldSource("MUMBO_MESSAGE_RETENTION_TTL"),
		attSource: s.cfg.FieldSource("MUMBO_ATTACHMENT_RETENTION_TTL"),
	}
	if res.msgSource == "env" || res.attSource == "env" {
		res.source = "env"
	} else {
		res.source = "default"
	}

	if s.retention != nil {
		p, found, err := s.retention.Get(ctx)
		if err != nil {
			return resolvedRetentionPolicy{}, err
		}
		if found {
			res.msgTTL, _ = retention.ClampTTL(p.MessageRetentionTTL, config.MinRetentionTTL, maxTTL)
			res.attTTL, _ = retention.ClampTTL(p.AttachmentRetentionTTL, config.MinRetentionTTL, maxTTL)
			src := strings.TrimSpace(p.Source)
			if src == "" {
				src = "persisted"
			}
			res.source = src
			res.msgSource = src
			res.attSource = src
			if !p.UpdatedAt.IsZero() {
				ts := p.UpdatedAt.UTC()
				res.updatedAt = &ts
			}
			res.updatedBy = p.UpdatedBy
		}
	}
	return res, nil
}

func (s *Server) registerAdminRetentionRoutes(mux *http.ServeMux) {
	if s.admin == nil {
		return
	}
	wrap := func(minRole adminauth.Role, h http.HandlerFunc) http.Handler {
		return adminSecurityHeadersMiddleware(s.admin.RequireRole(minRole, h))
	}
	mux.Handle("GET /api/v1/admin/retention", wrap(adminauth.RoleViewer, s.handleAdminGetRetention))
	mux.Handle("PATCH /api/v1/admin/retention", wrap(adminauth.RoleAdmin, s.handleAdminPatchRetention))
	mux.Handle("POST /api/v1/admin/retention/sweep", wrap(adminauth.RoleAdmin, s.handleAdminRetentionSweep))
}

func (s *Server) buildAdminRetentionResponse(p resolvedRetentionPolicy) adminRetentionResponse {
	var lastSweep *adminRetentionLastSweep
	if s.retentionCoord != nil {
		if ls := s.retentionCoord.LastSweep(); ls != nil {
			lastSweep = &adminRetentionLastSweep{
				PurgedMessages:    ls.PurgedMessages,
				PurgedAttachments: ls.PurgedAttachments,
				FreedBytes:        ls.FreedBytes,
				SweptAt:           ls.SweptAt.UTC(),
			}
		}
	}
	return adminRetentionResponse{
		MessageRetentionSeconds:          int64(p.msgTTL / time.Second),
		AttachmentRetentionSeconds:       int64(p.attTTL / time.Second),
		MinRetentionSeconds:              int64(config.MinRetentionTTL / time.Second),
		MaxRetentionSeconds:              int64(p.maxTTL / time.Second),
		MessageCleanupIntervalSeconds:    int64(s.cfg.MessageCleanupInterval / time.Second),
		AttachmentCleanupIntervalSeconds: int64(s.cfg.AttachmentCleanupInterval / time.Second),
		Source:                           p.source,
		UpdatedAt:                        p.updatedAt,
		UpdatedBy:                        p.updatedBy,
		LastSweep:                        lastSweep,
	}
}

func (s *Server) handleAdminGetRetention(w http.ResponseWriter, r *http.Request) {
	policy, err := s.resolveEffectiveRetention(r.Context())
	if err != nil {
		s.logger.Error("failed to read retention policy", "error", "retention store error")
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to load retention policy")
		return
	}
	writeJSON(w, http.StatusOK, s.buildAdminRetentionResponse(policy))
}

func (s *Server) handleAdminPatchRetention(w http.ResponseWriter, r *http.Request) {
	principal, ok := adminauth.PrincipalFromContext(r.Context())
	if !ok {
		writeError(w, http.StatusUnauthorized, "unauthorized", "authentication required")
		return
	}

	var rawBody []byte
	if r.Body != nil {
		var err error
		rawBody, err = io.ReadAll(http.MaxBytesReader(w, r.Body, maxAdminRetentionBodyBytes))
		if err != nil {
			writeError(w, http.StatusBadRequest, "invalid_request", "failed to read request body")
			return
		}
	}
	if len(bytes.TrimSpace(rawBody)) == 0 {
		writeError(w, http.StatusBadRequest, "invalid_retention_ttl", "at least one retention field must be provided")
		return
	}

	var req adminRetentionPatchRequest
	dec := json.NewDecoder(bytes.NewReader(rawBody))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if err := dec.Decode(&struct{}{}); !errors.Is(err, io.EOF) {
		writeError(w, http.StatusBadRequest, "invalid_request", "request body must contain a single JSON object")
		return
	}
	if req.MessageRetentionSeconds == nil && req.AttachmentRetentionSeconds == nil {
		writeError(w, http.StatusBadRequest, "invalid_retention_ttl", "at least one of message_retention_seconds or attachment_retention_seconds is required")
		return
	}

	current, err := s.resolveEffectiveRetention(r.Context())
	if err != nil {
		s.logger.Error("failed to read current retention policy", "error", "retention store error")
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to load retention policy")
		return
	}

	nextMsgTTL := current.msgTTL
	nextAttTTL := current.attTTL
	maxTTL := current.maxTTL

	if req.MessageRetentionSeconds != nil {
		secs := *req.MessageRetentionSeconds
		if secs < int64(config.MinRetentionTTL/time.Second) || secs > int64(maxTTL/time.Second) {
			writeError(w, http.StatusBadRequest, "invalid_retention_ttl", "message_retention_seconds must be within [min_retention_seconds, max_retention_seconds]")
			return
		}
		nextMsgTTL = time.Duration(secs) * time.Second
	}
	if req.AttachmentRetentionSeconds != nil {
		secs := *req.AttachmentRetentionSeconds
		if secs < int64(config.MinRetentionTTL/time.Second) || secs > int64(maxTTL/time.Second) {
			writeError(w, http.StatusBadRequest, "invalid_retention_ttl", "attachment_retention_seconds must be within [min_retention_seconds, max_retention_seconds]")
			return
		}
		nextAttTTL = time.Duration(secs) * time.Second
	}

	if s.retention == nil {
		s.retention = retention.NewMemoryStore(retention.StoreOptions{MaxTTL: maxTTL, Logger: s.logger})
	}
	updated, err := s.retention.Update(r.Context(), nextMsgTTL, nextAttTTL, principal.Subject)
	if err != nil {
		if errors.Is(err, retention.ErrInvalidTTL) {
			writeError(w, http.StatusBadRequest, "invalid_retention_ttl", err.Error())
			return
		}
		s.logger.Error("failed to persist retention policy", "error", "retention store error")
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to save retention policy")
		return
	}

	// Dynamically propagate updated TTLs to active stores and sweep coordinator.
	if ctrl, ok := s.attachments.(attachments.RetentionController); ok {
		ctrl.SetRetentionTTL(updated.AttachmentRetentionTTL)
	}
	if s.retentionCoord != nil {
		s.retentionCoord.SetTTLs(updated.MessageRetentionTTL, updated.AttachmentRetentionTTL)
	}

	s.recordAudit(r, principal.Subject, string(principal.Role), "admin.retention.update", "retention_policy", "", "success", map[string]any{
		"message_retention_seconds":    int64(updated.MessageRetentionTTL / time.Second),
		"attachment_retention_seconds": int64(updated.AttachmentRetentionTTL / time.Second),
		"source":                       updated.Source,
	})

	updatedAt := updated.UpdatedAt.UTC()
	writeJSON(w, http.StatusOK, s.buildAdminRetentionResponse(resolvedRetentionPolicy{
		msgTTL:    updated.MessageRetentionTTL,
		attTTL:    updated.AttachmentRetentionTTL,
		maxTTL:    maxTTL,
		msgSource: updated.Source,
		attSource: updated.Source,
		source:    updated.Source,
		updatedAt: &updatedAt,
		updatedBy: updated.UpdatedBy,
	}))
}

func (s *Server) handleAdminRetentionSweep(w http.ResponseWriter, r *http.Request) {
	principal, ok := adminauth.PrincipalFromContext(r.Context())
	if !ok {
		writeError(w, http.StatusUnauthorized, "unauthorized", "authentication required")
		return
	}

	if s.retentionCoord == nil {
		msgTTL := s.defaultMessageRetentionTTL()
		attTTL := s.defaultAttachmentRetentionTTL()
		if cur, err := s.resolveEffectiveRetention(r.Context()); err == nil {
			msgTTL = cur.msgTTL
			attTTL = cur.attTTL
		}
		s.retentionCoord = retention.NewCoordinator(retention.CoordinatorOptions{
			Messages:               s.messages,
			Attachments:            s.attachments,
			MessageRetentionTTL:    msgTTL,
			AttachmentRetentionTTL: attTTL,
			MaxTTL:                 s.retentionMaxTTL(),
			Logger:                 s.logger,
		})
	}

	res, err := s.retentionCoord.Sweep(r.Context())
	if err != nil {
		s.recordAudit(r, principal.Subject, string(principal.Role), "admin.retention.sweep", "retention_policy", "sweep_error", "error", map[string]any{
			"purged_messages":    res.PurgedMessages,
			"purged_attachments": res.PurgedAttachments,
			"freed_bytes":        res.FreedBytes,
		})
		writeError(w, http.StatusInternalServerError, "internal_error", "retention sweep failed")
		return
	}

	s.recordAudit(r, principal.Subject, string(principal.Role), "admin.retention.sweep", "retention_policy", "", "success", map[string]any{
		"purged_messages":    res.PurgedMessages,
		"purged_attachments": res.PurgedAttachments,
		"freed_bytes":        res.FreedBytes,
		"swept_at":           res.SweptAt.UTC().Format(time.RFC3339Nano),
	})

	writeJSON(w, http.StatusOK, adminRetentionSweepResponse{
		PurgedMessages:    res.PurgedMessages,
		PurgedAttachments: res.PurgedAttachments,
		FreedBytes:        res.FreedBytes,
		SweptAt:           res.SweptAt.UTC(),
	})
}
