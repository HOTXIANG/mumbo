package api

import (
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/HOTXIANG/mumbo/server/internal/channel"
	"github.com/HOTXIANG/mumbo/server/internal/config"
	"github.com/HOTXIANG/mumbo/server/internal/events"
	"github.com/HOTXIANG/mumbo/server/internal/livekit"
	"github.com/HOTXIANG/mumbo/server/internal/mcp"
)

const (
	maxJSONBodyBytes  = 1 << 20 // 1 MiB
	maxIdentityLength = 128
	maxDisplayNameLen = 128
	maxMetadataLength = 2048
)

// Server wires HTTP routes for the Mumbo control plane API.
type Server struct {
	cfg       config.Config
	channels  *channel.Store
	minter    livekit.TokenMinter
	webhooks  livekit.WebhookVerifier
	eventLog  *events.Log
	presence  *events.PresenceStore
	mcpServer *mcp.Server
	logger    *slog.Logger
}

// NewHandler constructs the configured HTTP handler for mumbo-server with default
// in-memory diagnostic event log and presence store instances.
func NewHandler(
	cfg config.Config,
	channels *channel.Store,
	minter livekit.TokenMinter,
	webhooks livekit.WebhookVerifier,
	logger *slog.Logger,
) http.Handler {
	return NewHandlerWithDeps(cfg, channels, minter, webhooks, events.NewLog(events.DefaultLogCapacity), events.NewPresenceStore(), logger)
}

// NewHandlerWithDeps constructs the configured HTTP handler with explicit shared
// diagnostic event log and presence store dependencies.
func NewHandlerWithDeps(
	cfg config.Config,
	channels *channel.Store,
	minter livekit.TokenMinter,
	webhooks livekit.WebhookVerifier,
	eventLog *events.Log,
	presence *events.PresenceStore,
	logger *slog.Logger,
) http.Handler {
	if logger == nil {
		logger = slog.New(slog.NewTextHandler(io.Discard, nil))
	}
	if eventLog == nil {
		eventLog = events.NewLog(events.DefaultLogCapacity)
	}
	if presence == nil {
		presence = events.NewPresenceStore()
	}

	s := &Server{
		cfg:      cfg,
		channels: channels,
		minter:   minter,
		webhooks: webhooks,
		eventLog: eventLog,
		presence: presence,
		logger:   logger,
	}

	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", s.handleHealth)
	mux.HandleFunc("GET /api/v1/server", s.handleServerInfo)
	mux.HandleFunc("GET /api/v1/channels", s.handleListChannels)
	mux.HandleFunc("POST /api/v1/channels", s.handleCreateChannel)
	mux.HandleFunc("DELETE /api/v1/channels/{id}", s.handleDeleteChannel)
	mux.HandleFunc("POST /api/v1/channels/{id}/token", s.handleCreateToken)
	mux.HandleFunc("POST /api/v1/webhooks/livekit", s.handleLiveKitWebhook)

	if cfg.MCPEnabled {
		mcpPath := strings.TrimSpace(cfg.MCPPath)
		if mcpPath == "" {
			mcpPath = config.DefaultMCPPath
		}
		s.mcpServer = mcp.NewMumboServer(cfg, channels, minter, eventLog, presence)
		mcpHTTP := s.mcpServer.HTTPHandler(cfg.MCPAuthToken)
		mux.Handle("POST "+mcpPath, mcpHTTP)
		mux.Handle("DELETE "+mcpPath, mcpHTTP)
	}

	return s.loggingMiddleware(mux)
}

type healthResponse struct {
	Status string `json:"status"`
}

type serverInfoResponse struct {
	Name            string `json:"name"`
	Version         string `json:"version"`
	ProtocolVersion string `json:"protocol_version"`
	LiveKitURL      string `json:"livekit_url"`
	RootChannelID   string `json:"root_channel_id"`
	ChannelCount    int    `json:"channel_count"`
	MCPEndpoint     string `json:"mcp_endpoint,omitempty"`
}

type channelListResponse struct {
	Channels []channel.Channel `json:"channels"`
}

type createTokenRequest struct {
	Identity    string `json:"identity"`
	DisplayName string `json:"display_name"`
	Metadata    string `json:"metadata"`
}

type joinTokenResponse struct {
	URL         string    `json:"url"`
	Token       string    `json:"token"`
	ChannelID   string    `json:"channel_id"`
	RoomName    string    `json:"room_name"`
	Identity    string    `json:"identity"`
	DisplayName string    `json:"display_name"`
	ExpiresAt   time.Time `json:"expires_at"`
}

type webhookAckResponse struct {
	Received bool `json:"received"`
}

type errorEnvelope struct {
	Error errorDetail `json:"error"`
}

type errorDetail struct {
	Code    string `json:"code"`
	Message string `json:"message"`
}

func (s *Server) handleHealth(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, healthResponse{Status: "ok"})
}

func (s *Server) handleServerInfo(w http.ResponseWriter, _ *http.Request) {
	mcpEndpoint := ""
	if s.cfg.MCPEnabled {
		mcpEndpoint = s.cfg.MCPPath
		if strings.TrimSpace(mcpEndpoint) == "" {
			mcpEndpoint = config.DefaultMCPPath
		}
	}
	writeJSON(w, http.StatusOK, serverInfoResponse{
		Name:            s.cfg.ServerName,
		Version:         s.cfg.ServerVersion,
		ProtocolVersion: s.cfg.ProtocolVersion,
		LiveKitURL:      s.cfg.LiveKitURL,
		RootChannelID:   channel.RootChannelID,
		ChannelCount:    s.channels.Count(),
		MCPEndpoint:     mcpEndpoint,
	})
}

func (s *Server) handleListChannels(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, channelListResponse{Channels: s.channels.List()})
}

func (s *Server) handleCreateChannel(w http.ResponseWriter, r *http.Request) {
	var req channel.CreateRequest
	if err := decodeJSON(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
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

	s.eventLog.Record("channel_created", ch.ID, map[string]any{
		"channel_id": ch.ID,
		"name":       ch.Name,
		"room_name":  ch.RoomName(),
		"source":     "http",
	})
	writeJSON(w, http.StatusCreated, ch)
}

func (s *Server) handleDeleteChannel(w http.ResponseWriter, r *http.Request) {
	id := strings.TrimSpace(r.PathValue("id"))
	if id == "" {
		writeError(w, http.StatusBadRequest, "invalid_channel_id", "channel id is required")
		return
	}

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

	s.eventLog.Record("channel_deleted", id, map[string]any{
		"channel_id": id,
		"source":     "http",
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

	identity := strings.TrimSpace(req.Identity)
	if identity == "" {
		writeError(w, http.StatusBadRequest, "invalid_identity", "identity is required")
		return
	}
	if utf8.RuneCountInString(identity) > maxIdentityLength {
		writeError(w, http.StatusBadRequest, "invalid_identity", "identity exceeds maximum length")
		return
	}
	displayName := strings.TrimSpace(req.DisplayName)
	if utf8.RuneCountInString(displayName) > maxDisplayNameLen {
		writeError(w, http.StatusBadRequest, "invalid_display_name", "display_name exceeds maximum length")
		return
	}
	if utf8.RuneCountInString(req.Metadata) > maxMetadataLength {
		writeError(w, http.StatusBadRequest, "invalid_metadata", "metadata exceeds maximum length")
		return
	}

	res, err := s.minter.MintJoinToken(livekit.TokenRequest{
		Identity:    identity,
		DisplayName: displayName,
		RoomName:    ch.RoomName(),
		Metadata:    req.Metadata,
	})
	if err != nil {
		s.logger.Error("mint livekit token failed", "channel_id", ch.ID, "error", err)
		writeError(w, http.StatusInternalServerError, "token_mint_failed", "failed to issue join token")
		return
	}

	s.eventLog.Record("token_minted", ch.ID, map[string]any{
		"channel_id": ch.ID,
		"room_name":  res.RoomName,
		"identity":   res.Identity,
		"source":     "http",
	})
	writeJSON(w, http.StatusOK, joinTokenResponse{
		URL:         s.cfg.LiveKitURL,
		Token:       res.Token,
		ChannelID:   ch.ID,
		RoomName:    res.RoomName,
		Identity:    res.Identity,
		DisplayName: res.DisplayName,
		ExpiresAt:   res.ExpiresAt,
	})
}

func (s *Server) handleLiveKitWebhook(w http.ResponseWriter, r *http.Request) {
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxJSONBodyBytes))
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_body", "failed to read webhook payload")
		return
	}

	if err := s.webhooks.Verify(r.Header.Get("Authorization"), body); err != nil {
		writeError(w, http.StatusUnauthorized, "invalid_webhook_signature", "webhook signature verification failed")
		return
	}

	var event struct {
		Event string `json:"event"`
		Room  struct {
			Name string `json:"name"`
		} `json:"room"`
		Participant struct {
			Identity string `json:"identity"`
			Name     string `json:"name"`
		} `json:"participant"`
	}
	if len(strings.TrimSpace(string(body))) == 0 || json.Unmarshal(body, &event) != nil {
		writeError(w, http.StatusBadRequest, "invalid_body", "webhook payload must be valid JSON")
		return
	}

	s.presence.ApplyWebhook(event.Event, event.Room.Name, event.Participant.Identity, event.Participant.Name)
	s.eventLog.Record("webhook_received", event.Event, map[string]any{
		"event":                event.Event,
		"room_name":            event.Room.Name,
		"participant_identity": event.Participant.Identity,
	})
	s.logger.Info("accepted livekit webhook", "event", event.Event, "room", event.Room.Name)
	writeJSON(w, http.StatusOK, webhookAckResponse{Received: true})
}

func decodeJSON(w http.ResponseWriter, r *http.Request, dst any) error {
	r.Body = http.MaxBytesReader(w, r.Body, maxJSONBodyBytes)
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
	writeJSON(w, status, errorEnvelope{
		Error: errorDetail{
			Code:    code,
			Message: message,
		},
	})
}

type statusRecorder struct {
	http.ResponseWriter
	status int
}

func (r *statusRecorder) WriteHeader(code int) {
	r.status = code
	r.ResponseWriter.WriteHeader(code)
}

func (s *Server) loggingMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		rec := &statusRecorder{ResponseWriter: w, status: http.StatusOK}
		next.ServeHTTP(rec, r)
		s.logger.Info("http request",
			"method", r.Method,
			"path", r.URL.Path,
			"status", rec.status,
			"duration_ms", time.Since(start).Milliseconds(),
		)
	})
}
