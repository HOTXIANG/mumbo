package api

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"strconv"
	"strings"

	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/presence"
)

const recordingMetadataKey = "mumbo.recording"

// WithEgressManager wires a LiveKit EgressManager for admin recording endpoints.
func WithEgressManager(em livekit.EgressManager) Option {
	return func(s *Server) {
		s.egress = em
	}
}

// WithIngressManager wires a LiveKit IngressManager for admin ingest endpoints.
func WithIngressManager(im livekit.IngressManager) Option {
	return func(s *Server) {
		s.ingress = im
	}
}

func (s *Server) registerAdminMediaRoutes(mux *http.ServeMux) {
	wrap := adminSecurityHeadersMiddleware
	mux.Handle("GET /api/v1/admin/egress", wrap(s.admin.RequireRole(adminauth.RoleViewer, http.HandlerFunc(s.handleAdminListEgress))))
	mux.Handle("POST /api/v1/admin/rooms/{roomName}/egress/start", wrap(s.admin.RequireRole(adminauth.RoleAdmin, http.HandlerFunc(s.handleAdminStartEgress))))
	mux.Handle("POST /api/v1/admin/egress/{egressID}/stop", wrap(s.admin.RequireRole(adminauth.RoleAdmin, http.HandlerFunc(s.handleAdminStopEgress))))
	mux.Handle("GET /api/v1/admin/ingress", wrap(s.admin.RequireRole(adminauth.RoleViewer, http.HandlerFunc(s.handleAdminListIngress))))
	mux.Handle("POST /api/v1/admin/ingress", wrap(s.admin.RequireRole(adminauth.RoleAdmin, http.HandlerFunc(s.handleAdminCreateIngress))))
	mux.Handle("DELETE /api/v1/admin/ingress/{ingressID}", wrap(s.admin.RequireRole(adminauth.RoleAdmin, http.HandlerFunc(s.handleAdminDeleteIngress))))
	mux.Handle("GET /api/v1/admin/live", wrap(s.admin.RequireRole(adminauth.RoleViewer, http.HandlerFunc(s.handleAdminListLive))))
}

type adminLiveListResponse struct {
	Items []presence.LiveStream `json:"items"`
}

type adminEgressListResponse struct {
	Items []livekit.EgressSnapshot `json:"items"`
}

type adminStartEgressRequest struct {
	Layout    string                `json:"layout,omitempty"`
	AudioOnly bool                  `json:"audio_only,omitempty"`
	Filepath  string                `json:"filepath,omitempty"`
	FileType  string                `json:"file_type,omitempty"`
	S3        *adminEgressS3Request `json:"s3,omitempty"`
	Reason    string                `json:"reason,omitempty"`
}

type adminEgressS3Request struct {
	AccessKey      string `json:"access_key,omitempty"`
	Secret         string `json:"secret,omitempty"`
	Region         string `json:"region,omitempty"`
	Endpoint       string `json:"endpoint,omitempty"`
	Bucket         string `json:"bucket,omitempty"`
	ForcePathStyle bool   `json:"force_path_style,omitempty"`
}

type adminEgressActionResponse struct {
	Egress          livekit.EgressSnapshot `json:"egress"`
	RecordingNotice bool                   `json:"recording_notice"`
}

type adminIngressListResponse struct {
	Items []livekit.IngressSnapshot `json:"items"`
}

type adminCreateIngressRequest struct {
	InputType           string `json:"input_type,omitempty"`
	Name                string `json:"name,omitempty"`
	RoomName            string `json:"room_name"`
	ParticipantIdentity string `json:"participant_identity"`
	ParticipantName     string `json:"participant_name,omitempty"`
	ParticipantMetadata string `json:"participant_metadata,omitempty"`
	URL                 string `json:"url,omitempty"`
	EnableTranscoding   *bool  `json:"enable_transcoding,omitempty"`
	Enabled             *bool  `json:"enabled,omitempty"`
	Reason              string `json:"reason,omitempty"`
}

func (s *Server) handleAdminListEgress(w http.ResponseWriter, r *http.Request) {
	if s.egress == nil {
		writeError(w, http.StatusServiceUnavailable, "egress_unavailable", "LiveKit Egress manager is not configured")
		return
	}
	roomName := strings.TrimSpace(r.URL.Query().Get("room_name"))
	activeOnly := false
	if raw := strings.TrimSpace(r.URL.Query().Get("active")); raw != "" {
		parsed, err := strconv.ParseBool(raw)
		if err != nil {
			writeError(w, http.StatusBadRequest, "invalid_query", "active must be a boolean")
			return
		}
		activeOnly = parsed
	}

	ctx, cancel := context.WithTimeout(r.Context(), roomCallTimeout)
	defer cancel()
	items, err := s.egress.ListEgress(ctx, roomName, activeOnly)
	if err != nil {
		s.logger.Error("list egress failed", "room_name", roomName, "error", err)
		writeError(w, http.StatusBadGateway, "egress_error", "failed to list egress sessions")
		return
	}
	if items == nil {
		items = []livekit.EgressSnapshot{}
	}
	writeJSON(w, http.StatusOK, adminEgressListResponse{Items: items})
}

func (s *Server) handleAdminStartEgress(w http.ResponseWriter, r *http.Request) {
	roomName := strings.TrimSpace(r.PathValue("roomName"))
	if roomName == "" {
		writeError(w, http.StatusBadRequest, "invalid_room_name", "room name is required")
		return
	}

	var req adminStartEgressRequest
	if err := decodeJSON(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}

	actor, role := adminActor(r)
	// Fail-closed: never allow server-side plaintext recording on E2EE channels.
	if s.channels != nil {
		if ch, ok := s.channels.GetByRoomName(roomName); ok && ch.E2EEEnabled {
			s.recordAudit(r, actor, role, "admin.egress.start", roomName, "e2ee_enabled", "denied", map[string]any{
				"channel_id":   ch.ID,
				"room_name":    roomName,
				"e2ee_enabled": true,
			})
			writeError(w, http.StatusConflict, "e2ee_recording_forbidden", "cannot start egress recording on an E2EE-enabled channel")
			return
		}
	}

	if s.egress == nil {
		writeError(w, http.StatusServiceUnavailable, "egress_unavailable", "LiveKit Egress manager is not configured")
		return
	}

	egReq := livekit.StartRoomCompositeEgressRequest{
		RoomName:  roomName,
		Layout:    req.Layout,
		AudioOnly: req.AudioOnly,
		Filepath:  req.Filepath,
		FileType:  req.FileType,
	}
	if req.S3 != nil {
		egReq.S3 = &livekit.EgressS3Config{
			AccessKey:      req.S3.AccessKey,
			Secret:         req.S3.Secret,
			Region:         req.S3.Region,
			Endpoint:       req.S3.Endpoint,
			Bucket:         req.S3.Bucket,
			ForcePathStyle: req.S3.ForcePathStyle,
		}
	}

	ctx, cancel := context.WithTimeout(r.Context(), roomCallTimeout)
	defer cancel()
	snap, err := s.egress.StartRoomCompositeEgress(ctx, egReq)
	if err != nil {
		if errors.Is(err, livekit.ErrInvalidEgressRequest) {
			writeError(w, http.StatusBadRequest, "invalid_egress_request", err.Error())
			return
		}
		s.logger.Error("start egress failed", "room_name", roomName)
		s.recordAudit(r, actor, role, "admin.egress.start", roomName, req.Reason, "error", map[string]any{
			"room_name": roomName,
		})
		writeError(w, http.StatusBadGateway, "egress_error", "failed to start egress recording")
		return
	}

	recordingNotice := s.setRoomRecordingMetadata(ctx, roomName, true)
	s.eventLog.Record("egress_started", snap.EgressID, map[string]any{
		"egress_id":          snap.EgressID,
		"room_name":          snap.RoomName,
		"status":             snap.Status,
		recordingMetadataKey: true,
	})
	s.recordAudit(r, actor, role, "admin.egress.start", roomName, req.Reason, "success", map[string]any{
		"egress_id":          snap.EgressID,
		"room_name":          snap.RoomName,
		"audio_only":         req.AudioOnly,
		recordingMetadataKey: true,
	})
	writeJSON(w, http.StatusCreated, adminEgressActionResponse{
		Egress:          *snap,
		RecordingNotice: recordingNotice,
	})
}

func (s *Server) handleAdminStopEgress(w http.ResponseWriter, r *http.Request) {
	egressID := strings.TrimSpace(r.PathValue("egressID"))
	if egressID == "" {
		writeError(w, http.StatusBadRequest, "invalid_egress_id", "egress_id is required")
		return
	}
	if s.egress == nil {
		writeError(w, http.StatusServiceUnavailable, "egress_unavailable", "LiveKit Egress manager is not configured")
		return
	}

	actor, role := adminActor(r)
	ctx, cancel := context.WithTimeout(r.Context(), roomCallTimeout)
	defer cancel()
	snap, err := s.egress.StopEgress(ctx, egressID)
	if err != nil {
		if errors.Is(err, livekit.ErrEgressNotFound) {
			writeError(w, http.StatusNotFound, "egress_not_found", "egress session not found")
			return
		}
		if errors.Is(err, livekit.ErrInvalidEgressRequest) {
			writeError(w, http.StatusBadRequest, "invalid_egress_request", err.Error())
			return
		}
		s.logger.Error("stop egress failed", "egress_id", egressID, "error", err)
		writeError(w, http.StatusBadGateway, "egress_error", "failed to stop egress recording")
		return
	}

	recordingCleared := false
	if snap.RoomName != "" {
		recordingCleared = s.setRoomRecordingMetadata(ctx, snap.RoomName, false)
	}
	s.eventLog.Record("egress_stopped", snap.EgressID, map[string]any{
		"egress_id":          snap.EgressID,
		"room_name":          snap.RoomName,
		"status":             snap.Status,
		recordingMetadataKey: false,
	})
	s.recordAudit(r, actor, role, "admin.egress.stop", egressID, "", "success", map[string]any{
		"egress_id": snap.EgressID,
		"room_name": snap.RoomName,
	})
	writeJSON(w, http.StatusOK, adminEgressActionResponse{
		Egress:          *snap,
		RecordingNotice: recordingCleared,
	})
}

func (s *Server) handleAdminListIngress(w http.ResponseWriter, r *http.Request) {
	if s.ingress == nil {
		writeError(w, http.StatusServiceUnavailable, "ingress_unavailable", "LiveKit Ingress manager is not configured")
		return
	}
	roomName := strings.TrimSpace(r.URL.Query().Get("room_name"))

	ctx, cancel := context.WithTimeout(r.Context(), roomCallTimeout)
	defer cancel()
	items, err := s.ingress.ListIngress(ctx, roomName)
	if err != nil {
		s.logger.Error("list ingress failed", "room_name", roomName, "error", err)
		writeError(w, http.StatusBadGateway, "ingress_error", "failed to list ingress endpoints")
		return
	}
	if items == nil {
		items = []livekit.IngressSnapshot{}
	}
	writeJSON(w, http.StatusOK, adminIngressListResponse{Items: items})
}

func (s *Server) handleAdminCreateIngress(w http.ResponseWriter, r *http.Request) {
	var req adminCreateIngressRequest
	if err := decodeJSON(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}

	actor, role := adminActor(r)
	roomName := strings.TrimSpace(req.RoomName)
	// Fail-closed: never allow server-side Ingress on E2EE channels.
	if s.channels != nil && roomName != "" {
		if ch, ok := s.channels.GetByRoomName(roomName); ok && ch.E2EEEnabled {
			s.recordAudit(r, actor, role, "admin.ingress.create", roomName, "e2ee_enabled", "denied", map[string]any{
				"channel_id":   ch.ID,
				"room_name":    roomName,
				"e2ee_enabled": true,
			})
			writeError(w, http.StatusConflict, "e2ee_ingress_forbidden", "cannot create ingress endpoint on an E2EE-enabled channel")
			return
		}
	}

	if s.ingress == nil {
		writeError(w, http.StatusServiceUnavailable, "ingress_unavailable", "LiveKit Ingress manager is not configured")
		return
	}

	ctx, cancel := context.WithTimeout(r.Context(), roomCallTimeout)
	defer cancel()
	snap, err := s.ingress.CreateIngress(ctx, livekit.CreateIngressRequest{
		InputType:           req.InputType,
		Name:                req.Name,
		RoomName:            roomName,
		ParticipantIdentity: req.ParticipantIdentity,
		ParticipantName:     req.ParticipantName,
		ParticipantMetadata: req.ParticipantMetadata,
		URL:                 req.URL,
		EnableTranscoding:   req.EnableTranscoding,
		Enabled:             req.Enabled,
	})
	if err != nil {
		if errors.Is(err, livekit.ErrInvalidIngressRequest) {
			writeError(w, http.StatusBadRequest, "invalid_ingress_request", err.Error())
			return
		}
		s.logger.Error("create ingress failed", "room_name", req.RoomName, "error", err)
		writeError(w, http.StatusBadGateway, "ingress_error", "failed to create ingress endpoint")
		return
	}

	s.eventLog.Record("ingress_created", snap.IngressID, map[string]any{
		"ingress_id":           snap.IngressID,
		"room_name":            snap.RoomName,
		"input_type":           snap.InputType,
		"participant_identity": snap.ParticipantIdentity,
		"has_stream_key":       snap.HasStreamKey,
	})
	s.recordAudit(r, actor, role, "admin.ingress.create", snap.IngressID, req.Reason, "success", map[string]any{
		"ingress_id":           snap.IngressID,
		"room_name":            snap.RoomName,
		"input_type":           snap.InputType,
		"participant_identity": snap.ParticipantIdentity,
	})
	writeJSON(w, http.StatusCreated, snap)
}

func (s *Server) handleAdminDeleteIngress(w http.ResponseWriter, r *http.Request) {
	ingressID := strings.TrimSpace(r.PathValue("ingressID"))
	if ingressID == "" {
		writeError(w, http.StatusBadRequest, "invalid_ingress_id", "ingress_id is required")
		return
	}
	if s.ingress == nil {
		writeError(w, http.StatusServiceUnavailable, "ingress_unavailable", "LiveKit Ingress manager is not configured")
		return
	}

	actor, role := adminActor(r)
	ctx, cancel := context.WithTimeout(r.Context(), roomCallTimeout)
	defer cancel()
	snap, err := s.ingress.DeleteIngress(ctx, ingressID)
	if err != nil {
		if errors.Is(err, livekit.ErrIngressNotFound) {
			writeError(w, http.StatusNotFound, "ingress_not_found", "ingress endpoint not found")
			return
		}
		if errors.Is(err, livekit.ErrInvalidIngressRequest) {
			writeError(w, http.StatusBadRequest, "invalid_ingress_request", err.Error())
			return
		}
		s.logger.Error("delete ingress failed", "ingress_id", ingressID, "error", err)
		writeError(w, http.StatusBadGateway, "ingress_error", "failed to delete ingress endpoint")
		return
	}

	if s.liveSessions != nil {
		s.liveSessions.delete(ingressID)
	}
	if s.presence != nil && snap.RoomName != "" {
		s.presence.RemoveLiveStream(snap.RoomName, ingressID)
	}
	s.eventLog.Record("ingress_deleted", ingressID, map[string]any{
		"ingress_id": ingressID,
		"room_name":  snap.RoomName,
	})
	s.recordAudit(r, actor, role, "admin.ingress.delete", ingressID, "", "success", map[string]any{
		"ingress_id": ingressID,
		"room_name":  snap.RoomName,
	})
	writeJSON(w, http.StatusOK, snap)
}

func (s *Server) handleAdminListLive(w http.ResponseWriter, r *http.Request) {
	channelID := strings.TrimSpace(r.URL.Query().Get("channel_id"))
	roomName := strings.TrimSpace(r.URL.Query().Get("room_name"))
	items := s.mergedLiveStreams(channelID, roomName)
	if items == nil {
		items = []presence.LiveStream{}
	}
	writeJSON(w, http.StatusOK, adminLiveListResponse{Items: items})
}

func (s *Server) setRoomRecordingMetadata(ctx context.Context, roomName string, recording bool) bool {
	if s.rooms == nil {
		return false
	}
	payload := map[string]any{recordingMetadataKey: recording}
	if rooms, err := s.rooms.ListRooms(ctx); err == nil {
		for _, r := range rooms {
			if r.Name == roomName && strings.TrimSpace(r.Metadata) != "" {
				var existing map[string]any
				if json.Unmarshal([]byte(r.Metadata), &existing) == nil && existing != nil {
					payload = existing
					payload[recordingMetadataKey] = recording
				}
				break
			}
		}
	}
	encoded, err := json.Marshal(payload)
	if err != nil {
		return false
	}
	if _, err := s.rooms.UpdateRoomMetadata(ctx, roomName, string(encoded)); err != nil {
		s.logger.Warn("best-effort recording consent metadata update failed",
			"room_name", roomName,
			"recording", recording,
			"error", err,
		)
		return false
	}
	return true
}

func adminActor(r *http.Request) (string, string) {
	if principal, ok := adminauth.PrincipalFromContext(r.Context()); ok {
		return principal.Subject, string(principal.Role)
	}
	return "unknown", ""
}

func webhookEventData(event presence.WebhookEvent) map[string]any {
	data := map[string]any{
		"event":                event.Event,
		"room_name":            event.Room.Name,
		"participant_identity": event.Participant.Identity,
	}
	if event.Egress != nil {
		data["egress_id"] = event.Egress.EgressID
		data["egress_status"] = event.Egress.Status
		if event.Egress.Error != "" {
			data["egress_error"] = event.Egress.Error
		}
	}
	if event.Ingress != nil {
		data["ingress_id"] = event.Ingress.IngressID
		data["ingress_input_type"] = event.Ingress.InputType
		data["ingress_status"] = event.Ingress.Status
		if event.Ingress.Error != "" {
			data["ingress_error"] = event.Ingress.Error
		}
	}
	return data
}
