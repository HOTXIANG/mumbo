package api

import (
	"context"
	"errors"
	"io"
	"net/http"
	"strconv"
	"strings"

	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/nodes"
)

// WithNodeRegistry wires a distributed Media Node Registry onto Server.
func WithNodeRegistry(reg *nodes.Registry) Option {
	return func(s *Server) {
		s.nodes = reg
	}
}

func (s *Server) registerAdminNodeRoutes(mux *http.ServeMux) {
	wrapRead := func(h http.HandlerFunc) http.Handler {
		return adminSecurityHeadersMiddleware(s.admin.RequireRole(adminauth.RoleViewer, h))
	}
	wrapWrite := func(action string, h http.HandlerFunc) http.Handler {
		limited := s.rateLimitMiddleware(action, s.adminMutationLimiter, h)
		return adminSecurityHeadersMiddleware(s.admin.RequireRole(adminauth.RoleAdmin, limited))
	}
	mux.Handle("GET /api/v1/admin/nodes", wrapRead(s.handleAdminListNodes))
	mux.Handle("POST /api/v1/admin/nodes", wrapWrite("admin_node_create", s.handleAdminCreateNode))
	mux.Handle("GET /api/v1/admin/nodes/{id}", wrapRead(s.handleAdminGetNode))
	mux.Handle("PATCH /api/v1/admin/nodes/{id}", wrapWrite("admin_node_update", s.handleAdminUpdateNode))
	mux.Handle("DELETE /api/v1/admin/nodes/{id}", wrapWrite("admin_node_delete", s.handleAdminDeleteNode))
	mux.Handle("POST /api/v1/admin/nodes/{id}/probe", wrapWrite("admin_node_probe", s.handleAdminProbeNode))
}

type adminNodesListResponse struct {
	Items []nodes.RedactedNode `json:"items"`
}

type adminDeleteNodeRequest struct {
	ReassignTo string `json:"reassign_to,omitempty"`
	Force      bool   `json:"force,omitempty"`
}

type adminDeleteNodeResponse struct {
	Deleted            bool   `json:"deleted"`
	NodeID             string `json:"node_id"`
	ReassignedChannels int    `json:"reassigned_channels"`
	ReassignedTo       string `json:"reassigned_to,omitempty"`
}

type nodeInUseErrorEnvelope struct {
	Error              errorDetail `json:"error"`
	VoiceChannelCount  int         `json:"voice_channel_count"`
	StreamChannelCount int         `json:"stream_channel_count"`
	VoiceChannelIDs    []string    `json:"voice_channel_ids,omitempty"`
	StreamChannelIDs   []string    `json:"stream_channel_ids,omitempty"`
}

func (s *Server) redactedNodeView(n nodes.MediaNode) nodes.RedactedNode {
	view := n.Redact()
	if s.channels != nil {
		voiceCount, streamCount := s.channels.CountByNodeID(n.ID)
		view.VoiceChannelCount = voiceCount
		view.StreamChannelCount = streamCount
	}
	return view
}

func (s *Server) handleAdminListNodes(w http.ResponseWriter, _ *http.Request) {
	if s.nodes == nil {
		writeError(w, http.StatusServiceUnavailable, "nodes_unavailable", "media node registry is not configured")
		return
	}
	list := s.nodes.List()
	items := make([]nodes.RedactedNode, len(list))
	for i, n := range list {
		items[i] = s.redactedNodeView(n)
	}
	writeJSON(w, http.StatusOK, adminNodesListResponse{Items: items})
}

func (s *Server) handleAdminGetNode(w http.ResponseWriter, r *http.Request) {
	if s.nodes == nil {
		writeError(w, http.StatusServiceUnavailable, "nodes_unavailable", "media node registry is not configured")
		return
	}
	id := strings.TrimSpace(r.PathValue("id"))
	n, err := s.nodes.Get(id)
	if err != nil {
		writeNodeRegistryError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, s.redactedNodeView(n))
}

func (s *Server) handleAdminCreateNode(w http.ResponseWriter, r *http.Request) {
	if s.nodes == nil {
		writeError(w, http.StatusServiceUnavailable, "nodes_unavailable", "media node registry is not configured")
		return
	}
	var req nodes.CreateRequest
	if err := decodeJSON(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	created, err := s.nodes.Create(req)
	if err != nil {
		writeNodeRegistryError(w, err)
		return
	}

	actor, role := adminActor(r)
	meta := map[string]any{
		"node_id":      created.ID,
		"region":       created.Region,
		"capabilities": created.Capabilities,
		"enabled":      created.Enabled,
	}
	s.emitAudit(r.Context(), AuditEntry{
		Action:     "node_created",
		TargetType: "media_node",
		TargetID:   created.ID,
		Metadata:   meta,
	})
	s.recordAudit(r, actor, role, "node_created", created.ID, "", "success", meta)
	writeJSON(w, http.StatusCreated, s.redactedNodeView(created))
}

func (s *Server) handleAdminUpdateNode(w http.ResponseWriter, r *http.Request) {
	if s.nodes == nil {
		writeError(w, http.StatusServiceUnavailable, "nodes_unavailable", "media node registry is not configured")
		return
	}
	id := strings.TrimSpace(r.PathValue("id"))
	if id == "" {
		writeError(w, http.StatusBadRequest, "invalid_node_id", "node id is required")
		return
	}
	var req nodes.UpdateRequest
	if err := decodeJSON(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}

	force := false
	if raw := strings.TrimSpace(r.URL.Query().Get("force")); raw != "" {
		parsed, err := strconv.ParseBool(raw)
		if err != nil {
			writeError(w, http.StatusBadRequest, "invalid_query", "force must be a boolean")
			return
		}
		force = parsed
	}

	if !force && s.channels != nil {
		voiceCount, streamCount := s.channels.CountByNodeID(id)
		if req.Enabled != nil && !*req.Enabled && (voiceCount > 0 || streamCount > 0) {
			voiceIDs, streamIDs := s.channels.ListByNodeID(id)
			writeJSON(w, http.StatusConflict, nodeInUseErrorEnvelope{
				Error: errorDetail{
					Code:    "node_in_use",
					Message: "cannot disable media node while channels are still bound to it",
				},
				VoiceChannelCount:  voiceCount,
				StreamChannelCount: streamCount,
				VoiceChannelIDs:    voiceIDs,
				StreamChannelIDs:   streamIDs,
			})
			return
		}
		if req.Capabilities != nil {
			normCaps, err := nodes.NormalizeCapabilities(*req.Capabilities)
			if err != nil {
				writeNodeRegistryError(w, err)
				return
			}
			probe := nodes.MediaNode{Capabilities: normCaps}
			if (voiceCount > 0 && !probe.HasCapability(nodes.CapabilityVoice)) ||
				(streamCount > 0 && !probe.HasCapability(nodes.CapabilityStream)) {
				voiceIDs, streamIDs := s.channels.ListByNodeID(id)
				writeJSON(w, http.StatusConflict, nodeInUseErrorEnvelope{
					Error: errorDetail{
						Code:    "node_in_use",
						Message: "cannot remove required capability while channels are still bound to this node",
					},
					VoiceChannelCount:  voiceCount,
					StreamChannelCount: streamCount,
					VoiceChannelIDs:    voiceIDs,
					StreamChannelIDs:   streamIDs,
				})
				return
			}
		}
	}

	outcome, err := s.nodes.Update(id, req)
	if err != nil {
		writeNodeRegistryError(w, err)
		return
	}

	actor, role := adminActor(r)
	meta := map[string]any{
		"node_id":        outcome.Node.ID,
		"changed_fields": outcome.ChangedFields,
		"secret_rotated": outcome.SecretRotated,
	}
	s.emitAudit(r.Context(), AuditEntry{
		Action:     "node_updated",
		TargetType: "media_node",
		TargetID:   outcome.Node.ID,
		Metadata:   meta,
	})
	s.recordAudit(r, actor, role, "node_updated", outcome.Node.ID, "", "success", meta)
	writeJSON(w, http.StatusOK, s.redactedNodeView(outcome.Node))
}

func (s *Server) handleAdminDeleteNode(w http.ResponseWriter, r *http.Request) {
	if s.nodes == nil {
		writeError(w, http.StatusServiceUnavailable, "nodes_unavailable", "media node registry is not configured")
		return
	}
	id := strings.TrimSpace(r.PathValue("id"))
	if id == "" {
		writeError(w, http.StatusBadRequest, "invalid_node_id", "node id is required")
		return
	}

	node, err := s.nodes.Get(id)
	if err != nil {
		writeNodeRegistryError(w, err)
		return
	}
	if node.IsDefault {
		writeError(w, http.StatusBadRequest, "default_node_protected", nodes.ErrDefaultNodeProtected.Error())
		return
	}

	var body adminDeleteNodeRequest
	if r.Body != nil {
		if err := decodeJSON(w, r, &body); err != nil && !errors.Is(err, io.EOF) {
			writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
			return
		}
	}
	reassignTo := strings.TrimSpace(r.URL.Query().Get("reassign_to"))
	if reassignTo == "" {
		reassignTo = strings.TrimSpace(body.ReassignTo)
	}
	force := body.Force
	if raw := strings.TrimSpace(r.URL.Query().Get("force")); raw != "" {
		parsed, err := strconv.ParseBool(raw)
		if err != nil {
			writeError(w, http.StatusBadRequest, "invalid_query", "force must be a boolean")
			return
		}
		force = parsed
	}

	reassigned := 0
	effectiveTarget := ""
	var validatedTarget *nodes.MediaNode
	if reassignTo != "" {
		if reassignTo == id {
			writeError(w, http.StatusBadRequest, "invalid_request", "reassign_to must differ from the deleted node")
			return
		}
		target, err := s.nodes.Get(reassignTo)
		if err != nil {
			writeNodeRegistryError(w, err)
			return
		}
		if !target.Enabled {
			writeError(w, http.StatusConflict, "node_disabled", "reassign_to media node is disabled")
			return
		}
		validatedTarget = &target
	}
	if s.channels != nil {
		voiceIDs, streamIDs := s.channels.ListByNodeID(id)
		voiceCount, streamCount := len(voiceIDs), len(streamIDs)
		if voiceCount > 0 || streamCount > 0 {
			switch {
			case validatedTarget != nil:
				target := *validatedTarget
				if voiceCount > 0 && !target.HasCapability(nodes.CapabilityVoice) {
					writeError(w, http.StatusBadRequest, "node_capability_mismatch", "reassign_to node lacks required \"voice\" capability")
					return
				}
				if streamCount > 0 && !target.HasCapability(nodes.CapabilityStream) {
					writeError(w, http.StatusBadRequest, "node_capability_mismatch", "reassign_to node lacks required \"stream\" capability")
					return
				}
				reassigned, err = s.channels.ReassignNode(id, target.ID)
				if err != nil {
					s.logger.Error("reassign channels before node delete failed", "node_id", id, "target_node_id", target.ID, "error", err)
					writeError(w, http.StatusInternalServerError, "internal_error", "failed to reassign channels")
					return
				}
				effectiveTarget = target.ID
			case force:
				reassigned, err = s.channels.ReassignNode(id, "")
				if err != nil {
					s.logger.Error("clear channel bindings before force node delete failed", "node_id", id, "error", err)
					writeError(w, http.StatusInternalServerError, "internal_error", "failed to clear channel bindings")
					return
				}
				if def, ok := s.nodes.DefaultNode(); ok {
					effectiveTarget = def.Node.ID
				}
			default:
				writeJSON(w, http.StatusConflict, nodeInUseErrorEnvelope{
					Error: errorDetail{
						Code:    "node_in_use",
						Message: "media node is still referenced by one or more channels; supply reassign_to or force=true",
					},
					VoiceChannelCount:  voiceCount,
					StreamChannelCount: streamCount,
					VoiceChannelIDs:    voiceIDs,
					StreamChannelIDs:   streamIDs,
				})
				return
			}
		}
	}

	if err := s.nodes.Delete(id); err != nil {
		writeNodeRegistryError(w, err)
		return
	}

	actor, role := adminActor(r)
	meta := map[string]any{
		"node_id":             id,
		"reassigned_channels": reassigned,
		"force":               force,
	}
	if effectiveTarget != "" {
		meta["reassigned_to"] = effectiveTarget
	}
	s.emitAudit(r.Context(), AuditEntry{
		Action:     "node_deleted",
		TargetType: "media_node",
		TargetID:   id,
		Metadata:   meta,
	})
	s.recordAudit(r, actor, role, "node_deleted", id, "", "success", meta)
	writeJSON(w, http.StatusOK, adminDeleteNodeResponse{
		Deleted:            true,
		NodeID:             id,
		ReassignedChannels: reassigned,
		ReassignedTo:       effectiveTarget,
	})
}

func (s *Server) handleAdminProbeNode(w http.ResponseWriter, r *http.Request) {
	if s.nodes == nil {
		writeError(w, http.StatusServiceUnavailable, "nodes_unavailable", "media node registry is not configured")
		return
	}
	id := strings.TrimSpace(r.PathValue("id"))
	if id == "" {
		writeError(w, http.StatusBadRequest, "invalid_node_id", "node id is required")
		return
	}

	ctx, cancel := context.WithTimeout(r.Context(), nodes.DefaultProbeTimeout)
	defer cancel()
	res, err := s.nodes.Probe(ctx, id)
	if err != nil {
		writeNodeRegistryError(w, err)
		return
	}

	actor, role := adminActor(r)
	meta := map[string]any{
		"node_id":    res.NodeID,
		"status":     res.Status,
		"latency_ms": res.LatencyMs,
		"room_count": res.RoomCount,
	}
	s.emitAudit(r.Context(), AuditEntry{
		Action:     "node_probed",
		TargetType: "media_node",
		TargetID:   res.NodeID,
		Metadata:   meta,
	})
	s.recordAudit(r, actor, role, "node_probed", res.NodeID, "", "success", meta)
	writeJSON(w, http.StatusOK, res)
}

func writeNodeRegistryError(w http.ResponseWriter, err error) {
	switch {
	case errors.Is(err, nodes.ErrNotFound):
		writeError(w, http.StatusNotFound, "node_not_found", err.Error())
	case errors.Is(err, nodes.ErrAlreadyExists):
		writeError(w, http.StatusConflict, "node_already_exists", err.Error())
	case errors.Is(err, nodes.ErrDuplicateAPIKey):
		writeError(w, http.StatusConflict, "duplicate_api_key", err.Error())
	case errors.Is(err, nodes.ErrDefaultNodeProtected):
		writeError(w, http.StatusBadRequest, "default_node_protected", err.Error())
	case errors.Is(err, nodes.ErrNodeDisabled):
		writeError(w, http.StatusConflict, "node_disabled", err.Error())
	case errors.Is(err, nodes.ErrCapabilityMismatch):
		writeError(w, http.StatusBadRequest, "node_capability_mismatch", err.Error())
	case errors.Is(err, nodes.ErrInvalidInput):
		writeError(w, http.StatusBadRequest, "invalid_node", err.Error())
	default:
		writeError(w, http.StatusInternalServerError, "internal_error", "media node operation failed")
	}
}

func (s *Server) validateChannelNodeBindings(w http.ResponseWriter, voiceNodeID, streamNodeID string) bool {
	vid := strings.TrimSpace(voiceNodeID)
	sid := strings.TrimSpace(streamNodeID)
	if vid == "" && sid == "" {
		return true
	}
	if s.nodes == nil {
		writeError(w, http.StatusNotFound, "node_not_found", "media node registry is not configured")
		return false
	}
	if err := s.nodes.ValidateChannelBinding(vid, sid); err != nil {
		writeNodeRegistryError(w, err)
		return false
	}
	return true
}

func (s *Server) resolveChannelNodes(ch channel.Channel) (voiceRT, streamRT nodes.NodeRuntime, streamSplit bool, err error) {
	if s.nodes == nil {
		bundle := nodes.ClientBundle{
			Minter:   s.minter,
			Verifier: s.webhooks,
			Rooms:    s.rooms,
			Ingress:  s.ingress,
			Egress:   s.egress,
			Agents:   s.agents,
		}
		if iv, ok := s.minter.(livekit.IdentityTokenVerifier); ok {
			bundle.IdentityVerifier = iv
		}
		if pv, ok := s.minter.(livekit.PreviousTokenVerifier); ok {
			bundle.PreviousVerifier = pv
		}
		if ic, ok := s.ingress.(livekit.IngressSecretCreator); ok {
			bundle.IngressCreator = ic
		}
		node := nodes.MediaNode{
			ID:            nodes.DefaultNodeID,
			Name:          "Default Media Node",
			WSURL:         s.cfg.LiveKitURL,
			PublicWHIPURL: s.cfg.IngressPublicWHIPURL,
			Capabilities:  []string{nodes.CapabilityVoice, nodes.CapabilityStream},
			Enabled:       true,
			IsDefault:     true,
		}
		rt := nodes.NodeRuntime{Node: node, ClientBundle: bundle}
		return rt, rt, false, nil
	}

	voiceRT, err = s.nodes.ResolveVoiceNode(ch.VoiceNodeID)
	if err != nil {
		return nodes.NodeRuntime{}, nodes.NodeRuntime{}, false, err
	}
	streamRT, err = s.nodes.ResolveStreamNode(ch.VoiceNodeID, ch.StreamNodeID)
	if err != nil {
		return nodes.NodeRuntime{}, nodes.NodeRuntime{}, false, err
	}
	return voiceRT, streamRT, voiceRT.Node.ID != streamRT.Node.ID, nil
}

func (s *Server) ingressForNode(nodeID string) livekit.IngressManager {
	if s.nodes != nil && strings.TrimSpace(nodeID) != "" {
		return s.nodes.IngressForNode(nodeID)
	}
	return s.ingress
}
