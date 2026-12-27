package api

import (
	"context"
	"errors"
	"maps"
	"net/http"
	"slices"
	"strings"
	"unicode/utf8"

	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
)

// WithAgentDispatcher wires a LiveKit AgentDispatcher for admin agent dispatch routes
// and MCP agent tools.
func WithAgentDispatcher(ad livekit.AgentDispatcher) Option {
	return func(s *Server) {
		s.agents = ad
	}
}

func (s *Server) registerAdminAgentRoutes(mux *http.ServeMux) {
	wrap := adminSecurityHeadersMiddleware
	mux.Handle("GET /api/v1/admin/channels/{id}/agents", wrap(s.admin.RequireRole(adminauth.RoleViewer, http.HandlerFunc(s.handleAdminListAgentDispatches))))
	mux.Handle("POST /api/v1/admin/channels/{id}/agents", wrap(s.admin.RequireRole(adminauth.RoleAdmin, http.HandlerFunc(s.handleAdminCreateAgentDispatch))))
	mux.Handle("DELETE /api/v1/admin/channels/{id}/agents/{dispatchId}", wrap(s.admin.RequireRole(adminauth.RoleAdmin, http.HandlerFunc(s.handleAdminDeleteAgentDispatch))))
}

type adminCreateAgentDispatchRequest struct {
	AgentName  string            `json:"agent_name"`
	Metadata   string            `json:"metadata,omitempty"`
	Attributes map[string]string `json:"attributes,omitempty"`
}

type adminAgentDispatchListResponse struct {
	ChannelID  string                          `json:"channel_id"`
	RoomName   string                          `json:"room_name"`
	Dispatches []livekit.AgentDispatchSnapshot `json:"dispatches"`
}

type adminDeleteAgentDispatchResponse struct {
	ChannelID  string `json:"channel_id"`
	RoomName   string `json:"room_name"`
	DispatchID string `json:"dispatch_id"`
	Deleted    bool   `json:"deleted"`
}

func (s *Server) resolveChannelForAgents(w http.ResponseWriter, r *http.Request) (channel.Channel, bool) {
	id := strings.TrimSpace(r.PathValue("id"))
	if id == "" {
		writeError(w, http.StatusBadRequest, "invalid_channel_id", "channel id is required")
		return channel.Channel{}, false
	}
	if s.channels == nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "channel store is not configured")
		return channel.Channel{}, false
	}
	ch, err := s.channels.Get(id)
	if err != nil {
		if errors.Is(err, channel.ErrNotFound) {
			writeError(w, http.StatusNotFound, "channel_not_found", err.Error())
			return channel.Channel{}, false
		}
		s.logger.Error("lookup channel failed", "channel_id", id, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to look up channel")
		return channel.Channel{}, false
	}
	return ch, true
}

func (s *Server) handleAdminListAgentDispatches(w http.ResponseWriter, r *http.Request) {
	ch, ok := s.resolveChannelForAgents(w, r)
	if !ok {
		return
	}
	if s.agents == nil {
		writeError(w, http.StatusServiceUnavailable, "livekit_unavailable", "LiveKit agent dispatcher is not configured")
		return
	}

	ctx, cancel := context.WithTimeout(r.Context(), roomCallTimeout)
	defer cancel()
	dispatches, err := s.agents.ListDispatch(ctx, ch.RoomName())
	if err != nil {
		s.logger.Error("livekit ListDispatch failed",
			"channel_id", ch.ID,
			"room_name", ch.RoomName(),
			"error", err,
		)
		writeError(w, http.StatusBadGateway, "livekit_error", "failed to list LiveKit agent dispatches")
		return
	}
	if dispatches == nil {
		dispatches = []livekit.AgentDispatchSnapshot{}
	}
	writeJSON(w, http.StatusOK, adminAgentDispatchListResponse{
		ChannelID:  ch.ID,
		RoomName:   ch.RoomName(),
		Dispatches: dispatches,
	})
}

func (s *Server) handleAdminCreateAgentDispatch(w http.ResponseWriter, r *http.Request) {
	ch, ok := s.resolveChannelForAgents(w, r)
	if !ok {
		return
	}
	if ch.E2EEEnabled {
		writeError(w, http.StatusConflict, "e2ee_agent_forbidden", "agent dispatch is forbidden on E2EE-enabled channels")
		return
	}

	var req adminCreateAgentDispatchRequest
	if err := decodeJSON(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	agentName := strings.TrimSpace(req.AgentName)
	if agentName == "" || utf8.RuneCountInString(agentName) > livekit.MaxAgentNameLength {
		writeError(w, http.StatusBadRequest, "invalid_agent_name", "agent_name is required and must not exceed maximum length")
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
	if s.agents == nil {
		writeError(w, http.StatusServiceUnavailable, "livekit_unavailable", "LiveKit agent dispatcher is not configured")
		return
	}

	ctx, cancel := context.WithTimeout(r.Context(), roomCallTimeout)
	defer cancel()
	snap, err := s.agents.CreateDispatch(ctx, livekit.AgentDispatchRequest{
		RoomName:   ch.RoomName(),
		AgentName:  agentName,
		Metadata:   req.Metadata,
		Attributes: attrs,
	})
	if err != nil {
		switch {
		case errors.Is(err, livekit.ErrInvalidAgentDispatchRequest):
			writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		case errors.Is(err, livekit.ErrInvalidMetadata):
			writeError(w, http.StatusBadRequest, "invalid_metadata", err.Error())
		case errors.Is(err, livekit.ErrInvalidAttributes):
			writeError(w, http.StatusBadRequest, "invalid_attributes", err.Error())
		default:
			s.logger.Error("livekit CreateDispatch failed",
				"channel_id", ch.ID,
				"room_name", ch.RoomName(),
				"agent_name", agentName,
				"error", err,
			)
			writeError(w, http.StatusBadGateway, "livekit_error", "failed to create LiveKit agent dispatch")
		}
		return
	}

	auditMeta := map[string]any{
		"channel_id": ch.ID,
		"agent_name": agentName,
		"source":     "admin",
	}
	if len(attrs) > 0 {
		auditMeta["attribute_keys"] = slices.Sorted(maps.Keys(attrs))
	}
	s.emitAudit(r.Context(), AuditEntry{
		Action:     "agent_dispatch_created",
		TargetType: "agent_dispatch",
		TargetID:   snap.ID,
		RoomName:   ch.RoomName(),
		Metadata:   auditMeta,
	})
	writeJSON(w, http.StatusCreated, snap)
}

func (s *Server) handleAdminDeleteAgentDispatch(w http.ResponseWriter, r *http.Request) {
	ch, ok := s.resolveChannelForAgents(w, r)
	if !ok {
		return
	}
	dispatchID := strings.TrimSpace(r.PathValue("dispatchId"))
	if dispatchID == "" || utf8.RuneCountInString(dispatchID) > livekit.MaxDispatchIDLength {
		writeError(w, http.StatusBadRequest, "invalid_dispatch_id", "dispatchId is required and must not exceed maximum length")
		return
	}
	if s.agents == nil {
		writeError(w, http.StatusServiceUnavailable, "livekit_unavailable", "LiveKit agent dispatcher is not configured")
		return
	}

	ctx, cancel := context.WithTimeout(r.Context(), roomCallTimeout)
	defer cancel()
	if err := s.agents.DeleteDispatch(ctx, ch.RoomName(), dispatchID); err != nil {
		switch {
		case errors.Is(err, livekit.ErrInvalidAgentDispatchRequest):
			writeError(w, http.StatusBadRequest, "invalid_dispatch_id", err.Error())
		case errors.Is(err, livekit.ErrAgentDispatchNotFound):
			writeError(w, http.StatusNotFound, "agent_dispatch_not_found", "agent dispatch not found")
		default:
			s.logger.Error("livekit DeleteDispatch failed",
				"channel_id", ch.ID,
				"room_name", ch.RoomName(),
				"dispatch_id", dispatchID,
				"error", err,
			)
			writeError(w, http.StatusBadGateway, "livekit_error", "failed to delete LiveKit agent dispatch")
		}
		return
	}

	s.emitAudit(r.Context(), AuditEntry{
		Action:     "agent_dispatch_deleted",
		TargetType: "agent_dispatch",
		TargetID:   dispatchID,
		RoomName:   ch.RoomName(),
		Metadata: map[string]any{
			"channel_id": ch.ID,
			"source":     "admin",
		},
	})
	writeJSON(w, http.StatusOK, adminDeleteAgentDispatchResponse{
		ChannelID:  ch.ID,
		RoomName:   ch.RoomName(),
		DispatchID: dispatchID,
		Deleted:    true,
	})
}
