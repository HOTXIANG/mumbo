package api

import (
	"context"
	"errors"
	"net/http"
	"sort"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/mumbo-org/mumbo/server/internal/acl"
	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/presence"
)

const maxModerationReasonLen = 256

// AuditEntry captures a structured operator mutation event so downstream audit
// logging (for example, #42) can subscribe without circular package imports.
type AuditEntry struct {
	Action     string
	Actor      string
	ActorRole  string
	TargetType string
	TargetID   string
	RoomName   string
	Reason     string
	Metadata   map[string]any
}

// AuditHook receives structured audit notifications for admin mutations.
type AuditHook func(ctx context.Context, entry AuditEntry)

// WithAuditHook registers an optional callback invoked on every admin
// moderation or channel mutation.
func WithAuditHook(hook AuditHook) Option {
	return func(s *Server) {
		s.auditHook = hook
	}
}

func (s *Server) registerAdminRoomRoutes(mux *http.ServeMux) {
	wrap := adminSecurityHeadersMiddleware
	mux.Handle("GET /api/v1/admin/rooms", wrap(s.admin.RequireRole(adminauth.RoleViewer, http.HandlerFunc(s.handleAdminListRooms))))
	mux.Handle("GET /api/v1/admin/rooms/{roomName}/participants", wrap(s.admin.RequireRole(adminauth.RoleViewer, http.HandlerFunc(s.handleAdminListRoomParticipants))))
	mux.Handle("GET /api/v1/admin/rooms/{roomName}/participants/{identity}/stats", wrap(s.admin.RequireRole(adminauth.RoleModerator, http.HandlerFunc(s.handleAdminGetParticipantStats))))
	mux.Handle("POST /api/v1/admin/rooms/{roomName}/participants/{identity}/kick", wrap(s.admin.RequireRole(adminauth.RoleModerator, http.HandlerFunc(s.handleAdminKickParticipant))))
	mux.Handle("POST /api/v1/admin/rooms/{roomName}/participants/{identity}/mute", wrap(s.admin.RequireRole(adminauth.RoleModerator, http.HandlerFunc(s.handleAdminMuteParticipant))))
	mux.Handle("POST /api/v1/admin/rooms/{roomName}/participants/{identity}/deafen", wrap(s.admin.RequireRole(adminauth.RoleModerator, http.HandlerFunc(s.handleAdminDeafenParticipant))))
	mux.Handle("POST /api/v1/admin/rooms/{roomName}/participants/{identity}/move", wrap(s.admin.RequireRole(adminauth.RoleModerator, http.HandlerFunc(s.handleAdminMoveParticipant))))
	s.registerAdminGrantRoutes(mux)
}

type adminRoomSummary struct {
	RoomName        string     `json:"room_name"`
	ChannelID       string     `json:"channel_id,omitempty"`
	ChannelName     string     `json:"channel_name,omitempty"`
	NumParticipants int        `json:"num_participants"`
	MaxParticipants int        `json:"max_participants"`
	Active          bool       `json:"active"`
	Metadata        string     `json:"metadata,omitempty"`
	StartedAt       *time.Time `json:"started_at,omitempty"`
}

type adminRoomsResponse struct {
	Rooms         []adminRoomSummary `json:"rooms"`
	ActiveCount   int                `json:"active_count"`
	TotalUsers    int                `json:"total_users"`
	Source        string             `json:"source"`
	LastUpdatedAt *time.Time         `json:"last_updated_at,omitempty"`
	Stale         bool               `json:"stale"`
	Warning       string             `json:"warning,omitempty"`
}

type adminParticipantSummary struct {
	Identity             string            `json:"identity"`
	DisplayName          string            `json:"display_name"`
	ChannelID            string            `json:"channel_id,omitempty"`
	RoomName             string            `json:"room_name"`
	IsMuted              bool              `json:"is_muted"`
	IsDeafened           bool              `json:"is_deafened"`
	WasMutedBeforeDeafen bool              `json:"was_muted_before_deafen"`
	CanSubscribe         *bool             `json:"can_subscribe,omitempty"`
	CanPublish           *bool             `json:"can_publish,omitempty"`
	CanPublishData       *bool             `json:"can_publish_data,omitempty"`
	CanPublishSources    []string          `json:"can_publish_sources,omitempty"`
	CanUpdateMetadata    *bool             `json:"can_update_metadata,omitempty"`
	CanSubscribeMetrics  *bool             `json:"can_subscribe_metrics,omitempty"`
	Hidden               bool              `json:"hidden,omitempty"`
	Agent                bool              `json:"agent,omitempty"`
	Recorder             bool              `json:"recorder,omitempty"`
	Metadata             string            `json:"metadata,omitempty"`
	Attributes           map[string]string `json:"attributes,omitempty"`
	JoinedAt             time.Time         `json:"joined_at"`
}

type adminRoomParticipantsResponse struct {
	RoomName      string                    `json:"room_name"`
	ChannelID     string                    `json:"channel_id,omitempty"`
	Participants  []adminParticipantSummary `json:"participants"`
	Source        string                    `json:"source"`
	LastUpdatedAt *time.Time                `json:"last_updated_at,omitempty"`
	Stale         bool                      `json:"stale"`
	Warning       string                    `json:"warning,omitempty"`
}

type adminKickRequest struct {
	Reason string `json:"reason"`
}

type adminMuteRequest struct {
	Muted  *bool  `json:"muted"`
	Reason string `json:"reason"`
}

type adminDeafenRequest struct {
	Deafened *bool  `json:"deafened"`
	Reason   string `json:"reason"`
}

type adminMoveRequest struct {
	TargetChannelID string `json:"target_channel_id"`
	Reason          string `json:"reason"`
}

type adminModerationResponse struct {
	RoomName             string   `json:"room_name"`
	Identity             string   `json:"identity"`
	Action               string   `json:"action"`
	Reason               string   `json:"reason,omitempty"`
	OK                   bool     `json:"ok"`
	Muted                *bool    `json:"muted,omitempty"`
	Deafened             *bool    `json:"deafened,omitempty"`
	WasMutedBeforeDeafen *bool    `json:"was_muted_before_deafen,omitempty"`
	CanSubscribe         *bool    `json:"can_subscribe,omitempty"`
	MutedTrackSIDs       []string `json:"muted_track_sids,omitempty"`
	TargetChannelID      string   `json:"target_channel_id,omitempty"`
	DestinationRoom      string   `json:"destination_room,omitempty"`
	MoveMode             string   `json:"move_mode,omitempty"`
	RequestID            string   `json:"request_id,omitempty"`
}

func (s *Server) handleAdminListRooms(w http.ResponseWriter, r *http.Request) {
	byRoom := make(map[string]*adminRoomSummary)

	if s.channels != nil {
		for _, ch := range s.channels.List() {
			rn := ch.RoomName()
			byRoom[rn] = &adminRoomSummary{
				RoomName:        rn,
				ChannelID:       ch.ID,
				ChannelName:     ch.Name,
				MaxParticipants: ch.MaxUsers,
			}
		}
	}

	// Seed started_at and cached participant counts from the unified presence store.
	if s.mcpPresence != nil {
		for _, rp := range s.mcpPresence.Snapshot() {
			if livekit.IsLoopbackRoom(rp.RoomName) {
				continue
			}
			entry := ensureRoomEntry(byRoom, rp.RoomName)
			entry.Active = true
			entry.NumParticipants = len(rp.Participants)
			if !rp.StartedAt.IsZero() {
				ts := rp.StartedAt.UTC()
				entry.StartedAt = &ts
			}
		}
	}

	freshness := s.currentPresenceFreshness()
	if s.rooms != nil {
		ctx, cancel := context.WithTimeout(r.Context(), roomCallTimeout)
		defer cancel()
		liveRooms, err := s.rooms.ListRooms(ctx)
		if err != nil {
			s.logger.Warn("livekit ListRooms failed; falling back to cached presence", "error", err)
			freshness.Stale = true
			if freshness.Warning != "" {
				freshness.Warning += "; livekit poll failed, serving cached presence"
			} else {
				freshness.Warning = "livekit poll failed, serving cached presence"
			}
		} else {
			now := time.Now().UTC()
			freshness = events.PresenceFreshness{
				Source:        events.PresenceSourceLiveKitPoll,
				LastUpdatedAt: &now,
				Stale:         false,
			}
			liveNames := make(map[string]struct{}, len(liveRooms))
			for _, lr := range liveRooms {
				rn := strings.TrimSpace(lr.Name)
				if rn == "" || livekit.IsLoopbackRoom(rn) {
					continue
				}
				liveNames[rn] = struct{}{}
				entry := ensureRoomEntry(byRoom, rn)
				entry.Active = true
				entry.NumParticipants = int(lr.NumParticipants)
				entry.Metadata = lr.Metadata
				if lr.MaxParticipants > 0 {
					entry.MaxParticipants = int(lr.MaxParticipants)
				}
			}
			for rn, entry := range byRoom {
				if _, isLive := liveNames[rn]; !isLive {
					entry.Active = false
					entry.NumParticipants = 0
				}
			}
		}
	}

	rooms := make([]adminRoomSummary, 0, len(byRoom))
	activeCount := 0
	totalUsers := 0
	for _, entry := range byRoom {
		if entry.Active {
			activeCount++
			totalUsers += entry.NumParticipants
		}
		rooms = append(rooms, *entry)
	}
	sort.Slice(rooms, func(i, j int) bool {
		return rooms[i].RoomName < rooms[j].RoomName
	})

	writeJSON(w, http.StatusOK, adminRoomsResponse{
		Rooms:         rooms,
		ActiveCount:   activeCount,
		TotalUsers:    totalUsers,
		Source:        freshness.Source,
		LastUpdatedAt: freshness.LastUpdatedAt,
		Stale:         freshness.Stale,
		Warning:       freshness.Warning,
	})
}

func (s *Server) handleAdminListRoomParticipants(w http.ResponseWriter, r *http.Request) {
	roomName := strings.TrimSpace(r.PathValue("roomName"))
	if roomName == "" {
		writeError(w, http.StatusBadRequest, "invalid_room_name", "room name is required")
		return
	}
	if livekit.IsLoopbackRoom(roomName) {
		writeError(w, http.StatusNotFound, "room_not_found", "room not found")
		return
	}

	channelID := s.resolveChannelIDSafe(roomName)
	freshness := s.currentPresenceFreshness()
	participants := []adminParticipantSummary{}
	usedLive := false

	if s.rooms != nil {
		ctx, cancel := context.WithTimeout(r.Context(), roomCallTimeout)
		defer cancel()
		liveParticipants, err := s.rooms.ListParticipants(ctx, roomName)
		if err != nil {
			s.logger.Warn("livekit ListParticipants failed; falling back to cached presence",
				"room_name", roomName,
				"error", err,
			)
			freshness.Stale = true
			if freshness.Warning != "" {
				freshness.Warning += "; livekit poll failed, serving cached presence"
			} else {
				freshness.Warning = "livekit poll failed, serving cached presence"
			}
		} else {
			usedLive = true
			now := time.Now().UTC()
			freshness = events.PresenceFreshness{
				Source:        events.PresenceSourceLiveKitPoll,
				LastUpdatedAt: &now,
				Stale:         false,
			}
			participants = make([]adminParticipantSummary, 0, len(liveParticipants))
			for _, p := range liveParticipants {
				// The hidden server mixer (ADR-0009) is never listed as a participant.
				if livekit.IsMixerIdentity(p.Identity) {
					continue
				}
				mod := s.resolveModerationState(roomName, p.Identity, p.IsMuted)
				canSub := p.CanSubscribe
				canPub := p.CanPublish
				canPubData := p.CanPublishData
				canUpdateMeta := p.CanUpdateMetadata
				canSubMetrics := p.CanSubscribeMetrics
				participants = append(participants, adminParticipantSummary{
					Identity:             p.Identity,
					DisplayName:          p.Name,
					ChannelID:            channelID,
					RoomName:             roomName,
					IsMuted:              mod.Muted || p.IsMuted,
					IsDeafened:           mod.Deafened,
					WasMutedBeforeDeafen: mod.WasMutedBeforeDeafen,
					CanSubscribe:         &canSub,
					CanPublish:           &canPub,
					CanPublishData:       &canPubData,
					CanPublishSources:    p.CanPublishSources,
					CanUpdateMetadata:    &canUpdateMeta,
					CanSubscribeMetrics:  &canSubMetrics,
					Hidden:               p.Hidden,
					Agent:                p.Agent,
					Recorder:             p.Recorder,
					Metadata:             p.Metadata,
					Attributes:           p.Attributes,
					JoinedAt:             p.JoinedAt.UTC(),
				})
			}
		}
	}

	if !usedLive && s.mcpPresence != nil {
		if rp, ok := s.mcpPresence.Room(roomName); ok {
			participants = make([]adminParticipantSummary, 0, len(rp.Participants))
			for _, p := range rp.Participants {
				if livekit.IsMixerIdentity(p.Identity) {
					continue
				}
				mod := s.resolveModerationState(roomName, p.Identity, false)
				participants = append(participants, adminParticipantSummary{
					Identity:             p.Identity,
					DisplayName:          p.DisplayName,
					ChannelID:            channelID,
					RoomName:             roomName,
					IsMuted:              mod.Muted,
					IsDeafened:           mod.Deafened,
					WasMutedBeforeDeafen: mod.WasMutedBeforeDeafen,
					JoinedAt:             p.JoinedAt.UTC(),
				})
			}
		}
	}

	sort.Slice(participants, func(i, j int) bool {
		li := strings.ToLower(participants[i].DisplayName)
		lj := strings.ToLower(participants[j].DisplayName)
		if li != lj {
			return li < lj
		}
		return participants[i].Identity < participants[j].Identity
	})

	writeJSON(w, http.StatusOK, adminRoomParticipantsResponse{
		RoomName:      roomName,
		ChannelID:     channelID,
		Participants:  participants,
		Source:        freshness.Source,
		LastUpdatedAt: freshness.LastUpdatedAt,
		Stale:         freshness.Stale,
		Warning:       freshness.Warning,
	})
}

func (s *Server) handleAdminGetParticipantStats(w http.ResponseWriter, r *http.Request) {
	roomName, identity, ok := parseRoomParticipantPath(w, r)
	if !ok {
		return
	}
	if s.rooms == nil {
		writeError(w, http.StatusServiceUnavailable, "livekit_unavailable", "LiveKit room manager is not configured")
		return
	}
	inspector, ok := s.rooms.(livekit.ParticipantInspector)
	if !ok {
		writeError(w, http.StatusServiceUnavailable, "livekit_unavailable", "LiveKit participant inspector is not configured")
		return
	}

	ctx, cancel := context.WithTimeout(r.Context(), roomCallTimeout)
	defer cancel()
	stats, err := inspector.GetParticipant(ctx, roomName, identity)
	if err != nil {
		if errors.Is(err, livekit.ErrParticipantNotFound) || errors.Is(err, livekit.ErrRoomNotFound) {
			writeError(w, http.StatusNotFound, "participant_not_found", "participant not found in live room")
			return
		}
		if s.logger != nil {
			s.logger.Error("livekit GetParticipant failed",
				"room_name", roomName,
				"identity", identity,
				"error", err,
			)
		}
		writeError(w, http.StatusBadGateway, "livekit_error", "LiveKit participant stats request failed")
		return
	}
	if stats == nil {
		writeError(w, http.StatusNotFound, "participant_not_found", "participant not found in live room")
		return
	}

	resp := *stats
	if resp.Tracks == nil {
		resp.Tracks = []livekit.TrackStatsSnapshot{}
	}
	resp.JoinedAt = resp.JoinedAt.UTC()

	// Region / network location fields are strictly restricted to RoleAdmin and never logged.
	principal, hasPrincipal := adminauth.PrincipalFromContext(r.Context())
	if !hasPrincipal || principal.Role != adminauth.RoleAdmin {
		resp.Region = ""
	}

	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleAdminKickParticipant(w http.ResponseWriter, r *http.Request) {
	roomName, identity, ok := parseRoomParticipantPath(w, r)
	if !ok {
		return
	}
	if rejectReservedMixerIdentity(w, identity) {
		return
	}

	var req adminKickRequest
	if r.Body != nil && r.ContentLength != 0 {
		if err := decodeJSON(w, r, &req); err != nil {
			writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
			return
		}
	}
	reason, ok := validateReason(w, req.Reason)
	if !ok {
		return
	}
	if s.rooms == nil {
		writeError(w, http.StatusServiceUnavailable, "livekit_unavailable", "LiveKit room manager is not configured")
		return
	}

	ctx, cancel := context.WithTimeout(r.Context(), roomCallTimeout)
	defer cancel()
	if err := s.rooms.RemoveParticipant(ctx, roomName, identity); err != nil {
		writeLiveKitModerationError(w, s.logger, "kick", roomName, identity, err)
		return
	}

	if s.presence != nil {
		s.presence.RemoveParticipant(roomName, identity)
	}
	s.metrics.RecordModerationAction("kick")
	s.emitAudit(r.Context(), AuditEntry{
		Action:     "participant_kicked",
		TargetType: "participant",
		TargetID:   identity,
		RoomName:   roomName,
		Reason:     reason,
	})
	writeJSON(w, http.StatusOK, adminModerationResponse{
		RoomName: roomName,
		Identity: identity,
		Action:   "kick",
		Reason:   reason,
		OK:       true,
	})
}

func (s *Server) handleAdminMuteParticipant(w http.ResponseWriter, r *http.Request) {
	roomName, identity, ok := parseRoomParticipantPath(w, r)
	if !ok {
		return
	}
	if rejectReservedMixerIdentity(w, identity) {
		return
	}

	var req adminMuteRequest
	if err := decodeJSON(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if req.Muted == nil {
		writeError(w, http.StatusBadRequest, "invalid_request", "muted field is required")
		return
	}
	reason, ok := validateReason(w, req.Reason)
	if !ok {
		return
	}
	if s.rooms == nil {
		writeError(w, http.StatusServiceUnavailable, "livekit_unavailable", "LiveKit room manager is not configured")
		return
	}

	ctx, cancel := context.WithTimeout(r.Context(), roomCallTimeout)
	defer cancel()
	targetParticipant, err := s.findLiveParticipant(ctx, roomName, identity)
	if err != nil {
		writeLiveKitModerationError(w, s.logger, "mute", roomName, identity, err)
		return
	}

	current := s.resolveModerationState(roomName, identity, targetParticipant.IsMuted)
	targetMuted := *req.Muted
	if current.Deafened && !targetMuted {
		writeError(w, http.StatusConflict, "participant_deafened", "cannot unmute a deafened participant; undeafen first")
		return
	}

	next := current
	if current.Deafened {
		// Explicit mute while deafened keeps mute active after undeafen.
		next.Muted = true
		next.WasMutedBeforeDeafen = true
	} else {
		next.Muted = targetMuted
	}

	canPublish := !next.Muted
	if _, err := s.rooms.UpdateParticipant(ctx, livekit.UpdateParticipantRequest{
		RoomName: roomName,
		Identity: identity,
		Permission: &livekit.ParticipantPermissionUpdate{
			CanPublish: &canPublish,
		},
	}); err != nil {
		writeLiveKitModerationError(w, s.logger, "mute", roomName, identity, err)
		return
	}

	mutedSIDs := make([]string, 0, len(targetParticipant.AudioTracks))
	for _, tr := range targetParticipant.AudioTracks {
		if err := s.rooms.MutePublishedTrack(ctx, roomName, identity, tr.SID, targetMuted); err != nil {
			writeLiveKitModerationError(w, s.logger, "mute", roomName, identity, err)
			return
		}
		mutedSIDs = append(mutedSIDs, tr.SID)
	}

	if s.presence != nil {
		s.presence.SetModerationState(roomName, identity, next)
	}

	action := "participant_unmuted"
	metricAction := "unmute"
	if targetMuted {
		action = "participant_muted"
		metricAction = "mute"
	}
	s.metrics.RecordModerationAction(metricAction)
	s.emitAudit(r.Context(), AuditEntry{
		Action:     action,
		TargetType: "participant",
		TargetID:   identity,
		RoomName:   roomName,
		Reason:     reason,
		Metadata: map[string]any{
			"muted":                   next.Muted,
			"deafened":                next.Deafened,
			"was_muted_before_deafen": next.WasMutedBeforeDeafen,
			"can_publish":             canPublish,
			"muted_track_count":       len(mutedSIDs),
		},
	})
	writeJSON(w, http.StatusOK, adminModerationResponse{
		RoomName:             roomName,
		Identity:             identity,
		Action:               "mute",
		Reason:               reason,
		OK:                   true,
		Muted:                &next.Muted,
		Deafened:             &next.Deafened,
		WasMutedBeforeDeafen: &next.WasMutedBeforeDeafen,
		MutedTrackSIDs:       mutedSIDs,
	})
}

func (s *Server) handleAdminDeafenParticipant(w http.ResponseWriter, r *http.Request) {
	roomName, identity, ok := parseRoomParticipantPath(w, r)
	if !ok {
		return
	}
	if rejectReservedMixerIdentity(w, identity) {
		return
	}

	var req adminDeafenRequest
	if err := decodeJSON(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if req.Deafened == nil {
		writeError(w, http.StatusBadRequest, "invalid_request", "deafened field is required")
		return
	}
	reason, ok := validateReason(w, req.Reason)
	if !ok {
		return
	}
	if s.rooms == nil {
		writeError(w, http.StatusServiceUnavailable, "livekit_unavailable", "LiveKit room manager is not configured")
		return
	}

	ctx, cancel := context.WithTimeout(r.Context(), roomCallTimeout)
	defer cancel()
	targetParticipant, err := s.findLiveParticipant(ctx, roomName, identity)
	if err != nil {
		writeLiveKitModerationError(w, s.logger, "deafen", roomName, identity, err)
		return
	}

	current := s.resolveModerationState(roomName, identity, targetParticipant.IsMuted)
	var next presence.ModerationState
	if *req.Deafened {
		wasMuted := current.Muted
		if current.Deafened {
			// Idempotent re-deafen must preserve prior pre-deafen mute intent.
			wasMuted = current.WasMutedBeforeDeafen
		}
		next = presence.ModerationState{
			Muted:                true,
			Deafened:             true,
			WasMutedBeforeDeafen: wasMuted,
		}
	} else {
		restoredMute := current.Muted
		if current.Deafened {
			restoredMute = current.WasMutedBeforeDeafen
		}
		next = presence.ModerationState{
			Muted:                restoredMute,
			Deafened:             false,
			WasMutedBeforeDeafen: false,
		}
	}

	canSubscribe := !next.Deafened
	canPublish := !next.Muted
	if _, err := s.rooms.UpdateParticipant(ctx, livekit.UpdateParticipantRequest{
		RoomName: roomName,
		Identity: identity,
		Permission: &livekit.ParticipantPermissionUpdate{
			CanSubscribe: &canSubscribe,
			CanPublish:   &canPublish,
		},
	}); err != nil {
		writeLiveKitModerationError(w, s.logger, "deafen", roomName, identity, err)
		return
	}

	mutedSIDs := make([]string, 0, len(targetParticipant.AudioTracks))
	for _, tr := range targetParticipant.AudioTracks {
		if err := s.rooms.MutePublishedTrack(ctx, roomName, identity, tr.SID, next.Muted); err != nil {
			writeLiveKitModerationError(w, s.logger, "deafen", roomName, identity, err)
			return
		}
		mutedSIDs = append(mutedSIDs, tr.SID)
	}

	if s.presence != nil {
		s.presence.SetModerationState(roomName, identity, next)
	}

	action := "participant_undeafened"
	metricAction := "undeafen"
	if next.Deafened {
		action = "participant_deafened"
		metricAction = "deafen"
	}
	s.metrics.RecordModerationAction(metricAction)
	s.emitAudit(r.Context(), AuditEntry{
		Action:     action,
		TargetType: "participant",
		TargetID:   identity,
		RoomName:   roomName,
		Reason:     reason,
		Metadata: map[string]any{
			"muted":                   next.Muted,
			"deafened":                next.Deafened,
			"was_muted_before_deafen": next.WasMutedBeforeDeafen,
			"can_subscribe":           canSubscribe,
			"can_publish":             canPublish,
			"muted_track_count":       len(mutedSIDs),
		},
	})
	writeJSON(w, http.StatusOK, adminModerationResponse{
		RoomName:             roomName,
		Identity:             identity,
		Action:               "deafen",
		Reason:               reason,
		OK:                   true,
		Muted:                &next.Muted,
		Deafened:             &next.Deafened,
		WasMutedBeforeDeafen: &next.WasMutedBeforeDeafen,
		CanSubscribe:         &canSubscribe,
		MutedTrackSIDs:       mutedSIDs,
	})
}

func (s *Server) handleAdminMoveParticipant(w http.ResponseWriter, r *http.Request) {
	roomName, identity, ok := parseRoomParticipantPath(w, r)
	if !ok {
		return
	}
	if rejectReservedMixerIdentity(w, identity) {
		return
	}

	var req adminMoveRequest
	if err := decodeJSON(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	targetChannelID := strings.TrimSpace(req.TargetChannelID)
	if targetChannelID == "" {
		writeError(w, http.StatusBadRequest, "invalid_request", "target_channel_id is required")
		return
	}
	reason, ok := validateReason(w, req.Reason)
	if !ok {
		return
	}
	if s.channels == nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "channel store is not configured")
		return
	}

	target, err := s.channels.Get(targetChannelID)
	if err != nil {
		if errors.Is(err, channel.ErrNotFound) {
			writeError(w, http.StatusNotFound, "channel_not_found", err.Error())
			return
		}
		s.logger.Error("lookup target channel failed", "channel_id", targetChannelID, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to look up target channel")
		return
	}
	if target.RoomName() == roomName {
		writeError(w, http.StatusBadRequest, "invalid_request", "participant is already in target channel")
		return
	}

	if target.MaxUsers > 0 && s.presence != nil {
		if !s.presence.HasParticipant(target.RoomName(), identity) &&
			s.presence.RoomParticipantCount(target.RoomName()) >= target.MaxUsers {
			writeError(w, http.StatusConflict, "channel_full", "target channel has reached max_users capacity")
			return
		}
	}

	if s.rooms == nil {
		writeError(w, http.StatusServiceUnavailable, "livekit_unavailable", "LiveKit room manager is not configured")
		return
	}

	s.executeParticipantMove(w, r, roomName, identity, target, reason, "", "", nil)
}

func (s *Server) executeParticipantMove(
	w http.ResponseWriter,
	r *http.Request,
	sourceRoom, identity string,
	target channel.Channel,
	reason, actor, actorRole string,
	targetPerms *acl.EffectivePermissions,
) {
	ctx, cancel := context.WithTimeout(r.Context(), roomCallTimeout)
	defer cancel()
	if err := s.rooms.MoveParticipant(ctx, sourceRoom, identity, target.RoomName()); err != nil {
		if errors.Is(err, livekit.ErrUnsupportedRPC) {
			s.moveParticipantViaRPC(w, r, sourceRoom, identity, target, reason, actor, actorRole, targetPerms)
			return
		}
		writeLiveKitModerationError(w, s.logger, "move", sourceRoom, identity, err)
		return
	}

	if s.presence != nil {
		s.presence.MoveParticipant(sourceRoom, identity, target.RoomName(), target.ID)
	}
	s.metrics.RecordModerationAction("move")
	s.emitAudit(r.Context(), AuditEntry{
		Action:     "participant_moved",
		Actor:      actor,
		ActorRole:  actorRole,
		TargetType: "participant",
		TargetID:   identity,
		RoomName:   sourceRoom,
		Reason:     reason,
		Metadata: map[string]any{
			"target_channel_id": target.ID,
			"destination_room":  target.RoomName(),
			"move_mode":         livekit.MoveModeSFU,
		},
	})
	writeJSON(w, http.StatusOK, adminModerationResponse{
		RoomName:        sourceRoom,
		Identity:        identity,
		Action:          "move",
		Reason:          reason,
		OK:              true,
		TargetChannelID: target.ID,
		DestinationRoom: target.RoomName(),
		MoveMode:        livekit.MoveModeSFU,
	})
}

func (s *Server) findLiveParticipant(ctx context.Context, roomName, identity string) (livekit.ParticipantSnapshot, error) {
	participants, err := s.rooms.ListParticipants(ctx, roomName)
	if err != nil {
		return livekit.ParticipantSnapshot{}, err
	}
	for _, p := range participants {
		if p.Identity == identity {
			return p, nil
		}
	}
	return livekit.ParticipantSnapshot{}, livekit.ErrParticipantNotFound
}

func (s *Server) resolveModerationState(roomName, identity string, liveMuted bool) presence.ModerationState {
	if s.presence != nil {
		if st, ok := s.presence.GetModerationState(roomName, identity); ok {
			return st
		}
	}
	return presence.ModerationState{Muted: liveMuted}
}

func (s *Server) currentPresenceFreshness() events.PresenceFreshness {
	if s.presence != nil {
		return s.presence.Freshness()
	}
	if s.mcpPresence != nil {
		return s.mcpPresence.Freshness()
	}
	return events.PresenceFreshness{
		Source:  events.PresenceSourceNone,
		Stale:   true,
		Warning: "presence store is not configured",
	}
}

func (s *Server) resolveChannelIDSafe(roomName string) string {
	if s.channels == nil {
		return ""
	}
	return s.resolveChannelID(roomName)
}

func (s *Server) emitAudit(ctx context.Context, entry AuditEntry) {
	if principal, ok := adminauth.PrincipalFromContext(ctx); ok {
		entry.Actor = principal.Subject
		entry.ActorRole = string(principal.Role)
	}
	data := map[string]any{
		"actor":       entry.Actor,
		"actor_role":  entry.ActorRole,
		"target_type": entry.TargetType,
		"target_id":   entry.TargetID,
	}
	if entry.RoomName != "" {
		data["room_name"] = entry.RoomName
	}
	if entry.Reason != "" {
		data["reason"] = entry.Reason
	}
	for k, v := range entry.Metadata {
		data[k] = v
	}
	s.eventLog.Record(entry.Action, entry.TargetID, data)
	if s.auditHook != nil {
		s.auditHook(ctx, entry)
	}
}

func ensureRoomEntry(byRoom map[string]*adminRoomSummary, roomName string) *adminRoomSummary {
	entry, ok := byRoom[roomName]
	if !ok {
		entry = &adminRoomSummary{RoomName: roomName}
		byRoom[roomName] = entry
	}
	return entry
}

func parseRoomParticipantPath(w http.ResponseWriter, r *http.Request) (roomName, identity string, ok bool) {
	roomName = strings.TrimSpace(r.PathValue("roomName"))
	identity = strings.TrimSpace(r.PathValue("identity"))
	if roomName == "" {
		writeError(w, http.StatusBadRequest, "invalid_room_name", "room name is required")
		return "", "", false
	}
	if identity == "" {
		writeError(w, http.StatusBadRequest, "invalid_identity", "participant identity is required")
		return "", "", false
	}
	return roomName, identity, true
}

func validateReason(w http.ResponseWriter, raw string) (string, bool) {
	reason := strings.TrimSpace(raw)
	if utf8.RuneCountInString(reason) > maxModerationReasonLen {
		writeError(w, http.StatusBadRequest, "invalid_reason", "reason exceeds maximum length")
		return "", false
	}
	return reason, true
}

func writeLiveKitModerationError(w http.ResponseWriter, logger interface {
	Error(string, ...any)
}, action, roomName, identity string, err error) {
	switch {
	case errors.Is(err, livekit.ErrParticipantNotFound):
		writeError(w, http.StatusNotFound, "participant_not_found", "participant not found in live room")
	case errors.Is(err, livekit.ErrUnsupportedRPC):
		writeError(w, http.StatusNotImplemented, "livekit_rpc_unsupported", "MoveParticipant RPC is not supported by the connected LiveKit SFU")
	default:
		if logger != nil {
			logger.Error("livekit moderation failed",
				"action", action,
				"room_name", roomName,
				"identity", identity,
				"error", err,
			)
		}
		writeError(w, http.StatusBadGateway, "livekit_error", "LiveKit moderation request failed")
	}
}
