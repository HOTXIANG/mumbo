package api

import (
	"errors"
	"io"
	"log/slog"
	"maps"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/acl"
	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	"github.com/mumbo-org/mumbo/server/internal/attachments"
	"github.com/mumbo-org/mumbo/server/internal/audit"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/mcp"
	"github.com/mumbo-org/mumbo/server/internal/policy"
	"github.com/mumbo-org/mumbo/server/internal/profile"
	"github.com/mumbo-org/mumbo/server/internal/rbac"
	"github.com/mumbo-org/mumbo/server/internal/retention"
	"github.com/mumbo-org/mumbo/server/internal/users"
)

const maxWebhookFailures = 32

// WithAuditStore wires a durable or in-memory audit.Store into the HTTP server.
func WithAuditStore(store audit.Store) Option {
	return func(s *Server) {
		s.auditStore = store
	}
}

// WithWebhookDiagnostics wires a shared WebhookDiagnostics tracker across
// public and dedicated admin listeners.
func WithWebhookDiagnostics(diag *WebhookDiagnostics) Option {
	return func(s *Server) {
		s.webhookDiag = diag
	}
}

// WithMCPServer wires a pre-constructed mcp.Server so main and dedicated admin
// listeners report live MCP diagnostics from the same instance.
func WithMCPServer(srv *mcp.Server) Option {
	return func(s *Server) {
		s.mcpServer = srv
	}
}

// WithSSEHeartbeat configures the heartbeat comment interval for the SSE event
// stream endpoint (defaults to 15s when non-positive).
func WithSSEHeartbeat(interval time.Duration) Option {
	return func(s *Server) {
		s.sseHeartbeat = interval
	}
}

// NewAdminHandlerWithOptions constructs a dedicated HTTP handler serving only
// /api/v1/admin/* routes with optional shared audit, event log, webhook
// diagnostics, and MCP dependencies.
func NewAdminHandlerWithOptions(
	cfg config.Config,
	svc *adminauth.Service,
	logger *slog.Logger,
	opts ...Option,
) http.Handler {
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
	if s.rooms != nil {
		if s.egress == nil {
			if em, ok := s.rooms.(livekit.EgressManager); ok {
				s.egress = em
			}
		}
		if s.ingress == nil {
			if im, ok := s.rooms.(livekit.IngressManager); ok {
				s.ingress = im
			}
		}
	}
	if s.eventLog == nil {
		s.eventLog = events.NewLog(events.DefaultLogCapacity)
	}
	if s.presence != nil && s.mcpPresence == nil {
		s.mcpPresence = events.NewPresenceStoreWithBackend(s.presence)
	}
	if s.liveSessions == nil {
		s.liveSessions = NewLiveSessionRegistry()
	}
	if s.mcpPresence == nil {
		s.mcpPresence = events.NewPresenceStore()
	}
	if s.auditStore == nil {
		s.auditStore = audit.NewMemoryStore()
	}
	if s.webhookDiag == nil {
		s.webhookDiag = NewWebhookDiagnostics()
	}
	if s.policy == nil {
		s.policy = policy.NewMemoryStore()
	}
	if s.acl == nil {
		s.acl = acl.NewMemoryStore()
	}
	if s.rbac == nil {
		s.rbac = rbac.NewMemoryStore()
	}
	if s.users == nil {
		s.users = users.NewMemoryStore()
	}
	if s.adminMutationLimiter == nil {
		limit := cfg.AdminMutationRateLimitPerMin
		if limit == 0 {
			limit = defaultAdminMutationRateLimitPerMin
		}
		if limit > 0 {
			s.adminMutationLimiter = newClientRateLimiter(limit, defaultRateLimitWindow, nil)
		}
	}
	s.initAuthService()
	if s.profiles == nil {
		s.profiles = profile.NewMemoryProfileStore()
	}
	if s.avatars == nil {
		s.avatars = profile.NewMemoryAvatarStorage(s.effectiveAvatarMaxBytes())
	}
	if s.attachments == nil {
		s.attachments = attachments.NewMemoryStore(attachments.StoreOptions{
			OrphanTTL:        cfg.AttachmentOrphanTTL,
			RetentionTTL:     s.defaultAttachmentRetentionTTL(),
			MaxTotalBytes:    cfg.AttachmentMaxTotalBytes,
			MaxUploaderBytes: cfg.AttachmentMaxUploaderBytes,
		})
	}
	if s.retention == nil {
		s.retention = retention.NewMemoryStore(retention.StoreOptions{
			MaxTTL: s.retentionMaxTTL(),
			Logger: logger,
		})
	}
	if s.retentionCoord == nil {
		s.retentionCoord = retention.NewCoordinator(retention.CoordinatorOptions{
			Messages:               s.messages,
			Attachments:            s.attachments,
			MessageRetentionTTL:    s.defaultMessageRetentionTTL(),
			AttachmentRetentionTTL: s.defaultAttachmentRetentionTTL(),
			MaxTTL:                 s.retentionMaxTTL(),
			Logger:                 logger,
		})
	}
	if s.startedAt.IsZero() {
		s.startedAt = time.Now().UTC()
	}
	if s.metrics != nil && s.channels != nil {
		s.metrics.SetSnapshotProvider(s.stateSnapshot)
	}
	mux := http.NewServeMux()
	s.registerAdminRoutes(mux)
	s.registerAdminPolicyRoutes(mux)
	s.registerAdminACLRoutes(mux)
	s.registerAdminRBACRoutes(mux)
	s.registerAdminUserRoutes(mux)
	s.registerAdminInviteRoutes(mux)
	if ui := s.resolvedAdminUIHandler(); ui != nil {
		mux.Handle("/", ui)
	}
	return s.loggingMiddleware(s.metricsMiddleware(s.recoveryMiddleware(mux)))
}

func (s *Server) registerAdminDiagnosticRoutes(mux *http.ServeMux) {
	wrap := func(h http.Handler) http.Handler {
		return adminSecurityHeadersMiddleware(s.admin.RequireRole(adminauth.RoleViewer, h))
	}
	mux.Handle("GET /api/v1/admin/audit", wrap(http.HandlerFunc(s.handleAdminAudit)))
	mux.Handle("GET /api/v1/admin/events/stream", wrap(http.HandlerFunc(s.handleAdminEventsStream)))
	mux.Handle("GET /api/v1/admin/webhooks/diagnostics", wrap(http.HandlerFunc(s.handleAdminWebhookDiagnostics)))
	mux.Handle("GET /api/v1/admin/mcp/diagnostics", wrap(http.HandlerFunc(s.handleAdminMCPDiagnostics)))
}

func (s *Server) recordAudit(
	r *http.Request,
	actor, role, action, target, reason, outcome string,
	metadata map[string]any,
) {
	if s.auditStore == nil {
		return
	}
	clientIP := ""
	if r != nil {
		clientIP = adminauth.ClientIP(r, s.cfg.TrustedProxies)
	}
	ctx := r.Context()
	if _, err := s.auditStore.Append(ctx, audit.Entry{
		Actor:    actor,
		Role:     role,
		Action:   action,
		Target:   target,
		Reason:   reason,
		ClientIP: clientIP,
		Outcome:  outcome,
		Metadata: metadata,
	}); err != nil {
		s.logger.Warn("failed to record audit entry", "action", action, "error", err)
	}
}

func (s *Server) handleAdminAudit(w http.ResponseWriter, r *http.Request) {
	if s.auditStore == nil {
		writeJSON(w, http.StatusOK, audit.Page{Entries: []audit.Entry{}})
		return
	}

	q := r.URL.Query()
	query := audit.Query{
		Actor:  strings.TrimSpace(q.Get("actor")),
		Action: strings.TrimSpace(q.Get("action")),
		Target: strings.TrimSpace(q.Get("target")),
		Cursor: strings.TrimSpace(q.Get("cursor")),
	}

	if rawSince := strings.TrimSpace(q.Get("since")); rawSince != "" {
		ts, err := parseAuditTime(rawSince)
		if err != nil {
			writeError(w, http.StatusBadRequest, "invalid_since", "since must be a valid RFC3339 timestamp")
			return
		}
		query.Since = ts
	}
	if rawUntil := strings.TrimSpace(q.Get("until")); rawUntil != "" {
		ts, err := parseAuditTime(rawUntil)
		if err != nil {
			writeError(w, http.StatusBadRequest, "invalid_until", "until must be a valid RFC3339 timestamp")
			return
		}
		query.Until = ts
	}
	if !query.Since.IsZero() && !query.Until.IsZero() && query.Since.After(query.Until) {
		writeError(w, http.StatusBadRequest, "invalid_time_range", "since must not be after until")
		return
	}
	if rawLimit := strings.TrimSpace(q.Get("limit")); rawLimit != "" {
		parsed, err := strconv.Atoi(rawLimit)
		if err != nil || parsed <= 0 {
			writeError(w, http.StatusBadRequest, "invalid_limit", "limit must be a positive integer")
			return
		}
		query.Limit = parsed
	}

	page, err := s.auditStore.Query(r.Context(), query)
	if err != nil {
		if errors.Is(err, audit.ErrInvalidCursor) {
			writeError(w, http.StatusBadRequest, "invalid_cursor", err.Error())
			return
		}
		s.logger.Error("audit query failed", "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to query audit log")
		return
	}
	if page.Entries == nil {
		page.Entries = []audit.Entry{}
	}
	writeJSON(w, http.StatusOK, page)
}

func parseAuditTime(raw string) (time.Time, error) {
	if ts, err := time.Parse(time.RFC3339Nano, raw); err == nil {
		return ts.UTC(), nil
	}
	ts, err := time.Parse(time.RFC3339, raw)
	if err != nil {
		return time.Time{}, err
	}
	return ts.UTC(), nil
}

// WebhookFailureSummary captures a bounded, redacted webhook rejection record.
type WebhookFailureSummary struct {
	Timestamp time.Time `json:"timestamp"`
	Reason    string    `json:"reason"`
	Summary   string    `json:"summary"`
}

// WebhookDiagnosticsSnapshot is the read-only JSON shape returned by
// GET /api/v1/admin/webhooks/diagnostics.
type WebhookDiagnosticsSnapshot struct {
	Received          uint64                  `json:"received"`
	Verified          uint64                  `json:"verified"`
	RejectedSignature uint64                  `json:"rejected_signature"`
	RejectedBody      uint64                  `json:"rejected_body"`
	EventsByType      map[string]uint64       `json:"events_by_type"`
	LastReceivedAt    *time.Time              `json:"last_received_at,omitempty"`
	LastVerifiedAt    *time.Time              `json:"last_verified_at,omitempty"`
	LastRejectedAt    *time.Time              `json:"last_rejected_at,omitempty"`
	RecentFailures    []WebhookFailureSummary `json:"recent_failures"`
}

// WebhookDiagnostics tracks LiveKit webhook verification counters, event-type
// tallies, timestamps, and bounded redacted failure summaries.
type WebhookDiagnostics struct {
	mu                sync.RWMutex
	received          uint64
	verified          uint64
	rejectedSignature uint64
	rejectedBody      uint64
	eventsByType      map[string]uint64
	lastReceivedAt    time.Time
	lastVerifiedAt    time.Time
	lastRejectedAt    time.Time
	failures          []WebhookFailureSummary
	now               func() time.Time
}

// NewWebhookDiagnostics constructs an empty thread-safe WebhookDiagnostics tracker.
func NewWebhookDiagnostics() *WebhookDiagnostics {
	return &WebhookDiagnostics{
		eventsByType: make(map[string]uint64),
		failures:     make([]WebhookFailureSummary, 0, maxWebhookFailures),
		now:          func() time.Time { return time.Now().UTC() },
	}
}

func (d *WebhookDiagnostics) recordVerified(eventType string) {
	if d == nil {
		return
	}
	now := d.now()
	name := strings.TrimSpace(eventType)
	if name == "" {
		name = "unknown"
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	d.received++
	d.verified++
	d.eventsByType[name]++
	d.lastReceivedAt = now
	d.lastVerifiedAt = now
}

func (d *WebhookDiagnostics) recordRejectedSignature(summary string) {
	if d == nil {
		return
	}
	now := d.now()
	d.mu.Lock()
	defer d.mu.Unlock()
	d.received++
	d.rejectedSignature++
	d.lastReceivedAt = now
	d.lastRejectedAt = now
	d.appendFailureLocked(now, "invalid_signature", summary)
}

func (d *WebhookDiagnostics) recordRejectedBody(summary string) {
	if d == nil {
		return
	}
	now := d.now()
	d.mu.Lock()
	defer d.mu.Unlock()
	d.received++
	d.rejectedBody++
	d.lastReceivedAt = now
	d.lastRejectedAt = now
	d.appendFailureLocked(now, "invalid_body", summary)
}

func (d *WebhookDiagnostics) appendFailureLocked(ts time.Time, reason, summary string) {
	entry := WebhookFailureSummary{
		Timestamp: ts.UTC(),
		Reason:    events.RedactString(strings.TrimSpace(reason)),
		Summary:   events.RedactString(strings.TrimSpace(summary)),
	}
	if len(d.failures) >= maxWebhookFailures {
		copy(d.failures, d.failures[1:])
		d.failures[len(d.failures)-1] = entry
		return
	}
	d.failures = append(d.failures, entry)
}

// Snapshot returns a deep copy of current webhook diagnostics with newest
// failures first.
func (d *WebhookDiagnostics) Snapshot() WebhookDiagnosticsSnapshot {
	if d == nil {
		return WebhookDiagnosticsSnapshot{
			EventsByType:   map[string]uint64{},
			RecentFailures: []WebhookFailureSummary{},
		}
	}
	d.mu.RLock()
	defer d.mu.RUnlock()

	eventsCopy := make(map[string]uint64, len(d.eventsByType))
	maps.Copy(eventsCopy, d.eventsByType)

	failures := make([]WebhookFailureSummary, len(d.failures))
	for i := range d.failures {
		failures[i] = d.failures[len(d.failures)-1-i]
	}

	var lastRecv, lastVer, lastRej *time.Time
	if !d.lastReceivedAt.IsZero() {
		ts := d.lastReceivedAt.UTC()
		lastRecv = &ts
	}
	if !d.lastVerifiedAt.IsZero() {
		ts := d.lastVerifiedAt.UTC()
		lastVer = &ts
	}
	if !d.lastRejectedAt.IsZero() {
		ts := d.lastRejectedAt.UTC()
		lastRej = &ts
	}

	return WebhookDiagnosticsSnapshot{
		Received:          d.received,
		Verified:          d.verified,
		RejectedSignature: d.rejectedSignature,
		RejectedBody:      d.rejectedBody,
		EventsByType:      eventsCopy,
		LastReceivedAt:    lastRecv,
		LastVerifiedAt:    lastVer,
		LastRejectedAt:    lastRej,
		RecentFailures:    failures,
	}
}

func (s *Server) handleAdminWebhookDiagnostics(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, s.webhookDiag.Snapshot())
}

type adminMCPDiagnosticsResponse struct {
	Enabled             bool                `json:"enabled"`
	Endpoint            string              `json:"endpoint"`
	DebugTools          bool                `json:"debug_tools"`
	AuthRequired        bool                `json:"auth_required"`
	RegisteredTools     []string            `json:"registered_tools"`
	RegisteredResources []string            `json:"registered_resources"`
	RegisteredPrompts   []string            `json:"registered_prompts"`
	TotalCalls          uint64              `json:"total_calls"`
	TotalErrors         uint64              `json:"total_errors"`
	LastCallAt          *time.Time          `json:"last_call_at,omitempty"`
	ToolStats           []mcp.ToolCallStats `json:"tool_stats"`
}

func (s *Server) handleAdminMCPDiagnostics(w http.ResponseWriter, _ *http.Request) {
	endpoint := strings.TrimSpace(s.cfg.MCPPath)
	if endpoint == "" {
		endpoint = config.DefaultMCPPath
	}
	snap := s.mcpServer.Diagnostics()
	writeJSON(w, http.StatusOK, adminMCPDiagnosticsResponse{
		Enabled:             s.cfg.MCPEnabled,
		Endpoint:            endpoint,
		DebugTools:          s.cfg.MCPAllowDebugTools,
		AuthRequired:        strings.TrimSpace(s.cfg.MCPAuthToken) != "",
		RegisteredTools:     snap.RegisteredTools,
		RegisteredResources: snap.RegisteredResources,
		RegisteredPrompts:   snap.RegisteredPrompts,
		TotalCalls:          snap.TotalCalls,
		TotalErrors:         snap.TotalErrors,
		LastCallAt:          snap.LastCallAt,
		ToolStats:           snap.ToolStats,
	})
}
