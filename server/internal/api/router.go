package api

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/url"
	"strings"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/acl"
	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	"github.com/mumbo-org/mumbo/server/internal/adminui"
	"github.com/mumbo-org/mumbo/server/internal/attachments"
	"github.com/mumbo-org/mumbo/server/internal/audiomix"
	"github.com/mumbo-org/mumbo/server/internal/audit"
	"github.com/mumbo-org/mumbo/server/internal/auth"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/mcp"
	"github.com/mumbo-org/mumbo/server/internal/message"
	"github.com/mumbo-org/mumbo/server/internal/nodes"
	"github.com/mumbo-org/mumbo/server/internal/observability"
	"github.com/mumbo-org/mumbo/server/internal/policy"
	"github.com/mumbo-org/mumbo/server/internal/presence"
	"github.com/mumbo-org/mumbo/server/internal/profile"
	"github.com/mumbo-org/mumbo/server/internal/rbac"
	"github.com/mumbo-org/mumbo/server/internal/retention"
	"github.com/mumbo-org/mumbo/server/internal/users"
)

const (
	maxJSONBodyBytes            = 1 << 20 // 1 MiB
	maxIdentityLength           = 128
	maxDisplayNameLen           = 128
	roomCallTimeout             = 5 * time.Second
	defaultConflictProbeTimeout = 1 * time.Second
)

// Server wires HTTP routes for the Mumbo control plane API.
type Server struct {
	cfg                     config.Config
	channels                *channel.Store
	messages                message.MessageStore
	profiles                profile.ProfileStore
	avatars                 profile.AvatarStorage
	attachments             attachments.Store
	retention               retention.Store
	retentionCoord          *retention.Coordinator
	minter                  livekit.TokenMinter
	webhooks                livekit.WebhookVerifier
	rooms                   livekit.RoomManager
	egress                  livekit.EgressManager
	ingress                 livekit.IngressManager
	agents                  livekit.AgentDispatcher
	presence                *presence.Tracker
	reconciler              *presence.Reconciler
	eventLog                *events.Log
	auditStore              audit.Store
	webhookDiag             *WebhookDiagnostics
	mcpPresence             *events.PresenceStore
	mcpServer               *mcp.Server
	admin                   *adminauth.Service
	authStore               auth.Store
	auth                    *auth.Service
	adminUI                 http.Handler
	policy                  policy.Store
	acl                     acl.Store
	rbac                    rbac.Store
	users                   users.Store
	sessionRevoker          users.SessionRevoker
	disconnectHook          DisconnectHook
	policyAuditHook         PolicyAuditHook
	auditHook               AuditHook
	health                  observability.HealthChecker
	metrics                 *observability.Metrics
	startedAt               time.Time
	sharedAdminRoutes       bool
	conflictProbeTimeout    time.Duration
	sseHeartbeat            time.Duration
	publicEvents            *PublicEventHub
	publicEventSubBuf       int
	authLimiter             *clientRateLimiter
	tokenLimiter            *clientRateLimiter
	channelCreateLimiter    *clientRateLimiter
	channelMoveLimiter      *clientRateLimiter
	messageLimiter          *clientRateLimiter
	treeBroadcastLimiter    *clientRateLimiter
	mentionAllLimiter       *clientRateLimiter
	inviteLimiter           *clientRateLimiter
	typingLimiter           *clientRateLimiter
	typing                  *typingRegistry
	attachmentUploadLimiter *clientRateLimiter
	statusLimiter           *clientRateLimiter
	loopbackLimiter         *clientRateLimiter
	loopbackIdentityLimiter *clientRateLimiter
	adminMutationLimiter    *clientRateLimiter
	loopbackSessions        *loopbackSessionStore
	liveSessions            *LiveSessionRegistry
	nodes                   *nodes.Registry
	audioMix                *audiomix.Manager
	audioMixLimiter         *clientRateLimiter
	logger                  *slog.Logger
}

// Option configures optional dependencies on Server.
type Option func(*Server)

// WithAdminService wires a custom adminauth.Service (for example, backed by a
// non-memory SessionStore or custom rate limiter).
func WithAdminService(svc *adminauth.Service) Option {
	return func(s *Server) {
		s.admin = svc
	}
}

// WithAdminUIHandler wires a pre-constructed static SPA handler for the admin
// ops panel (served on the dedicated admin listener or opt-in MUMBO_ADMIN_MOUNT_PATH).
func WithAdminUIHandler(h http.Handler) Option {
	return func(s *Server) {
		s.adminUI = h
	}
}

// WithSharedAdminRoutes controls whether /api/v1/admin/* routes are mounted on
// the main HTTP handler when admin is configured. Disable this when serving
// admin endpoints on a dedicated MUMBO_ADMIN_LISTEN_ADDR listener.
func WithSharedAdminRoutes(enabled bool) Option {
	return func(s *Server) {
		s.sharedAdminRoutes = enabled
	}
}

// WithChannelStore wires a Channel Store (used by NewAdminHandlerWithOptions
// so dedicated admin listeners expose accurate channel counts).
func WithChannelStore(cs *channel.Store) Option {
	return func(s *Server) {
		s.channels = cs
	}
}

// WithRoomManager wires a LiveKit RoomManager for best-effort room lifecycle calls.
func WithRoomManager(rm livekit.RoomManager) Option {
	return func(s *Server) {
		s.rooms = rm
	}
}

// WithConflictProbeTimeout overrides the timeout applied to LiveKit
// ParticipantInspector.GetParticipant conflict probes inside
// isIdentityActiveInRoom. Non-positive values fall back to
// defaultConflictProbeTimeout (1s).
func WithConflictProbeTimeout(d time.Duration) Option {
	return func(s *Server) {
		if d <= 0 {
			s.conflictProbeTimeout = defaultConflictProbeTimeout
			return
		}
		s.conflictProbeTimeout = d
	}
}

func (s *Server) effectiveConflictProbeTimeout() time.Duration {
	if s.conflictProbeTimeout > 0 {
		return s.conflictProbeTimeout
	}
	return defaultConflictProbeTimeout
}

// WithPresenceTracker wires a live presence Tracker for webhooks, capacity checks,
// and GET /api/v1/presence.
func WithPresenceTracker(pt *presence.Tracker) Option {
	return func(s *Server) {
		s.presence = pt
	}
}

// WithPresenceReconciler wires an optional periodic/on-demand LiveKit presence Reconciler.
func WithPresenceReconciler(r *presence.Reconciler) Option {
	return func(s *Server) {
		s.reconciler = r
	}
}

// WithEventLog wires a diagnostic event ring buffer for HTTP handlers and MCP tools.
func WithEventLog(l *events.Log) Option {
	return func(s *Server) {
		s.eventLog = l
	}
}

// WithPublicEventHub wires a shared PublicEventHub for GET /api/v1/events.
func WithPublicEventHub(hub *PublicEventHub) Option {
	return func(s *Server) {
		s.publicEvents = hub
	}
}

// WithPresenceStore wires the MCP webhook-driven PresenceStore shared with HTTP handlers.
func WithPresenceStore(ps *events.PresenceStore) Option {
	return func(s *Server) {
		s.mcpPresence = ps
	}
}

// WithHealthChecker wires a custom dependency HealthChecker for /readyz and admin overview.
func WithHealthChecker(hc observability.HealthChecker) Option {
	return func(s *Server) {
		s.health = hc
	}
}

// WithMetrics wires a Prometheus Metrics registry for HTTP/domain instrumentation and /metrics.
func WithMetrics(m *observability.Metrics) Option {
	return func(s *Server) {
		s.metrics = m
	}
}

// WithStartedAt records the server startup timestamp used for uptime_seconds reporting.
func WithStartedAt(t time.Time) Option {
	return func(s *Server) {
		s.startedAt = t.UTC()
	}
}

// WithTokenRateLimiter overrides the per-IP sliding-window limiter for
// POST /api/v1/channels/{id}/token. A non-positive limitPerMin disables limiting.
func WithTokenRateLimiter(limitPerMin int, now func() time.Time) Option {
	return func(s *Server) {
		s.tokenLimiter = newClientRateLimiter(limitPerMin, defaultRateLimitWindow, now)
	}
}

// WithChannelCreateRateLimiter overrides the per-IP sliding-window limiter for
// POST /api/v1/channels. A non-positive limitPerMin disables limiting.
func WithChannelCreateRateLimiter(limitPerMin int, now func() time.Time) Option {
	return func(s *Server) {
		s.channelCreateLimiter = newClientRateLimiter(limitPerMin, defaultRateLimitWindow, now)
	}
}

// WithStatusRateLimiter overrides the per-IP sliding-window limiter for
// GET /api/v1/status. A non-positive limitPerMin disables limiting.
func WithStatusRateLimiter(limitPerMin int, now func() time.Time) Option {
	return func(s *Server) {
		s.statusLimiter = newClientRateLimiter(limitPerMin, defaultRateLimitWindow, now)
	}
}

// NewHandler constructs the configured HTTP handler for mumbo-server with default
// in-memory diagnostic event log and MCP presence store instances.
func NewHandler(
	cfg config.Config,
	channels *channel.Store,
	minter livekit.TokenMinter,
	webhooks livekit.WebhookVerifier,
	logger *slog.Logger,
) http.Handler {
	return NewHandlerWithOptions(cfg, channels, minter, webhooks, logger)
}

// NewHandlerWithDeps constructs the configured HTTP handler with explicit shared
// diagnostic event log and MCP presence store dependencies.
func NewHandlerWithDeps(
	cfg config.Config,
	channels *channel.Store,
	minter livekit.TokenMinter,
	webhooks livekit.WebhookVerifier,
	eventLog *events.Log,
	mcpPresence *events.PresenceStore,
	logger *slog.Logger,
) http.Handler {
	return NewHandlerWithOptions(
		cfg,
		channels,
		minter,
		webhooks,
		logger,
		WithEventLog(eventLog),
		WithPresenceStore(mcpPresence),
	)
}

// NewHandlerWithOptions constructs the configured HTTP handler with optional
// RoomManager, presence Tracker, diagnostic event log, and MCP presence store dependencies.
func NewHandlerWithOptions(
	cfg config.Config,
	channels *channel.Store,
	minter livekit.TokenMinter,
	webhooks livekit.WebhookVerifier,
	logger *slog.Logger,
	opts ...Option,
) http.Handler {
	if logger == nil {
		logger = slog.New(slog.NewTextHandler(io.Discard, nil))
	}

	s := &Server{
		cfg:               cfg,
		channels:          channels,
		minter:            minter,
		webhooks:          webhooks,
		sharedAdminRoutes: true,
		logger:            logger,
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
	if s.publicEvents == nil {
		s.publicEvents = NewPublicEventHub(defaultPublicEventCapacity)
	}
	if s.channels != nil {
		s.channels.AddChangeListener(s.publicEvents.PublishChannelChange)
	}
	if s.presence != nil {
		s.presence.AddChangeListener(s.publicEvents.PublishPresenceChange)
		s.presence.AddLiveStreamListener(s.publicEvents.PublishLiveStreamChange)
	}
	if s.auditStore == nil {
		s.auditStore = audit.NewMemoryStore()
	}
	if s.webhookDiag == nil {
		s.webhookDiag = NewWebhookDiagnostics()
	}
	if s.presence != nil && s.mcpPresence == nil {
		s.mcpPresence = events.NewPresenceStoreWithBackend(s.presence)
	}
	if s.mcpPresence == nil {
		s.mcpPresence = events.NewPresenceStore()
	}
	if s.policy == nil {
		s.policy = policy.NewMemoryStore()
	}
	if s.messages == nil {
		s.messages = message.NewMemoryStore()
	}
	if s.profiles == nil {
		s.profiles = profile.NewMemoryProfileStore()
	}
	if s.avatars == nil {
		s.avatars = profile.NewMemoryAvatarStorage(s.effectiveAvatarMaxBytes())
	}
	if s.attachments == nil {
		s.attachments = attachments.NewMemoryStore(attachments.StoreOptions{
			OrphanTTL:         cfg.AttachmentOrphanTTL,
			RetentionTTL:      s.defaultAttachmentRetentionTTL(),
			MaxTotalBytes:     cfg.AttachmentMaxTotalBytes,
			MaxUploaderBytes:  cfg.AttachmentMaxUploaderBytes,
			LiveVideoMaxBytes: cfg.AttachmentLiveVideoMaxBytes,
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
	if s.acl == nil {
		s.acl = acl.NewMemoryStore()
	}
	if s.rbac == nil {
		s.rbac = rbac.NewMemoryStore()
	}
	if s.users == nil {
		s.users = users.NewMemoryStore()
	}
	s.initAuthService()
	if s.channels != nil {
		s.channels.AddChangeListener(s.revokeInvitesOfDeletedChannel)
	}
	if s.agents == nil && s.rooms != nil {
		if ad, ok := s.rooms.(livekit.AgentDispatcher); ok {
			s.agents = ad
		}
	}
	if s.startedAt.IsZero() {
		s.startedAt = time.Now().UTC()
	}
	if s.metrics != nil {
		s.metrics.SetSnapshotProvider(s.stateSnapshot)
	}
	if s.tokenLimiter == nil && cfg.TokenRateLimitPerMin > 0 {
		s.tokenLimiter = newClientRateLimiter(cfg.TokenRateLimitPerMin, defaultRateLimitWindow, nil)
	}
	if s.authLimiter == nil && cfg.AuthRateLimitPerMin > 0 {
		s.authLimiter = newClientRateLimiter(cfg.AuthRateLimitPerMin, defaultRateLimitWindow, nil)
	}
	if s.channelCreateLimiter == nil && cfg.ChannelCreateRateLimitPerMin > 0 {
		s.channelCreateLimiter = newClientRateLimiter(cfg.ChannelCreateRateLimitPerMin, defaultRateLimitWindow, nil)
	}
	if s.messageLimiter == nil && cfg.MessageRateLimitPerMin > 0 {
		s.messageLimiter = newClientRateLimiter(cfg.MessageRateLimitPerMin, defaultRateLimitWindow, nil)
	}
	if s.treeBroadcastLimiter == nil && cfg.TreeBroadcastRateLimitPerMin > 0 {
		s.treeBroadcastLimiter = newClientRateLimiter(cfg.TreeBroadcastRateLimitPerMin, defaultRateLimitWindow, nil)
	}
	if s.mentionAllLimiter == nil {
		s.mentionAllLimiter = newClientRateLimiter(defaultMentionAllRateLimitPerMin, defaultRateLimitWindow, nil)
	}
	if s.typingLimiter == nil {
		s.typingLimiter = newClientRateLimiter(defaultTypingRateLimitPerMin, defaultRateLimitWindow, nil)
	}
	if s.inviteLimiter == nil {
		s.inviteLimiter = newClientRateLimiter(inviteCreateLimit, inviteCreateWindow, nil)
	}
	if s.typing == nil {
		s.typing = newTypingRegistry()
	}
	if s.attachmentUploadLimiter == nil && cfg.AttachmentUploadRateLimitPerMin > 0 {
		s.attachmentUploadLimiter = newClientRateLimiter(cfg.AttachmentUploadRateLimitPerMin, defaultRateLimitWindow, nil)
	}
	if s.statusLimiter == nil && cfg.StatusRateLimitPerMin > 0 {
		s.statusLimiter = newClientRateLimiter(cfg.StatusRateLimitPerMin, defaultRateLimitWindow, nil)
	}
	if s.loopbackLimiter == nil {
		s.loopbackLimiter = newClientRateLimiter(defaultLoopbackRateLimitPerMin, defaultRateLimitWindow, nil)
	}
	if s.loopbackIdentityLimiter == nil {
		s.loopbackIdentityLimiter = newClientRateLimiter(defaultLoopbackRateLimitPerMin, defaultRateLimitWindow, nil)
	}
	if s.channelMoveLimiter == nil {
		s.channelMoveLimiter = newClientRateLimiter(defaultChannelMoveRateLimitPerMin, defaultRateLimitWindow, nil)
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
	if s.loopbackSessions == nil {
		s.loopbackSessions = newLoopbackSessionStore(nil)
	}
	if s.liveSessions == nil {
		s.liveSessions = NewLiveSessionRegistry()
	}
	if s.audioMixLimiter == nil {
		s.audioMixLimiter = newClientRateLimiter(defaultAudioMixRateLimitPerMin, defaultRateLimitWindow, nil)
	}
	if s.audioMix == nil {
		s.audioMix = audiomix.NewManager(audiomix.Options{HeartbeatTTL: cfg.EffectiveMixerHeartbeatTTL()})
	}
	s.wireAudioMixListeners()

	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", s.handleHealth)
	mux.HandleFunc("GET /readyz", s.handleReady)
	mux.HandleFunc("GET /api/v1/server", s.handleServerInfo)
	mux.HandleFunc("POST /api/v1/auth/session", s.rateLimitMiddleware("auth_session", s.authLimiter, s.handleCreateAuthSession))
	mux.HandleFunc("POST /api/v1/auth/refresh", s.rateLimitMiddleware("auth_refresh", s.authLimiter, s.handleRefreshAuthSession))
	mux.HandleFunc("POST /api/v1/auth/logout", s.handleLogoutAuthSession)
	mux.HandleFunc("GET /api/v1/auth/me", s.handleAuthMe)
	statusHandler := s.rateLimitMiddleware("status_probe", s.statusLimiter, s.handleStatus)
	mux.HandleFunc("GET /api/v1/status", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("X-Content-Type-Options", "nosniff")
		statusHandler(w, r)
	})
	mux.HandleFunc("GET /api/v1/channels", s.handleListChannels)
	mux.HandleFunc("POST /api/v1/channels", s.rateLimitMiddleware("channel_create", s.channelCreateLimiter, s.handleCreateChannel))
	mux.HandleFunc("GET /api/v1/channels/{id}", s.handleGetChannel)
	mux.HandleFunc("PATCH /api/v1/channels/{id}", s.handleUpdateChannel)
	mux.HandleFunc("DELETE /api/v1/channels/{id}", s.handleDeleteChannel)
	mux.HandleFunc("GET /api/v1/channels/{id}/invites", s.handleListChannelInvites)
	mux.HandleFunc("POST /api/v1/channels/{id}/invites", s.handleCreateChannelInvite)
	mux.HandleFunc("DELETE /api/v1/invites/{id}", s.handleRevokeOwnInvite)
	mux.HandleFunc("POST /api/v1/channels/{id}/token", s.rateLimitMiddleware("token_mint", s.tokenLimiter, s.handleCreateToken))
	mux.HandleFunc("POST /api/v1/channels/{id}/token/refresh", s.rateLimitMiddleware("token_refresh", s.tokenLimiter, s.handleRefreshToken))
	mux.HandleFunc("GET /api/v1/channels/{id}/audio-mix/preferences", s.handleGetAudioMixPreferences)
	mux.HandleFunc("PUT /api/v1/channels/{id}/audio-mix/preferences", s.rateLimitMiddleware("audio_mix_preferences", s.audioMixLimiter, s.handlePutAudioMixPreferences))
	mux.HandleFunc("DELETE /api/v1/channels/{id}/audio-mix/preferences", s.rateLimitMiddleware("audio_mix_preferences", s.audioMixLimiter, s.handleDeleteAudioMixPreferences))
	mux.HandleFunc("POST /api/v1/channels/{id}/participants/{identity}/move", s.rateLimitMiddleware("channel_move", s.channelMoveLimiter, s.handleMoveChannelParticipant))
	mux.HandleFunc("POST /api/v1/channels/{id}/live/token", s.rateLimitMiddleware("live_token_mint", s.tokenLimiter, s.handleCreateChannelLiveToken))
	mux.HandleFunc("POST /api/v1/channels/{id}/live/whip", s.handleCreateChannelWHIP)
	mux.HandleFunc("GET /api/v1/channels/{id}/live", s.handleGetChannelLive)
	mux.HandleFunc("DELETE /api/v1/channels/{id}/live/whip/{ingressID}", s.handleDeleteChannelWHIP)
	mux.HandleFunc("GET /api/v1/channels/{id}/messages", s.handleListChannelMessages)
	mux.HandleFunc("GET /api/v1/channels/{id}/messages/search", s.rateLimitMiddleware("message_search", s.messageLimiter, s.handleSearchChannelMessages))
	mux.HandleFunc("POST /api/v1/channels/{id}/messages", s.rateLimitMiddleware("message_send", s.messageLimiter, s.handleCreateChannelMessage))
	mux.HandleFunc("PATCH /api/v1/channels/{id}/messages/{messageId}", s.rateLimitMiddleware("message_update", s.messageLimiter, s.handleUpdateChannelMessage))
	mux.HandleFunc("DELETE /api/v1/channels/{id}/messages/{messageId}", s.rateLimitMiddleware("message_delete", s.messageLimiter, s.handleDeleteChannelMessage))
	mux.HandleFunc("PUT /api/v1/channels/{id}/messages/{messageId}/reactions/{emoji}", s.rateLimitMiddleware("message_reaction_add", s.messageLimiter, s.handleAddChannelReaction))
	mux.HandleFunc("DELETE /api/v1/channels/{id}/messages/{messageId}/reactions/{emoji}", s.rateLimitMiddleware("message_reaction_remove", s.messageLimiter, s.handleRemoveChannelReaction))
	mux.HandleFunc("POST /api/v1/channels/{id}/messages/tree", s.rateLimitMiddleware("message_tree_broadcast", s.treeBroadcastLimiter, s.handleCreateTreeBroadcastMessage))
	mux.HandleFunc("GET /api/v1/channels/{id}/read-cursor", s.handleGetReadCursor)
	mux.HandleFunc("PUT /api/v1/channels/{id}/read-cursor", s.handleSetReadCursor)
	mux.HandleFunc("GET /api/v1/channels/{id}/read-cursors", s.handleListChannelReadCursors)
	mux.HandleFunc("POST /api/v1/channels/{id}/typing", s.handleSetChannelTyping)
	mux.HandleFunc("GET /api/v1/direct-messages", s.handleListDirectConversations)
	mux.HandleFunc("GET /api/v1/direct-messages/{identity}", s.handleListDirectMessages)
	mux.HandleFunc("GET /api/v1/direct-messages/{identity}/search", s.rateLimitMiddleware("direct_message_search", s.messageLimiter, s.handleSearchDirectMessages))
	mux.HandleFunc("POST /api/v1/direct-messages/{identity}", s.rateLimitMiddleware("direct_message_send", s.messageLimiter, s.handleCreateDirectMessage))
	mux.HandleFunc("PATCH /api/v1/direct-messages/{identity}/messages/{messageId}", s.rateLimitMiddleware("direct_message_update", s.messageLimiter, s.handleUpdateDirectMessage))
	mux.HandleFunc("DELETE /api/v1/direct-messages/{identity}/messages/{messageId}", s.rateLimitMiddleware("direct_message_delete", s.messageLimiter, s.handleDeleteDirectMessage))
	mux.HandleFunc("PUT /api/v1/direct-messages/{identity}/messages/{messageId}/reactions/{emoji}", s.rateLimitMiddleware("direct_message_reaction_add", s.messageLimiter, s.handleAddDirectReaction))
	mux.HandleFunc("DELETE /api/v1/direct-messages/{identity}/messages/{messageId}/reactions/{emoji}", s.rateLimitMiddleware("direct_message_reaction_remove", s.messageLimiter, s.handleRemoveDirectReaction))
	mux.HandleFunc("GET /api/v1/direct-messages/{identity}/read-cursor", s.handleGetDirectReadCursor)
	mux.HandleFunc("PUT /api/v1/direct-messages/{identity}/read-cursor", s.handleSetDirectReadCursor)
	mux.HandleFunc("POST /api/v1/direct-messages/{identity}/typing", s.handleSetDirectTyping)
	mux.HandleFunc("POST /api/v1/attachments", s.rateLimitMiddleware("attachment_upload", s.attachmentUploadLimiter, s.handleUploadAttachment))
	mux.HandleFunc("PUT /api/v1/attachments/{id}/live-video", s.rateLimitMiddleware("attachment_live_video_upload", s.attachmentUploadLimiter, s.handleUploadLiveVideo))
	mux.HandleFunc("GET /api/v1/attachments/{id}", s.handleDownloadAttachment)
	mux.HandleFunc("POST /api/v1/loopback/session", s.rateLimitMiddleware("loopback_session", s.loopbackLimiter, s.handleCreateLoopbackSession))
	mux.HandleFunc("DELETE /api/v1/loopback/session/{session_id}", s.handleDeleteLoopbackSession)
	mux.HandleFunc("GET /api/v1/users/{id}/profile", s.handleGetUserProfile)
	mux.HandleFunc("PATCH /api/v1/users/{id}/profile", s.handlePatchUserProfile)
	mux.HandleFunc("GET /api/v1/users/{id}/avatar", s.handleGetUserAvatar)
	mux.HandleFunc("PUT /api/v1/users/{id}/avatar", s.handlePutUserAvatar)
	mux.HandleFunc("DELETE /api/v1/users/{id}/avatar", s.handleDeleteUserAvatar)
	mux.HandleFunc("GET /api/v1/presence", s.handleListPresence)
	mux.HandleFunc("GET /api/v1/events", s.handleEventsStream)
	mux.HandleFunc("POST /api/v1/webhooks/livekit", s.handleLiveKitWebhook)
	s.registerMixerInternalRoutes(mux)

	if cfg.MCPEnabled {
		mcpPath := strings.TrimSpace(cfg.MCPPath)
		if mcpPath == "" {
			mcpPath = config.DefaultMCPPath
		}
		if s.metrics != nil {
			s.metrics.RegisterRouteTemplate(mcpPath)
		}
		if s.mcpServer == nil {
			s.mcpServer = mcp.NewMumboServer(cfg, channels, minter, s.eventLog, s.mcpPresence)
		}
		var webhookDiagFn func() any
		if s.webhookDiag != nil {
			diag := s.webhookDiag
			webhookDiagFn = func() any { return diag.Snapshot() }
		}
		s.mcpServer.SetDependencies(mcp.Dependencies{
			Rooms:           s.rooms,
			Egress:          s.egress,
			Ingress:         s.ingress,
			Agents:          s.agents,
			Nodes:           s.nodes,
			Policy:          s.policy,
			ACL:             s.acl,
			Audit:           s.auditStore,
			Health:          s.health,
			PresenceTracker: s.presence,
			Messages:        s.messages,
			RBAC:            s.rbac,
			Users:           s.users,
			SessionRevoker:  s.sessionRevoker,
			Profiles:        s.profiles,
			Avatars:         s.avatars,
			Attachments:     s.attachments,
			Retention:       s.retention,
			RetentionCoord:  s.retentionCoord,
			ListChannelLive: func(channelID string) any {
				ch, err := s.channels.Get(channelID)
				if err != nil {
					return nil
				}
				voiceRT, streamRT, streamSplit, _ := s.resolveChannelNodes(ch)
				streams := s.mergedLiveStreams(ch.ID, "")
				displayRoom := ch.RoomName()
				if streamSplit {
					displayRoom = ch.LiveRoomName()
				}
				return channelLiveResponse{
					ChannelID:            ch.ID,
					RoomName:             displayRoom,
					VoiceNodeID:          voiceRT.Node.ID,
					StreamNodeID:         streamRT.Node.ID,
					StreamNodeRegion:     streamRT.Node.Region,
					StreamSplit:          streamSplit,
					E2EEEnabled:          ch.E2EEEnabled,
					WHIPAvailable:        streamRT.Ingress != nil && !ch.E2EEEnabled,
					MaxConcurrentStreams: s.cfg.EffectiveLiveMaxConcurrentStreams(),
					ActiveCount:          len(streams),
					Streams:              streams,
				}
			},
			ListAllLive: func() any {
				items := s.mergedLiveStreams("", "")
				if items == nil {
					items = []presence.LiveStream{}
				}
				return items
			},
			Auth: s.auth,
			OnMessageCreated: func(msg message.Message) {
				if ch, err := s.channels.Get(msg.ChannelID); err == nil {
					s.publicEvents.PublishMessageCreated(msg, ch.RoomName())
				}
			},
			OnMessageUpdated: func(msg message.Message) {
				if ch, err := s.channels.Get(msg.ChannelID); err == nil {
					s.publicEvents.PublishMessageUpdated(msg, ch.RoomName())
				}
			},
			OnMessageDeleted: func(msg message.Message) {
				if ch, err := s.channels.Get(msg.ChannelID); err == nil {
					s.publicEvents.PublishMessageDeleted(msg, ch.RoomName())
				}
			},
			OnMessageReactionsUpdated: func(msg message.Message, emoji string, count int, actor, action string) {
				if ch, err := s.channels.Get(msg.ChannelID); err == nil {
					s.publicEvents.PublishChannelMessageReactionsUpdated(msg, ch.RoomName(), emoji, count, actor, action)
				}
			},
			OnReadCursorUpdated: func(channelID, identity, lastReadID string) {
				ch, err := s.channels.Get(channelID)
				if err != nil || s.messages == nil {
					return
				}
				cur, err := s.messages.GetReadCursor(identity, channelID)
				if err != nil {
					return
				}
				if cur.LastReadMessageID == "" {
					cur.LastReadMessageID = lastReadID
				}
				cur = s.enrichReadCursor(context.Background(), cur)
				s.publicEvents.PublishChannelReadCursorUpdated(cur, ch.RoomName())
			},
			OnDirectMessageCreated: func(msg message.Message) {
				s.publicEvents.PublishDirectMessageCreated(msg)
			},
			OnDirectMessageUpdated: func(msg message.Message) {
				s.publicEvents.PublishDirectMessageUpdated(msg)
			},
			OnDirectMessageDeleted: func(msg message.Message) {
				s.publicEvents.PublishDirectMessageDeleted(msg)
			},
			OnDirectReactionsUpdated: func(msg message.Message, emoji string, count int, actor, action string) {
				s.publicEvents.PublishDirectMessageReactionsUpdated(msg, emoji, count, actor, action)
			},
			SetChannelTyping: func(channelID, identity string, isTyping bool) (*time.Time, bool, error) {
				ch, err := s.channels.Get(channelID)
				if err != nil {
					return nil, false, err
				}
				exp, changed := s.typing.setChannelTyping(ch.ID, identity, isTyping, time.Now().UTC())
				if changed {
					rp := s.resolveReaderProfile(context.Background(), identity, nil)
					s.publicEvents.PublishChannelTypingUpdated(ch.ID, ch.RoomName(), identity, isTyping, exp, rp)
				}
				return exp, changed, nil
			},
			SetDirectTyping: func(senderIdentity, peerIdentity string, isTyping bool) (*time.Time, bool, error) {
				sender := strings.TrimSpace(senderIdentity)
				peer := strings.TrimSpace(peerIdentity)
				if sender == "" || peer == "" {
					return nil, false, message.ErrInvalidInput
				}
				if sender == peer {
					return nil, false, errors.New("cannot send typing indicator to yourself")
				}
				exp, changed := s.typing.setDirectTyping(sender, peer, isTyping, time.Now().UTC())
				if changed {
					rp := s.resolveReaderProfile(context.Background(), sender, nil)
					s.publicEvents.PublishDirectTypingUpdated(sender, peer, isTyping, exp, rp)
				}
				return exp, changed, nil
			},
			AuthMode:       string(cfg.EffectiveAuthMode()),
			AllowAnonymous: s.auth == nil || (!s.auth.RequiresSessionForToken() && !s.auth.HasInstancePassphrase()),
			WebhookDiag:    webhookDiagFn,
			StartedAt:      s.startedAt,
			AudioMixCapabilities: func() map[string]any {
				caps := s.serverAudioMixCapabilities()
				return map[string]any{
					"server_audio_mix":            caps.ServerAudioMix,
					"default_downlink_audio_mode": caps.DefaultDownlinkAudioMode,
					"mixer_healthy_workers":       s.mixerHealthyWorkers(),
				}
			},
		})
		mcpHTTP := s.mcpServer.HTTPHandler(cfg.MCPAuthToken)
		mux.Handle("POST "+mcpPath, mcpHTTP)
		mux.Handle("DELETE "+mcpPath, mcpHTTP)
	}

	if s.sharedAdminRoutes && cfg.AdminReady() {
		if s.admin == nil {
			svc, err := adminauth.NewService(adminauth.Options{
				BootstrapToken: cfg.AdminBootstrapToken,
				TrustedProxies: cfg.TrustedProxies,
				CookiePath:     adminauth.SharedCookiePath,
				CookieSecure:   cfg.AdminCookieSecure,
			})
			if err == nil {
				s.admin = svc
			} else {
				s.logger.Warn("admin routes disabled due to invalid admin auth configuration")
			}
		}
		s.registerAdminRoutes(mux)
		s.registerAdminPolicyRoutes(mux)
		s.registerAdminACLRoutes(mux)
		s.registerAdminRBACRoutes(mux)
		s.registerAdminUserRoutes(mux)
		s.registerAdminInviteRoutes(mux)
		if cfg.AdminMountPath != "" {
			s.mountAdminUI(mux, cfg.AdminMountPath)
		}
	}

	return s.loggingMiddleware(s.metricsMiddleware(s.recoveryMiddleware(rejectMalformedReactionEmojiMiddleware(mux))))
}

// rejectMalformedReactionEmojiMiddleware rejects empty, slash-containing (including %2F),
// backslash-containing, or malformed percent-encoded {emoji} path segments on reaction routes
// with HTTP 400 before http.ServeMux turns %2F into a generic 404.
func rejectMalformedReactionEmojiMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodPut || r.Method == http.MethodDelete {
			raw := r.URL.RawPath
			if raw == "" {
				raw = r.URL.Path
			}
			if idx := strings.LastIndex(raw, "/reactions/"); idx >= 0 &&
				(strings.HasPrefix(raw, "/api/v1/channels/") || strings.HasPrefix(raw, "/api/v1/direct-messages/")) {
				seg := raw[idx+len("/reactions/"):]
				if seg == "" || strings.Contains(seg, "/") {
					writeError(w, http.StatusBadRequest, "invalid_message", "emoji path segment must be a single non-empty emoji sequence")
					return
				}
				decoded, err := url.PathUnescape(seg)
				if err != nil || strings.ContainsAny(decoded, `/\`) {
					writeError(w, http.StatusBadRequest, "invalid_message", "emoji path segment contains invalid encoding or path separator")
					return
				}
			}
		}
		next.ServeHTTP(w, r)
	})
}

func (s *Server) resolvedAdminUIHandler() http.Handler {
	if s.adminUI != nil {
		return s.adminUI
	}
	h, err := adminui.NewHandler(adminui.Options{UIDir: s.cfg.AdminUIDir})
	if err != nil {
		s.logger.Warn("admin UI handler disabled due to invalid configuration", "error", err)
		return nil
	}
	return h
}

func (s *Server) mountAdminUI(mux *http.ServeMux, mountPath string) {
	ui := s.resolvedAdminUIHandler()
	if ui == nil {
		return
	}
	mount := strings.TrimRight(strings.TrimSpace(mountPath), "/")
	if mount == "" || mount == "/" {
		return
	}
	mux.HandleFunc("GET "+mount, func(w http.ResponseWriter, r *http.Request) {
		target := mount + "/"
		if r.URL.RawQuery != "" {
			target += "?" + r.URL.RawQuery
		}
		adminui.SetSecurityHeaders(w.Header())
		w.Header().Set("Cache-Control", adminui.CacheControlNoStore)
		http.Redirect(w, r, target, http.StatusTemporaryRedirect)
	})
	mux.Handle(mount+"/", http.StripPrefix(mount, ui))
}

// NewAdminHandler constructs a dedicated HTTP handler serving only /api/v1/admin/*
// routes (intended for MUMBO_ADMIN_LISTEN_ADDR). It returns nil when admin is not
// explicitly enabled with a non-empty bootstrap token.
func NewAdminHandler(cfg config.Config, svc *adminauth.Service, logger *slog.Logger) http.Handler {
	return NewAdminHandlerWithOptions(cfg, svc, logger)
}

type healthResponse struct {
	Status string `json:"status"`
}

type serverInfoResponse struct {
	Name                  string               `json:"name"`
	Version               string               `json:"version"`
	ProtocolVersion       string               `json:"protocol_version"`
	LiveKitURL            string               `json:"livekit_url"`
	RootChannelID         string               `json:"root_channel_id"`
	ChannelCount          int                  `json:"channel_count"`
	MCPEndpoint           string               `json:"mcp_endpoint,omitempty"`
	ServerLoopbackEnabled bool                 `json:"server_loopback_enabled"`
	AuthMode              string               `json:"auth_mode,omitempty"`
	AllowLocalAccounts    bool                 `json:"allow_local_accounts"`
	GuestDirectMessages   bool                 `json:"guest_direct_messages"`
	AdminAPIAvailable     bool                 `json:"admin_api_available"`
	RetentionPolicy       *retentionPolicyInfo `json:"retention_policy,omitempty"`
	Capabilities          *serverCapabilities  `json:"capabilities,omitempty"`
}

type publicStatusResponse struct {
	Status                string `json:"status"`
	Version               string `json:"version"`
	ChannelCount          int    `json:"channel_count"`
	ActiveUsers           *int   `json:"active_users,omitempty"`
	MaxUsers              *int   `json:"max_users,omitempty"`
	AllowAnonymous        bool   `json:"allow_anonymous"`
	ServerLoopbackEnabled bool   `json:"server_loopback_enabled"`
	ServerTime            string `json:"server_time"`
}

type channelListResponse struct {
	Channels []channelWithPermissions `json:"channels"`
}

type presenceResponse struct {
	Participants []presence.Participant `json:"participants"`
}

type createTokenRequest struct {
	Identity              string            `json:"identity"`
	DisplayName           string            `json:"display_name"`
	Metadata              string            `json:"metadata"`
	Password              string            `json:"password,omitempty"`
	Passphrase            string            `json:"passphrase,omitempty"`
	Attributes            map[string]string `json:"attributes,omitempty"`
	PreferredAudioMixMode string            `json:"preferred_audio_mix_mode,omitempty"`
}

type refreshTokenRequest struct {
	Identity              string            `json:"identity"`
	DisplayName           string            `json:"display_name,omitempty"`
	Metadata              string            `json:"metadata,omitempty"`
	Password              string            `json:"password,omitempty"`
	Passphrase            string            `json:"passphrase,omitempty"`
	Attributes            map[string]string `json:"attributes,omitempty"`
	PreviousToken         string            `json:"previous_token,omitempty"`
	PreferredAudioMixMode string            `json:"preferred_audio_mix_mode,omitempty"`
}

type joinTokenResponse struct {
	URL              string                      `json:"url"`
	Token            string                      `json:"token"`
	ChannelID        string                      `json:"channel_id"`
	RoomName         string                      `json:"room_name"`
	Identity         string                      `json:"identity"`
	DisplayName      string                      `json:"display_name"`
	AudioProfile     channel.AudioProfile        `json:"audio_profile,omitempty"`
	AudioPreset      *channel.AudioProfilePreset `json:"audio_preset,omitempty"`
	E2EEEnabled      bool                        `json:"e2ee_enabled"`
	E2EEMode         channel.E2EEMode            `json:"e2ee_mode"`
	VoiceNodeID      string                      `json:"voice_node_id,omitempty"`
	VoiceNodeRegion  string                      `json:"voice_node_region,omitempty"`
	StreamNodeID     string                      `json:"stream_node_id,omitempty"`
	StreamNodeRegion string                      `json:"stream_node_region,omitempty"`
	StreamSplit      bool                        `json:"stream_split"`
	LiveRoomName     string                      `json:"live_room_name,omitempty"`
	ExpiresAt        time.Time                   `json:"expires_at"`
	TokenTTLSeconds  int64                       `json:"token_ttl_seconds"`
	ServerTime       time.Time                   `json:"server_time"`
	AudioMix         *audioMixDescriptor         `json:"audio_mix,omitempty"`
}

type webhookAckResponse struct {
	Received bool `json:"received"`
}

type errorEnvelope struct {
	Error errorDetail `json:"error"`
}

type errorDetail struct {
	Code     string `json:"code"`
	Message  string `json:"message"`
	RoomName string `json:"room_name,omitempty"`
	Hint     string `json:"hint,omitempty"`
}

func (s *Server) handleHealth(w http.ResponseWriter, _ *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	writeJSON(w, http.StatusOK, healthResponse{Status: "ok"})
}

func (s *Server) handleServerInfo(w http.ResponseWriter, r *http.Request) {
	mcpEndpoint := ""
	if s.cfg.MCPEnabled {
		mcpEndpoint = s.cfg.MCPPath
		if strings.TrimSpace(mcpEndpoint) == "" {
			mcpEndpoint = config.DefaultMCPPath
		}
	}
	var retPolicy *retentionPolicyInfo
	if resolved, err := s.resolveEffectiveRetention(r.Context()); err == nil {
		retPolicy = &retentionPolicyInfo{
			MessageRetentionSeconds:    int64(resolved.msgTTL / time.Second),
			AttachmentRetentionSeconds: int64(resolved.attTTL / time.Second),
			MaxRetentionSeconds:        int64(resolved.maxTTL / time.Second),
		}
	}
	caps := s.serverAudioMixCapabilities()
	writeJSON(w, http.StatusOK, serverInfoResponse{
		Name:                  s.cfg.ServerName,
		Version:               s.cfg.ServerVersion,
		ProtocolVersion:       s.cfg.ProtocolVersion,
		LiveKitURL:            redactURLCredentials(s.cfg.LiveKitURL),
		RootChannelID:         channel.RootChannelID,
		ChannelCount:          s.channels.Count(),
		MCPEndpoint:           mcpEndpoint,
		ServerLoopbackEnabled: s.cfg.ServerLoopbackEnabled,
		AuthMode:              string(s.cfg.EffectiveAuthMode()),
		AllowLocalAccounts:    s.cfg.AuthAllowLocalAccounts,
		GuestDirectMessages:   s.cfg.GuestDirectMessages,
		AdminAPIAvailable:     s.sharedAdminRoutes && s.cfg.AdminReady() && s.admin != nil,
		RetentionPolicy:       retPolicy,
		Capabilities:          &caps,
	})
}

func (s *Server) handleStatus(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")

	status := "ok"
	channelCount := 0
	maxUsers := 0
	if s.channels == nil {
		status = "degraded"
	} else {
		list := s.channels.List()
		channelCount = len(list)
		if channelCount > 0 {
			unlimited := false
			totalMax := 0
			for _, ch := range list {
				if ch.MaxUsers <= 0 {
					unlimited = true
					break
				}
				totalMax += ch.MaxUsers
			}
			if !unlimited {
				maxUsers = totalMax
			}
		}
	}

	var activeUsers *int
	var maxUsersPtr *int
	if s.cfg.StatusExposeCounts {
		maxUsersPtr = &maxUsers
		if s.cfg.PublicStatsEnabled {
			_, _, activeParticipants := s.operationalCounts()
			activeUsers = &activeParticipants
		}
	}

	allowAnonymous := s.auth == nil || (!s.auth.RequiresSessionForToken() && !s.auth.HasInstancePassphrase())
	if s.policy != nil {
		state, err := s.policy.GetAllowlist(r.Context())
		if err != nil {
			status = "degraded"
		} else if state.Mode == policy.AllowlistModeEnforce {
			allowAnonymous = false
		}
	}

	writeJSON(w, http.StatusOK, publicStatusResponse{
		Status:                status,
		Version:               s.cfg.ServerVersion,
		ChannelCount:          channelCount,
		ActiveUsers:           activeUsers,
		MaxUsers:              maxUsersPtr,
		AllowAnonymous:        allowAnonymous,
		ServerLoopbackEnabled: s.cfg.ServerLoopbackEnabled,
		ServerTime:            time.Now().UTC().Format(time.RFC3339),
	})
}

func (s *Server) handleListChannels(w http.ResponseWriter, r *http.Request) {
	// Strictly derive unread counts only from a verified Bearer join JWT.
	authIdentity, hasAuth, ok := s.optionalJoinTokenIdentity(w, r)
	if !ok {
		return
	}
	list := s.channels.List()
	out := make([]channelWithPermissions, len(list))
	identity := callerIdentityFromPublicRequest(r)
	rbacSubj, _ := s.resolveRBACSubject(r.Context(), identity, nil, false)
	rolesMap, overridesMap, allACLs, loadErr := s.loadPermissionState(r.Context())
	if loadErr != nil {
		s.logger.Warn("failed to load RBAC/ACL state for list response", "error", loadErr)
	}
	for i, ch := range list {
		item := channelWithPermissions{Channel: ch}
		path, err := s.channels.Ancestors(ch.ID)
		if err != nil {
			path = []channel.Channel{ch}
		}
		perms := evaluateSubject(path, rolesMap, overridesMap, allACLs, rbacSubj, false)
		item.MyPermissions = &perms
		if hasAuth && s.messages != nil {
			if cur, err := s.messages.GetReadCursor(authIdentity, ch.ID); err == nil {
				unread := cur.UnreadCount
				item.UnreadCount = &unread
				item.LastReadMessageID = cur.LastReadMessageID
			}
		}
		out[i] = item
	}
	writeJSON(w, http.StatusOK, channelListResponse{Channels: out})
}

func (s *Server) handleGetChannel(w http.ResponseWriter, r *http.Request) {
	id := strings.TrimSpace(r.PathValue("id"))
	if id == "" {
		writeError(w, http.StatusBadRequest, "invalid_channel_id", "channel id is required")
		return
	}
	ch, err := s.channels.Get(id)
	if err != nil {
		if errors.Is(err, channel.ErrNotFound) {
			writeError(w, http.StatusNotFound, "channel_not_found", err.Error())
			return
		}
		s.logger.Error("lookup channel failed", "channel_id", id, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to look up channel")
		return
	}
	perms, permErr := s.evaluateChannelPermissions(r.Context(), ch.ID, acl.Subject{Identity: callerIdentityFromPublicRequest(r)})
	if permErr != nil {
		writeJSON(w, http.StatusOK, ch)
		return
	}
	writeJSON(w, http.StatusOK, channelWithPermissions{
		Channel:       ch,
		MyPermissions: &perms,
	})
}

func (s *Server) handleListPresence(w http.ResponseWriter, _ *http.Request) {
	participants := []presence.Participant{}
	if s.presence != nil {
		for _, p := range s.presence.ListParticipants() {
			if livekit.IsMixerIdentity(p.Identity) {
				continue
			}
			participants = append(participants, p)
		}
	}
	writeJSON(w, http.StatusOK, presenceResponse{Participants: participants})
}

func (s *Server) handleCreateChannel(w http.ResponseWriter, r *http.Request) {
	identity, ok := s.authenticateChannelManager(w, r)
	if !ok {
		return
	}

	var req channel.CreateRequest
	if err := decodeJSON(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if strings.TrimSpace(req.VoiceNodeID) != "" || strings.TrimSpace(req.StreamNodeID) != "" {
		writeError(w, http.StatusForbidden, "forbidden", "only admins may configure media node bindings")
		return
	}

	parentID := strings.TrimSpace(req.ParentID)
	if parentID == "" {
		parentID = channel.RootChannelID
	}
	if !s.requireChannelManagePermission(w, r, identity, parentID, "parent_not_found") {
		return
	}
	s.createChannel(w, r, req, "http")
}

// createChannel performs an already authorized channel creation.
func (s *Server) createChannel(w http.ResponseWriter, r *http.Request, req channel.CreateRequest, source string) {
	if !s.validateChannelNodeBindings(w, req.VoiceNodeID, req.StreamNodeID) {
		return
	}
	ch, err := s.channels.Create(req)
	if err != nil {
		switch {
		case errors.Is(err, channel.ErrInvalidInput):
			writeError(w, http.StatusBadRequest, "invalid_channel", err.Error())
		case errors.Is(err, channel.ErrParentNotFound):
			writeError(w, http.StatusNotFound, "parent_not_found", err.Error())
		case errors.Is(err, channel.ErrDuplicateName):
			writeError(w, http.StatusConflict, "duplicate_channel_name", err.Error())
		default:
			s.logger.Error("create channel failed", "error", err)
			writeError(w, http.StatusInternalServerError, "internal_error", "failed to create channel")
		}
		return
	}

	voiceRT, _, _, nodeErr := s.resolveChannelNodes(ch)
	if nodeErr == nil && voiceRT.Rooms != nil {
		ctx, cancel := context.WithTimeout(r.Context(), roomCallTimeout)
		defer cancel()
		if err := voiceRT.Rooms.EnsureRoom(ctx, ch.RoomName(), ch.MaxUsers); err != nil {
			s.logger.Warn("best-effort livekit room creation failed",
				"channel_id", ch.ID,
				"room_name", ch.RoomName(),
				"node_id", voiceRT.Node.ID,
				"error", err,
			)
		}
	}

	eventMeta := map[string]any{
		"channel_id":   ch.ID,
		"name":         ch.Name,
		"room_name":    ch.RoomName(),
		"temporary":    ch.Temporary,
		"has_password": ch.HasPassword,
		"e2ee_enabled": ch.E2EEEnabled,
		"e2ee_mode":    string(ch.E2EEMode),
		"source":       source,
	}
	if ch.VoiceNodeID != "" {
		eventMeta["voice_node_id"] = ch.VoiceNodeID
	}
	if ch.StreamNodeID != "" {
		eventMeta["stream_node_id"] = ch.StreamNodeID
	}
	s.eventLog.Record("channel_created", ch.ID, eventMeta)
	writeJSON(w, http.StatusCreated, ch)
}

func channelChangedFields(req channel.UpdateRequest) []string {
	changed := make([]string, 0, 13)
	if req.Name != nil {
		changed = append(changed, "name")
	}
	if req.Description != nil {
		changed = append(changed, "description")
	}
	if req.Position != nil {
		changed = append(changed, "position")
	}
	if req.MaxUsers != nil {
		changed = append(changed, "max_users")
	}
	if req.Temporary != nil {
		changed = append(changed, "temporary")
	}
	if req.Password != nil || (req.ClearPassword != nil && *req.ClearPassword) {
		changed = append(changed, "has_password")
	}
	if req.E2EEEnabled != nil {
		changed = append(changed, "e2ee_enabled")
	}
	if req.ParentID != nil {
		changed = append(changed, "parent_id")
	}
	if req.AudioProfile != nil {
		changed = append(changed, "audio_profile")
	}
	if req.AllowScreenShare != nil {
		changed = append(changed, "allow_screen_share")
	}
	if req.AllowVideo != nil {
		changed = append(changed, "allow_video")
	}
	if req.VoiceNodeID != nil {
		changed = append(changed, "voice_node_id")
	}
	if req.StreamNodeID != nil {
		changed = append(changed, "stream_node_id")
	}
	return changed
}

func (s *Server) handleUpdateChannel(w http.ResponseWriter, r *http.Request) {
	id := strings.TrimSpace(r.PathValue("id"))
	if id == "" {
		writeError(w, http.StatusBadRequest, "invalid_channel_id", "channel id is required")
		return
	}

	identity, ok := s.authenticateChannelManager(w, r)
	if !ok {
		return
	}
	if !s.requireChannelManagePermission(w, r, identity, id, "channel_not_found") {
		return
	}

	var req channel.UpdateRequest
	if err := decodeJSON(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}

	if req.ParentID != nil {
		if parentID := strings.TrimSpace(*req.ParentID); parentID != "" &&
			!s.requireChannelManagePermission(w, r, identity, parentID, "parent_not_found") {
			return
		}
	}
	if req.VoiceNodeID != nil || req.StreamNodeID != nil {
		writeError(w, http.StatusForbidden, "forbidden", "only admins may update media node bindings")
		return
	}

	updated, err := s.channels.Update(id, req)
	if err != nil {
		switch {
		case errors.Is(err, channel.ErrRootProtected):
			writeError(w, http.StatusBadRequest, "root_channel_protected", err.Error())
		case errors.Is(err, channel.ErrInvalidInput):
			writeError(w, http.StatusBadRequest, "invalid_channel", err.Error())
		case errors.Is(err, channel.ErrNotFound):
			writeError(w, http.StatusNotFound, "channel_not_found", err.Error())
		case errors.Is(err, channel.ErrParentNotFound):
			writeError(w, http.StatusNotFound, "parent_not_found", err.Error())
		case errors.Is(err, channel.ErrCycleDetected):
			writeError(w, http.StatusConflict, "channel_cycle", err.Error())
		case errors.Is(err, channel.ErrDuplicateName):
			writeError(w, http.StatusConflict, "duplicate_channel_name", err.Error())
		default:
			s.logger.Error("update channel failed", "channel_id", id, "error", err)
			writeError(w, http.StatusInternalServerError, "internal_error", "failed to update channel")
		}
		return
	}

	// Never log or record plaintext passwords or password hashes.
	s.eventLog.Record("channel_updated", updated.ID, map[string]any{
		"channel_id":     updated.ID,
		"room_name":      updated.RoomName(),
		"temporary":      updated.Temporary,
		"has_password":   updated.HasPassword,
		"e2ee_enabled":   updated.E2EEEnabled,
		"e2ee_mode":      string(updated.E2EEMode),
		"changed_fields": channelChangedFields(req),
		"source":         "http",
	})
	writeJSON(w, http.StatusOK, updated)
}

func (s *Server) handleDeleteChannel(w http.ResponseWriter, r *http.Request) {
	id := strings.TrimSpace(r.PathValue("id"))
	if id == "" {
		writeError(w, http.StatusBadRequest, "invalid_channel_id", "channel id is required")
		return
	}

	identity, ok := s.authenticateChannelManager(w, r)
	if !ok {
		return
	}
	if !s.requireChannelManagePermission(w, r, identity, id, "channel_not_found") {
		return
	}
	s.deleteChannel(w, r, id, "http")
}

// deleteChannel performs an already authorized channel deletion.
func (s *Server) deleteChannel(w http.ResponseWriter, r *http.Request, id, source string) {
	existing, lookupErr := s.channels.Get(id)
	if err := s.channels.Delete(id); err != nil {
		switch {
		case errors.Is(err, channel.ErrRootProtected):
			writeError(w, http.StatusBadRequest, "root_channel_protected", err.Error())
		case errors.Is(err, channel.ErrNotFound):
			writeError(w, http.StatusNotFound, "channel_not_found", err.Error())
		case errors.Is(err, channel.ErrHasChildren):
			writeError(w, http.StatusConflict, "channel_has_children", err.Error())
		default:
			s.logger.Error("delete channel failed", "channel_id", id, "error", err)
			writeError(w, http.StatusInternalServerError, "internal_error", "failed to delete channel")
		}
		return
	}

	if lookupErr == nil {
		if s.acl != nil {
			_ = s.acl.Delete(r.Context(), id)
		}
		if s.presence != nil {
			s.presence.RemoveRoom(existing.RoomName())
			s.presence.RemoveRoom(existing.LiveRoomName())
		}
		voiceRT, streamRT, streamSplit, nodeErr := s.resolveChannelNodes(existing)
		if nodeErr == nil {
			if voiceRT.Rooms != nil {
				ctx, cancel := context.WithTimeout(r.Context(), roomCallTimeout)
				defer cancel()
				if err := voiceRT.Rooms.DeleteRoom(ctx, existing.RoomName()); err != nil {
					s.logger.Warn("best-effort livekit room deletion failed",
						"channel_id", existing.ID,
						"room_name", existing.RoomName(),
						"node_id", voiceRT.Node.ID,
						"error", err,
					)
				}
			}
			if streamSplit && streamRT.Rooms != nil {
				liveCtx, liveCancel := context.WithTimeout(r.Context(), roomCallTimeout)
				defer liveCancel()
				if err := streamRT.Rooms.DeleteRoom(liveCtx, existing.LiveRoomName()); err != nil {
					s.logger.Warn("best-effort split live room deletion failed",
						"channel_id", existing.ID,
						"room_name", existing.LiveRoomName(),
						"node_id", streamRT.Node.ID,
						"error", err,
					)
				}
			}
		} else if s.rooms != nil {
			ctx, cancel := context.WithTimeout(r.Context(), roomCallTimeout)
			defer cancel()
			if err := s.rooms.DeleteRoom(ctx, existing.RoomName()); err != nil {
				s.logger.Warn("best-effort livekit room deletion failed",
					"channel_id", existing.ID,
					"room_name", existing.RoomName(),
					"error", err,
				)
			}
		}
	}

	s.eventLog.Record("channel_deleted", id, map[string]any{
		"channel_id": id,
		"source":     source,
	})
	w.WriteHeader(http.StatusNoContent)
}

func (s *Server) handleCreateToken(w http.ResponseWriter, r *http.Request) {
	id := strings.TrimSpace(r.PathValue("id"))
	ch, err := s.channels.Get(id)
	if err != nil {
		if errors.Is(err, channel.ErrNotFound) {
			writeError(w, http.StatusNotFound, "channel_not_found", err.Error())
			return
		}
		s.logger.Error("lookup channel failed", "channel_id", id, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to look up channel")
		return
	}

	var req createTokenRequest
	if err := decodeJSON(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	preferredMix, ok := parsePreferredAudioMixMode(w, req.PreferredAudioMixMode)
	if !ok {
		return
	}
	if rejectReservedMixerIdentity(w, req.Identity) {
		return
	}

	identity, displayName, userID, ok := s.resolveTokenIdentity(w, r, req.Identity, req.DisplayName, req.Passphrase)
	if !ok {
		return
	}
	if rejectReservedMixerIdentity(w, identity) {
		return
	}
	if err := livekit.ValidateMetadata(req.Metadata); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_metadata", err.Error())
		return
	}
	attrs, err := livekit.ValidateAttributes(req.Attributes)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_attributes", err.Error())
		return
	}

	if !s.enforceTokenAccessPolicy(w, r, ch.ID, identity) {
		return
	}

	var timing tokenStageTiming

	perms, ok := s.enforceChannelEnterACLTimed(w, r, ch.ID, identity, &timing)
	if !ok {
		return
	}

	if err := ch.VerifyPassword(req.Password); err != nil {
		timing.setHeader(w)
		if errors.Is(err, channel.ErrPasswordRequired) {
			writeError(w, http.StatusForbidden, "channel_password_required", "channel password is required")
			return
		}
		writeError(w, http.StatusForbidden, "invalid_channel_password", "invalid channel password")
		return
	}

	voiceRT, streamRT, streamSplit, err := s.resolveChannelNodes(ch)
	if err != nil {
		writeNodeRegistryError(w, err)
		return
	}

	if !s.resolveIdentityConflictWithRooms(w, r, ch, identity, voiceRT.Rooms, &timing) {
		return
	}

	if ch.MaxUsers > 0 && s.presence != nil {
		if !s.presence.HasParticipant(ch.RoomName(), identity) &&
			s.presence.RoomParticipantCount(ch.RoomName()) >= ch.MaxUsers {
			timing.setHeader(w)
			writeError(w, http.StatusConflict, "channel_full", "channel has reached max_users capacity")
			return
		}
	}

	res, ok := s.mintChannelJoinTokenWithMinter(w, ch, voiceRT.Minter, userID, identity, displayName, req.Metadata, attrs, perms, &timing)
	if !ok {
		return
	}

	s.metrics.RecordTokenMint(true)
	s.eventLog.Record("token_minted", ch.ID, map[string]any{
		"channel_id":     ch.ID,
		"room_name":      res.RoomName,
		"identity":       res.Identity,
		"voice_node_id":  voiceRT.Node.ID,
		"stream_node_id": streamRT.Node.ID,
		"stream_split":   streamSplit,
		"source":         "http",
	})
	timing.setHeader(w)
	resp := s.buildJoinTokenResponseForNodes(ch, res, voiceRT.Node, streamRT.Node, streamSplit)
	s.finalizeTokenAudioMix(&resp, ch, voiceRT.Node.ID, preferredMix)
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleRefreshToken(w http.ResponseWriter, r *http.Request) {
	id := strings.TrimSpace(r.PathValue("id"))
	ch, err := s.channels.Get(id)
	if err != nil {
		if errors.Is(err, channel.ErrNotFound) {
			writeError(w, http.StatusNotFound, "channel_not_found", err.Error())
			return
		}
		s.logger.Error("lookup channel failed", "channel_id", id, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to look up channel")
		return
	}

	var req refreshTokenRequest
	if err := decodeJSON(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	preferredMix, ok := parsePreferredAudioMixMode(w, req.PreferredAudioMixMode)
	if !ok {
		return
	}
	if rejectReservedMixerIdentity(w, req.Identity) {
		return
	}

	identity, displayName, userID, ok := s.resolveTokenIdentity(w, r, req.Identity, req.DisplayName, req.Passphrase)
	if !ok {
		return
	}
	if rejectReservedMixerIdentity(w, identity) {
		return
	}
	if err := livekit.ValidateMetadata(req.Metadata); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_metadata", err.Error())
		return
	}
	attrs, err := livekit.ValidateAttributes(req.Attributes)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_attributes", err.Error())
		return
	}

	voiceRT, streamRT, streamSplit, err := s.resolveChannelNodes(ch)
	if err != nil {
		writeNodeRegistryError(w, err)
		return
	}

	if strings.TrimSpace(req.PreviousToken) != "" {
		if voiceRT.PreviousVerifier != nil {
			if err := voiceRT.PreviousVerifier.VerifyPreviousJoinToken(req.PreviousToken, identity, ch.RoomName()); err != nil {
				writeError(w, http.StatusUnauthorized, "invalid_previous_token", "previous_token is invalid or does not match identity and channel")
				return
			}
		} else if verifier, ok := s.minter.(livekit.PreviousTokenVerifier); ok {
			if err := verifier.VerifyPreviousJoinToken(req.PreviousToken, identity, ch.RoomName()); err != nil {
				writeError(w, http.StatusUnauthorized, "invalid_previous_token", "previous_token is invalid or does not match identity and channel")
				return
			}
		}
	}

	if !s.enforceTokenAccessPolicy(w, r, ch.ID, identity) {
		return
	}

	var timing tokenStageTiming

	perms, ok := s.enforceChannelEnterACLTimed(w, r, ch.ID, identity, &timing)
	if !ok {
		return
	}

	if err := ch.VerifyPassword(req.Password); err != nil {
		timing.setHeader(w)
		if errors.Is(err, channel.ErrPasswordRequired) {
			writeError(w, http.StatusForbidden, "channel_password_required", "channel password is required")
			return
		}
		writeError(w, http.StatusForbidden, "invalid_channel_password", "invalid channel password")
		return
	}

	if ch.MaxUsers > 0 && s.presence != nil {
		if !s.presence.HasParticipant(ch.RoomName(), identity) &&
			s.presence.RoomParticipantCount(ch.RoomName()) >= ch.MaxUsers {
			timing.setHeader(w)
			writeError(w, http.StatusConflict, "channel_full", "channel has reached max_users capacity")
			return
		}
	}

	res, ok := s.mintChannelJoinTokenWithMinter(w, ch, voiceRT.Minter, userID, identity, displayName, req.Metadata, attrs, perms, &timing)
	if !ok {
		return
	}

	s.metrics.RecordTokenMint(true)
	s.eventLog.Record("token_refreshed", ch.ID, map[string]any{
		"channel_id":     ch.ID,
		"room_name":      res.RoomName,
		"identity":       res.Identity,
		"voice_node_id":  voiceRT.Node.ID,
		"stream_node_id": streamRT.Node.ID,
		"stream_split":   streamSplit,
		"source":         "http",
	})
	timing.setHeader(w)
	resp := s.buildJoinTokenResponseForNodes(ch, res, voiceRT.Node, streamRT.Node, streamSplit)
	s.finalizeTokenAudioMix(&resp, ch, voiceRT.Node.ID, preferredMix)
	writeJSON(w, http.StatusOK, resp)
}

type tokenStageTiming struct {
	acl      time.Duration
	conflict time.Duration
	mint     time.Duration
}

func (t *tokenStageTiming) setHeader(w http.ResponseWriter) {
	if t == nil {
		return
	}
	setTokenServerTimingHeader(w, t.acl, t.conflict, t.mint)
}

func setTokenServerTimingHeader(w http.ResponseWriter, aclDur, conflictDur, mintDur time.Duration) {
	toMS := func(d time.Duration) float64 {
		if d < 0 {
			return 0
		}
		return float64(d) / float64(time.Millisecond)
	}
	w.Header().Set("Server-Timing", fmt.Sprintf(
		"acl;dur=%.1f, conflict;dur=%.1f, mint;dur=%.1f",
		toMS(aclDur), toMS(conflictDur), toMS(mintDur),
	))
}

func (s *Server) enforceChannelEnterACL(w http.ResponseWriter, r *http.Request, channelID, identity string) (acl.EffectivePermissions, bool) {
	return s.enforceChannelEnterACLTimed(w, r, channelID, identity, nil)
}

func (s *Server) enforceChannelEnterACLTimed(w http.ResponseWriter, r *http.Request, channelID, identity string, timing *tokenStageTiming) (acl.EffectivePermissions, bool) {
	start := time.Now()
	finish := func() {
		if timing != nil {
			timing.acl = time.Since(start)
		}
	}
	if _, deactivated := s.resolveRBACSubject(r.Context(), identity, nil, false); deactivated {
		if s.eventLog != nil {
			s.eventLog.Record("token_denied", channelID, map[string]any{
				"channel_id": channelID,
				"identity":   identity,
				"code":       "user_deactivated",
			})
		}
		finish()
		timing.setHeader(w)
		writeError(w, http.StatusForbidden, "user_deactivated", "user account is deactivated")
		return acl.EffectivePermissions{}, false
	}
	perms, err := s.evaluateChannelPermissions(r.Context(), channelID, acl.Subject{Identity: identity})
	if err != nil {
		s.logger.Error("channel ACL evaluation failed", "channel_id", channelID, "error", err)
		finish()
		timing.setHeader(w)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to evaluate channel ACL")
		return acl.EffectivePermissions{}, false
	}
	if !perms.Enter {
		if s.eventLog != nil {
			s.eventLog.Record("token_denied", channelID, map[string]any{
				"channel_id": channelID,
				"identity":   identity,
				"code":       "permission_denied",
			})
		}
		finish()
		timing.setHeader(w)
		writeError(w, http.StatusForbidden, "permission_denied", "channel enter permission denied by ACL")
		return acl.EffectivePermissions{}, false
	}
	finish()
	return perms, true
}

func (s *Server) mintChannelJoinTokenWithMinter(
	w http.ResponseWriter,
	ch channel.Channel,
	minter livekit.TokenMinter,
	userID, identity, displayName, metadata string,
	attrs map[string]string,
	perms acl.EffectivePermissions,
	timing *tokenStageTiming,
) (livekit.TokenResult, bool) {
	start := time.Now()
	finish := func() {
		if timing != nil {
			timing.mint = time.Since(start)
		}
	}
	if minter == nil {
		s.metrics.RecordTokenMint(false)
		finish()
		timing.setHeader(w)
		writeError(w, http.StatusServiceUnavailable, "token_mint_failed", "token minter is not configured")
		return livekit.TokenResult{}, false
	}
	canPublishSources := perms.PublishSources()
	canPublishVal := perms.CanPublish()
	canPublishDataVal := perms.CanPublishData()
	var canSubscribe *bool
	if s.presence != nil {
		if mod, ok := s.presence.GetModerationState(ch.RoomName(), identity); ok {
			if mod.Deafened {
				sub := false
				canPublishVal = false
				canSubscribe = &sub
			} else if mod.Muted {
				canPublishVal = false
			}
		}
	}

	res, err := minter.MintJoinToken(livekit.TokenRequest{
		UserID:            userID,
		Identity:          identity,
		DisplayName:       displayName,
		RoomName:          ch.RoomName(),
		Metadata:          metadata,
		Attributes:        attrs,
		CanPublish:        &canPublishVal,
		CanSubscribe:      canSubscribe,
		CanPublishData:    &canPublishDataVal,
		CanPublishSources: canPublishSources,
	})
	if err != nil {
		s.metrics.RecordTokenMint(false)
		finish()
		timing.setHeader(w)
		switch {
		case errors.Is(err, livekit.ErrInvalidMetadata):
			writeError(w, http.StatusBadRequest, "invalid_metadata", err.Error())
		case errors.Is(err, livekit.ErrInvalidAttributes):
			writeError(w, http.StatusBadRequest, "invalid_attributes", err.Error())
		default:
			s.logger.Error("mint livekit token failed", "channel_id", ch.ID, "error", err)
			writeError(w, http.StatusInternalServerError, "token_mint_failed", "failed to issue join token")
		}
		return livekit.TokenResult{}, false
	}
	finish()
	return res, true
}

func (s *Server) buildJoinTokenResponse(ch channel.Channel, res livekit.TokenResult) joinTokenResponse {
	defaultNode := nodes.MediaNode{ID: nodes.DefaultNodeID, WSURL: s.cfg.LiveKitURL}
	return s.buildJoinTokenResponseForNodes(ch, res, defaultNode, defaultNode, false)
}

func (s *Server) buildJoinTokenResponseForNodes(
	ch channel.Channel,
	res livekit.TokenResult,
	voiceNode, streamNode nodes.MediaNode,
	streamSplit bool,
) joinTokenResponse {
	serverTime := res.IssuedAt.UTC()
	if serverTime.IsZero() {
		serverTime = time.Now().UTC()
	}
	ttlSeconds := res.TTLSeconds
	if ttlSeconds <= 0 {
		if !res.ExpiresAt.IsZero() {
			if delta := int64(res.ExpiresAt.UTC().Sub(serverTime).Round(time.Second) / time.Second); delta > 0 {
				ttlSeconds = delta
			}
		}
		if ttlSeconds <= 0 && s.cfg.TokenTTL > 0 {
			ttlSeconds = int64(s.cfg.TokenTTL / time.Second)
		}
	}
	audioProfile := channel.EffectiveAudioProfile(ch.AudioProfile)
	audioPreset := audioProfile.Preset()
	wsURL := strings.TrimSpace(voiceNode.WSURL)
	if wsURL == "" {
		wsURL = s.cfg.LiveKitURL
	}
	liveRoom := ""
	if streamSplit {
		liveRoom = ch.LiveRoomName()
	}
	return joinTokenResponse{
		URL:              wsURL,
		Token:            res.Token,
		ChannelID:        ch.ID,
		RoomName:         res.RoomName,
		Identity:         res.Identity,
		DisplayName:      res.DisplayName,
		AudioProfile:     audioProfile,
		AudioPreset:      &audioPreset,
		E2EEEnabled:      ch.E2EEEnabled,
		E2EEMode:         ch.E2EEMode,
		VoiceNodeID:      voiceNode.ID,
		VoiceNodeRegion:  voiceNode.Region,
		StreamNodeID:     streamNode.ID,
		StreamNodeRegion: streamNode.Region,
		StreamSplit:      streamSplit,
		LiveRoomName:     liveRoom,
		ExpiresAt:        res.ExpiresAt,
		TokenTTLSeconds:  ttlSeconds,
		ServerTime:       serverTime,
		AudioMix:         s.buildAudioMixDescriptor(ch, voiceNode.ID, res.Identity, ""),
	}
}

func (s *Server) isIdentityActiveInRoomWith(ctx context.Context, rooms livekit.RoomManager, roomName, identity string) bool {
	if s.presence != nil {
		if !s.presence.HasParticipant(roomName, identity) {
			return false
		}
		// Cross-check LiveKit when a ParticipantInspector is available so stale
		// ghost entries in local presence do not falsely trigger conflicts.
		if inspector, ok := rooms.(livekit.ParticipantInspector); ok {
			probeCtx, cancel := context.WithTimeout(ctx, s.effectiveConflictProbeTimeout())
			defer cancel()
			_, err := inspector.GetParticipant(probeCtx, roomName, identity)
			if err != nil {
				if errors.Is(err, livekit.ErrParticipantNotFound) || livekit.IsUncreatedRoomError(err) {
					s.presence.RemoveParticipant(roomName, identity)
					return false
				}
				s.logger.Warn("livekit participant conflict probe failed; falling back to presence tracker",
					"room_name", roomName,
					"identity", identity,
					"error", err,
				)
			}
		}
		return true
	}

	if inspector, ok := rooms.(livekit.ParticipantInspector); ok {
		probeCtx, cancel := context.WithTimeout(ctx, s.effectiveConflictProbeTimeout())
		defer cancel()
		_, err := inspector.GetParticipant(probeCtx, roomName, identity)
		return err == nil
	}
	return false
}

func (s *Server) resolveIdentityConflictWithRooms(w http.ResponseWriter, r *http.Request, ch channel.Channel, identity string, rooms livekit.RoomManager, timing *tokenStageTiming) bool {
	start := time.Now()
	finish := func() {
		if timing != nil {
			timing.conflict = time.Since(start)
		}
	}
	policyMode := s.cfg.EffectiveIdentityConflictPolicy()
	if policyMode == config.IdentityConflictPolicyAllowSFUDefault {
		finish()
		return true
	}

	roomName := ch.RoomName()
	if !s.isIdentityActiveInRoomWith(r.Context(), rooms, roomName, identity) {
		finish()
		return true
	}

	switch policyMode {
	case config.IdentityConflictPolicyReject:
		s.logger.Info("duplicate identity rejected",
			"channel_id", ch.ID,
			"room_name", roomName,
			"identity", identity,
			"policy", policyMode,
		)
		s.eventLog.Record("identity_conflict_rejected", ch.ID, map[string]any{
			"channel_id": ch.ID,
			"room_name":  roomName,
			"identity":   identity,
			"policy":     policyMode,
			"source":     "http",
		})
		finish()
		timing.setHeader(w)
		writeErrorDetail(w, http.StatusConflict, errorDetail{
			Code:     "identity_in_use",
			Message:  "identity is already active in this channel",
			RoomName: roomName,
			Hint:     "disconnect the existing session or call POST /api/v1/channels/{id}/token/refresh to renew your active session",
		})
		return false

	case config.IdentityConflictPolicyTakeover:
		if rooms != nil {
			kickCtx, cancel := context.WithTimeout(r.Context(), roomCallTimeout)
			defer cancel()

			var kickErr error
			if s.cfg.LiveKitTokenRevocationEnabled {
				if revoker, ok := rooms.(livekit.TokenRevoker); ok {
					kickErr = revoker.RevokeParticipantTokens(kickCtx, livekit.TokenRevocationRequest{
						RoomName:     roomName,
						Identity:     identity,
						RevokeBefore: time.Now().UTC().Add(-time.Second),
					})
				} else {
					kickErr = rooms.RemoveParticipant(kickCtx, roomName, identity)
				}
			} else {
				kickErr = rooms.RemoveParticipant(kickCtx, roomName, identity)
			}
			if kickErr != nil && !errors.Is(kickErr, livekit.ErrParticipantNotFound) && !livekit.IsUncreatedRoomError(kickErr) {
				s.logger.Error("identity takeover failed to remove existing participant",
					"channel_id", ch.ID,
					"room_name", roomName,
					"identity", identity,
					"reason", "identity_takeover",
					"error", kickErr,
				)
				finish()
				timing.setHeader(w)
				writeError(w, http.StatusBadGateway, "takeover_failed", "failed to disconnect existing session for takeover")
				return false
			}
		}
		if s.presence != nil {
			s.presence.RemoveParticipant(roomName, identity)
		}
		s.logger.Info("duplicate identity takeover executed",
			"channel_id", ch.ID,
			"room_name", roomName,
			"identity", identity,
			"policy", policyMode,
			"reason", "identity_takeover",
		)
		s.eventLog.Record("identity_conflict_takeover", ch.ID, map[string]any{
			"channel_id": ch.ID,
			"room_name":  roomName,
			"identity":   identity,
			"policy":     policyMode,
			"reason":     "identity_takeover",
			"source":     "http",
		})
		finish()
		return true

	default:
		finish()
		return true
	}
}

func (s *Server) handleLiveKitWebhook(w http.ResponseWriter, r *http.Request) {
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxJSONBodyBytes))
	if err != nil {
		s.webhookDiag.recordRejectedBody("failed to read webhook payload")
		writeError(w, http.StatusBadRequest, "invalid_body", "failed to read webhook payload")
		return
	}

	nodeID := ""
	authHeader := r.Header.Get("Authorization")
	if s.nodes != nil {
		nodeID, err = s.nodes.VerifyWebhook(authHeader, body)
		if err != nil {
			s.metrics.RecordWebhookEvent("", false)
			s.webhookDiag.recordRejectedSignature("webhook signature verification failed")
			writeError(w, http.StatusUnauthorized, "invalid_webhook_signature", "webhook signature verification failed")
			return
		}
	} else {
		if s.webhooks == nil {
			s.metrics.RecordWebhookEvent("", false)
			s.webhookDiag.recordRejectedSignature("webhook verifier is not configured")
			writeError(w, http.StatusUnauthorized, "invalid_webhook_signature", "webhook signature verification failed")
			return
		}
		if err := s.webhooks.Verify(authHeader, body); err != nil {
			s.metrics.RecordWebhookEvent("", false)
			s.webhookDiag.recordRejectedSignature("webhook signature verification failed")
			writeError(w, http.StatusUnauthorized, "invalid_webhook_signature", "webhook signature verification failed")
			return
		}
		nodeID = nodes.DefaultNodeID
	}

	if len(strings.TrimSpace(string(body))) == 0 {
		s.webhookDiag.recordRejectedBody("empty webhook payload")
		writeError(w, http.StatusBadRequest, "invalid_body", "webhook payload must be valid JSON")
		return
	}
	event, err := presence.ParseWebhookEvent(body)
	if err != nil {
		s.webhookDiag.recordRejectedBody("invalid webhook JSON payload")
		writeError(w, http.StatusBadRequest, "invalid_body", "webhook payload must be valid JSON")
		return
	}

	// Private loopback rooms are never tracked, logged, or exposed in presence/event buffers.
	if livekit.IsLoopbackRoom(event.Room.Name) {
		s.metrics.RecordWebhookEvent(event.Event, true)
		s.webhookDiag.recordVerified(event.Event)
		writeJSON(w, http.StatusOK, webhookAckResponse{Received: true})
		return
	}

	var isChannelRoom, isLiveRoom bool
	if s.channels != nil {
		if _, resolvedLive, ok := s.channels.ResolveRoom(event.Room.Name); ok {
			isChannelRoom = true
			isLiveRoom = resolvedLive
		}
	}
	if !isChannelRoom {
		_, isLiveRoom, isChannelRoom = channel.ParseChannelRoomName(event.Room.Name)
	}
	evName := strings.TrimSpace(event.Event)
	// Avoid double-counting split live-room viewers or creating phantom live rooms
	// in voice presence / max_users. Screen-share track events, WHIP/ingress/egress,
	// room_finished, and participant_left still flow through so live stream state
	// and SSE remain accurate.
	// The hidden server mixer (ADR-0009) never counts toward voice presence,
	// max_users, temp-channel liveness, or SSE join/leave events.
	skipVoicePresence := livekit.IsMixerIdentity(event.Participant.Identity)
	if isChannelRoom && isLiveRoom {
		switch evName {
		case "participant_joined", "room_started":
			skipVoicePresence = true
		case "track_published":
			src := strings.ToUpper(strings.TrimSpace(event.Track.Source))
			typ := strings.ToUpper(strings.TrimSpace(event.Track.Type))
			isScreenShare := strings.Contains(src, "SCREEN_SHARE") || (typ == "VIDEO" && src == "")
			if !isScreenShare {
				skipVoicePresence = true
			}
		}
	}
	if !skipVoicePresence {
		if s.presence != nil {
			s.presence.HandleWebhookEvent(event, s.resolveChannelID)
		} else {
			s.mcpPresence.ApplyWebhook(event.Event, event.Room.Name, event.Participant.Identity, event.Participant.Name)
		}
	}
	evData := webhookEventData(event)
	if nodeID != "" {
		evData["node_id"] = nodeID
	}
	s.metrics.RecordWebhookEvent(event.Event, true)
	s.webhookDiag.recordVerified(event.Event)
	s.eventLog.Record("webhook_received", event.Event, evData)
	s.logger.Info("accepted livekit webhook", "event", event.Event, "room_name", event.Room.Name, "node_id", nodeID)
	writeJSON(w, http.StatusOK, webhookAckResponse{Received: true})
}

func (s *Server) resolveChannelID(roomName string) string {
	if ch, ok := s.channels.GetByRoomName(roomName); ok {
		return ch.ID
	}
	return ""
}

func decodeJSON(w http.ResponseWriter, r *http.Request, dst any) error {
	return decodeJSONLimit(w, r, dst, maxJSONBodyBytes)
}

func decodeJSONLimit(w http.ResponseWriter, r *http.Request, dst any, maxBytes int64) error {
	r.Body = http.MaxBytesReader(w, r.Body, maxBytes)
	dec := json.NewDecoder(r.Body)
	dec.DisallowUnknownFields()
	if err := dec.Decode(dst); err != nil {
		return err
	}
	if err := dec.Decode(&struct{}{}); !errors.Is(err, io.EOF) {
		return errors.New("request body must contain a single JSON object")
	}
	return nil
}

func writeJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(payload)
}

func writeError(w http.ResponseWriter, status int, code, message string) {
	writeErrorDetail(w, status, errorDetail{
		Code:    code,
		Message: message,
	})
}

func writeErrorDetail(w http.ResponseWriter, status int, detail errorDetail) {
	writeJSON(w, status, errorEnvelope{
		Error: detail,
	})
}

type statusRecorder struct {
	http.ResponseWriter
	status      int
	wroteHeader bool
}

func (r *statusRecorder) WriteHeader(code int) {
	if !r.wroteHeader && (code >= 200 || code == http.StatusSwitchingProtocols) {
		r.status = code
		r.wroteHeader = true
	}
	r.ResponseWriter.WriteHeader(code)
}

func (r *statusRecorder) Write(b []byte) (int, error) {
	if !r.wroteHeader {
		r.status = http.StatusOK
		r.wroteHeader = true
	}
	return r.ResponseWriter.Write(b)
}

func (r *statusRecorder) Unwrap() http.ResponseWriter {
	return r.ResponseWriter
}

func (r *statusRecorder) Flush() {
	if f, ok := r.ResponseWriter.(http.Flusher); ok {
		if !r.wroteHeader {
			r.status = http.StatusOK
			r.wroteHeader = true
		}
		f.Flush()
	}
}

func (s *Server) recoveryMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		rec := &statusRecorder{ResponseWriter: w, status: http.StatusOK}
		defer func() {
			if recVal := recover(); recVal != nil {
				if recVal == http.ErrAbortHandler {
					panic(recVal)
				}
				observability.LogRecoveredPanic(
					s.logger,
					s.metrics,
					"http",
					recVal,
					slog.String("method", normalizeLogHTTPMethod(r.Method)),
					slog.String("route", panicRouteLabel(r)),
				)
				if !rec.wroteHeader {
					writeError(rec, http.StatusInternalServerError, "internal_error", "internal server error")
				}
			}
		}()
		next.ServeHTTP(rec, r)
	})
}

func normalizeLogHTTPMethod(method string) string {
	switch strings.ToUpper(strings.TrimSpace(method)) {
	case http.MethodGet, http.MethodHead, http.MethodPost, http.MethodPut,
		http.MethodPatch, http.MethodDelete, http.MethodOptions:
		return strings.ToUpper(strings.TrimSpace(method))
	default:
		return "OTHER"
	}
}

func panicRouteLabel(r *http.Request) string {
	if r == nil {
		return "/[unmatched]"
	}
	if r.Pattern != "" {
		if _, route, ok := strings.Cut(r.Pattern, " "); ok && route != "" {
			return route
		}
		return r.Pattern
	}
	if r.URL != nil && strings.Contains(r.URL.Path, livekit.LoopbackRoomPrefix) {
		return "/[loopback-redacted]"
	}
	return "/[unmatched]"
}

func (s *Server) metricsMiddleware(next http.Handler) http.Handler {
	if s.metrics == nil {
		return next
	}
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		rec := &statusRecorder{ResponseWriter: w, status: http.StatusOK}
		next.ServeHTTP(rec, r)
		s.metrics.ObserveHTTP(r.Method, r.Pattern, rec.status, time.Since(start))
	})
}

func (s *Server) loggingMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		rec := &statusRecorder{ResponseWriter: w, status: http.StatusOK}
		next.ServeHTTP(rec, r)
		path := r.URL.Path
		if strings.Contains(path, livekit.LoopbackRoomPrefix) {
			if r.Pattern != "" {
				_, path, _ = strings.Cut(r.Pattern, " ")
				if path == "" {
					path = r.Pattern
				}
			} else {
				path = "/[loopback-redacted]"
			}
		}
		s.logger.Info("http request",
			"method", r.Method,
			"path", path,
			"status", rec.status,
			"duration_ms", time.Since(start).Milliseconds(),
		)
	})
}
