package api

import (
	"crypto/sha256"
	"crypto/subtle"
	"errors"
	"net/http"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/audiomix"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/nodes"
)

const (
	maxMixerWaitMS         = 25000
	mixerWriteDeadlinePad  = 10 * time.Second
	maxMixerNodeIDLength   = 128
	maxMixerRoomNameLength = 256
)

var mixerWorkerIDPattern = regexp.MustCompile(`^[A-Za-z0-9._:-]{1,128}$`)

type mixerHeartbeatRequest struct {
	WorkerID      string   `json:"worker_id"`
	NodeIDs       []string `json:"node_ids,omitempty"`
	ActiveRooms   []string `json:"active_rooms,omitempty"`
	Version       string   `json:"version,omitempty"`
	CapacityRooms *int     `json:"capacity_rooms,omitempty"`
}

type mixerHeartbeatResponse struct {
	Accepted            bool      `json:"accepted"`
	ServerTime          time.Time `json:"server_time"`
	HeartbeatTTLSeconds int64     `json:"heartbeat_ttl_seconds"`
	AssignedRooms       []string  `json:"assigned_rooms"`
}

type mixerListenerAssignment struct {
	Identity        string                                `json:"identity"`
	Mode            string                                `json:"mode"`
	Revision        uint64                                `json:"revision"`
	AppliedRevision uint64                                `json:"applied_revision"`
	Speakers        map[string]audiomix.SpeakerPreference `json:"speakers"`
}

type mixerRoomAssignment struct {
	ChannelID        string                    `json:"channel_id"`
	RoomName         string                    `json:"room_name"`
	NodeID           string                    `json:"node_id"`
	WSURL            string                    `json:"ws_url"`
	AudioProfile     channel.AudioProfile      `json:"audio_profile"`
	MaxUsers         int                       `json:"max_users"`
	PrioritySpeakers []string                  `json:"priority_speakers"`
	Listeners        []mixerListenerAssignment `json:"listeners"`
}

type mixerAssignmentsResponse struct {
	WorkerID    string                `json:"worker_id"`
	Generation  uint64                `json:"generation"`
	ServerTime  time.Time             `json:"server_time"`
	Assignments []mixerRoomAssignment `json:"assignments"`
}

type mixerRoomTokenRequest struct {
	WorkerID  string `json:"worker_id"`
	ChannelID string `json:"channel_id"`
	RoomName  string `json:"room_name,omitempty"`
}

type mixerRoomTokenResponse struct {
	URL             string    `json:"url"`
	Token           string    `json:"token"`
	ChannelID       string    `json:"channel_id"`
	RoomName        string    `json:"room_name"`
	NodeID          string    `json:"node_id"`
	Identity        string    `json:"identity"`
	ExpiresAt       time.Time `json:"expires_at"`
	TokenTTLSeconds int64     `json:"token_ttl_seconds"`
	ServerTime      time.Time `json:"server_time"`
}

type mixerAckRequest struct {
	WorkerID         string  `json:"worker_id"`
	RoomName         string  `json:"room_name"`
	ListenerIdentity string  `json:"listener_identity"`
	AppliedRevision  *uint64 `json:"applied_revision"`
}

type mixerAckResponse struct {
	Acknowledged    bool   `json:"acknowledged"`
	AppliedRevision uint64 `json:"applied_revision"`
	Revision        uint64 `json:"revision"`
}

func (s *Server) registerMixerInternalRoutes(mux *http.ServeMux) {
	mux.HandleFunc("POST /api/v1/internal/mixer/heartbeat", s.mixerAuth(s.handleMixerHeartbeat))
	mux.HandleFunc("GET /api/v1/internal/mixer/assignments", s.mixerAuth(s.handleMixerAssignments))
	mux.HandleFunc("POST /api/v1/internal/mixer/room-token", s.mixerAuth(s.handleMixerRoomToken))
	mux.HandleFunc("POST /api/v1/internal/mixer/ack", s.mixerAuth(s.handleMixerAck))
}

// mixerAuth fails closed unless MUMBO_MIXER_SHARED_SECRET is configured and the
// caller presents it as a Bearer token (constant-time comparison). The secret
// and Authorization header are never logged or echoed.
func (s *Server) mixerAuth(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("X-Content-Type-Options", "nosniff")
		secret := strings.TrimSpace(s.cfg.MixerSharedSecret)
		if secret == "" {
			writeError(w, http.StatusServiceUnavailable, "mixer_auth_not_configured", "internal mixer control is disabled: MUMBO_MIXER_SHARED_SECRET is not configured")
			return
		}
		if !constantTimeBearerMatch(r.Header.Get("Authorization"), secret) {
			writeError(w, http.StatusUnauthorized, "unauthorized", "valid mixer bearer credential is required")
			return
		}
		if !s.cfg.MixerEnabled {
			writeError(w, http.StatusServiceUnavailable, "mixer_disabled", "server-side audio mixing is disabled (MUMBO_MIXER_ENABLED=false)")
			return
		}
		if s.audioMix == nil {
			writeError(w, http.StatusServiceUnavailable, "mixer_disabled", "server-side audio mixing is not configured")
			return
		}
		next(w, r)
	}
}

func constantTimeBearerMatch(header, secret string) bool {
	raw := strings.TrimSpace(header)
	if len(raw) < len("bearer ") || !strings.EqualFold(raw[:len("bearer ")], "bearer ") {
		return false
	}
	provided := strings.TrimSpace(raw[len("bearer "):])
	if provided == "" {
		return false
	}
	// Hash both sides so comparison time is independent of secret length.
	a := sha256.Sum256([]byte(provided))
	b := sha256.Sum256([]byte(secret))
	return subtle.ConstantTimeCompare(a[:], b[:]) == 1
}

func validMixerWorkerID(id string) bool {
	return mixerWorkerIDPattern.MatchString(id)
}

// normalizeMixerNodeIDs validates declared ADR-0008 node IDs against the media
// node registry (or the implicit default node when no registry is wired).
func (s *Server) normalizeMixerNodeIDs(raw []string) ([]string, string, bool) {
	if len(raw) == 0 {
		raw = []string{nodes.DefaultNodeID}
	}
	if len(raw) > audiomix.MaxNodeIDsPerWorker {
		return nil, "node_ids exceeds 64 entries", false
	}
	seen := make(map[string]struct{}, len(raw))
	out := make([]string, 0, len(raw))
	for _, id := range raw {
		id = strings.TrimSpace(id)
		if id == "" || len(id) > maxMixerNodeIDLength {
			return nil, "node_ids entries must be 1..128 characters", false
		}
		if s.nodes != nil {
			if _, err := s.nodes.Get(id); err != nil {
				return nil, "unknown media node id", false
			}
		} else if id != nodes.DefaultNodeID {
			return nil, "unknown media node id", false
		}
		if _, dup := seen[id]; dup {
			continue
		}
		seen[id] = struct{}{}
		out = append(out, id)
	}
	sort.Strings(out)
	return out, "", true
}

func (s *Server) handleMixerHeartbeat(w http.ResponseWriter, r *http.Request) {
	var req mixerHeartbeatRequest
	if err := decodeJSON(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	workerID := strings.TrimSpace(req.WorkerID)
	if !validMixerWorkerID(workerID) {
		writeError(w, http.StatusBadRequest, "invalid_request", "worker_id must be 1..128 characters of [A-Za-z0-9._:-]")
		return
	}
	if len(req.ActiveRooms) > audiomix.MaxActiveRoomsReported {
		writeError(w, http.StatusBadRequest, "invalid_request", "active_rooms exceeds 4096 entries")
		return
	}
	if len(req.Version) > audiomix.MaxWorkerVersionLength {
		writeError(w, http.StatusBadRequest, "invalid_request", "version exceeds 64 characters")
		return
	}
	capacity := 0
	if req.CapacityRooms != nil {
		if *req.CapacityRooms < 0 {
			writeError(w, http.StatusBadRequest, "invalid_request", "capacity_rooms must be non-negative")
			return
		}
		capacity = *req.CapacityRooms
	}
	nodeIDs, msg, ok := s.normalizeMixerNodeIDs(req.NodeIDs)
	if !ok {
		writeError(w, http.StatusBadRequest, "invalid_node", msg)
		return
	}
	worker, err := s.audioMix.Heartbeat(audiomix.Worker{
		WorkerID:      workerID,
		NodeIDs:       nodeIDs,
		ActiveRooms:   len(req.ActiveRooms),
		Version:       strings.TrimSpace(req.Version),
		CapacityRooms: capacity,
	})
	if err != nil {
		if errors.Is(err, audiomix.ErrTooManyWorkers) {
			writeError(w, http.StatusServiceUnavailable, "mixer_capacity_exceeded", "too many mixer workers registered")
			return
		}
		writeError(w, http.StatusBadRequest, "invalid_request", "invalid heartbeat")
		return
	}
	assignments := s.computeMixerAssignments(worker, "")
	rooms := make([]string, 0, len(assignments))
	for _, a := range assignments {
		rooms = append(rooms, a.RoomName)
	}
	writeJSON(w, http.StatusOK, mixerHeartbeatResponse{
		Accepted:            true,
		ServerTime:          s.audioMix.Now(),
		HeartbeatTTLSeconds: int64(s.audioMix.HeartbeatTTL() / time.Second),
		AssignedRooms:       rooms,
	})
}

func (s *Server) handleMixerAssignments(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	workerID := strings.TrimSpace(q.Get("worker_id"))
	if !validMixerWorkerID(workerID) {
		writeError(w, http.StatusBadRequest, "invalid_request", "worker_id must be 1..128 characters of [A-Za-z0-9._:-]")
		return
	}
	waitMS := 0
	if raw := strings.TrimSpace(q.Get("wait_ms")); raw != "" {
		v, err := strconv.Atoi(raw)
		if err != nil || v < 0 || v > maxMixerWaitMS {
			writeError(w, http.StatusBadRequest, "invalid_request", "wait_ms must be an integer between 0 and 25000")
			return
		}
		waitMS = v
	}
	var since uint64
	hasSince := false
	if raw := strings.TrimSpace(q.Get("since")); raw != "" {
		v, err := strconv.ParseUint(raw, 10, 64)
		if err != nil {
			writeError(w, http.StatusBadRequest, "invalid_request", "since must be a non-negative integer generation")
			return
		}
		since = v
		hasSince = true
	}
	worker, ok := s.audioMix.HealthyWorker(workerID)
	if !ok {
		writeError(w, http.StatusConflict, "worker_not_registered", "mixer worker has no live heartbeat; POST /api/v1/internal/mixer/heartbeat first")
		return
	}
	nodeFilter := strings.TrimSpace(q.Get("node_id"))
	if nodeFilter != "" && !worker.Covers(nodeFilter) {
		writeError(w, http.StatusBadRequest, "invalid_request", "node_id is not served by this worker")
		return
	}

	if waitMS > 0 {
		wait := time.Duration(waitMS) * time.Millisecond
		rc := http.NewResponseController(w)
		if err := rc.SetWriteDeadline(time.Now().Add(wait + mixerWriteDeadlinePad)); err != nil && !errors.Is(err, http.ErrNotSupported) {
			s.logger.Debug("extend mixer long-poll write deadline failed", "error", err)
		}
		if !hasSince {
			since = s.audioMix.Generation()
		}
		s.audioMix.Wait(r.Context(), since, wait)
		if r.Context().Err() != nil {
			return
		}
		// Re-validate liveness after waiting.
		if refreshed, ok := s.audioMix.HealthyWorker(workerID); ok {
			worker = refreshed
		} else {
			writeError(w, http.StatusConflict, "worker_not_registered", "mixer worker heartbeat expired while waiting")
			return
		}
	}

	generation := s.audioMix.Generation()
	assignments := s.computeMixerAssignments(worker, nodeFilter)
	writeJSON(w, http.StatusOK, mixerAssignmentsResponse{
		WorkerID:    worker.WorkerID,
		Generation:  generation,
		ServerTime:  s.audioMix.Now(),
		Assignments: assignments,
	})
}

// mixerEligibleRoom reports whether a channel voice room may ever be mixed:
// non-E2EE and never a split live room or loopback room.
func mixerEligibleRoom(ch channel.Channel) bool {
	if channelIsE2EE(ch) {
		return false
	}
	room := ch.RoomName()
	if livekit.IsLoopbackRoom(room) || strings.HasPrefix(room, channel.DefaultLiveRoomPrefix) {
		return false
	}
	return true
}

// hasMixedListener reports whether at least one listener in the room has
// effective requested mode "mixed". Rooms with zero mixed listeners are
// skipped so mumbo-mixer never idles in all-direct rooms.
func hasMixedListener(listeners []mixerListenerAssignment) bool {
	for _, l := range listeners {
		if l.Mode == audiomix.ModeMixed {
			return true
		}
	}
	return false
}

// computeMixerAssignments returns the deterministic set of rooms owned by worker.
// Rooms with zero live non-mixer listeners requesting "mixed" are skipped.
func (s *Server) computeMixerAssignments(worker audiomix.Worker, nodeFilter string) []mixerRoomAssignment {
	out := []mixerRoomAssignment{}
	if s.channels == nil || s.audioMix == nil {
		return out
	}
	var liveByRoom map[string][]string
	var prefRooms map[string]struct{}
	if s.presence != nil {
		liveByRoom = make(map[string][]string)
		for _, p := range s.presence.ListParticipants() {
			if livekit.IsMixerIdentity(p.Identity) || p.RoomName == "" {
				continue
			}
			liveByRoom[p.RoomName] = append(liveByRoom[p.RoomName], p.Identity)
		}
	} else {
		prefRooms = s.audioMix.RoomsWithPreferences()
	}

	for _, ch := range s.channels.List() {
		if !mixerEligibleRoom(ch) {
			continue
		}
		room := ch.RoomName()
		var live []string
		if liveByRoom != nil {
			live = liveByRoom[room]
			if len(live) == 0 {
				continue
			}
		} else if _, ok := prefRooms[room]; !ok {
			continue
		}
		voiceRT, _, _, err := s.resolveChannelNodes(ch)
		if err != nil {
			continue
		}
		nodeID := voiceRT.Node.ID
		if !worker.Covers(nodeID) || (nodeFilter != "" && nodeID != nodeFilter) {
			continue
		}
		if s.audioMix.OwnerForRoom(nodeID, room) != worker.WorkerID {
			continue
		}
		listeners := s.mixerListenersForRoom(room, live)
		if !hasMixedListener(listeners) {
			continue
		}
		wsURL := strings.TrimSpace(voiceRT.Node.WSURL)
		if wsURL == "" {
			wsURL = s.cfg.LiveKitURL
		}
		out = append(out, mixerRoomAssignment{
			ChannelID:        ch.ID,
			RoomName:         room,
			NodeID:           nodeID,
			WSURL:            redactURLCredentials(wsURL),
			AudioProfile:     channel.EffectiveAudioProfile(ch.AudioProfile),
			MaxUsers:         ch.MaxUsers,
			PrioritySpeakers: []string{},
			Listeners:        listeners,
		})
	}
	sort.Slice(out, func(i, j int) bool { return out[i].RoomName < out[j].RoomName })
	return out
}

func (s *Server) mixerListenersForRoom(room string, live []string) []mixerListenerAssignment {
	prefs := s.audioMix.ListRoom(room)
	byIdentity := make(map[string]audiomix.Preference, len(prefs))
	for _, p := range prefs {
		byIdentity[p.ListenerIdentity] = p
	}
	identities := live
	if s.presence == nil {
		identities = make([]string, 0, len(prefs))
		for _, p := range prefs {
			identities = append(identities, p.ListenerIdentity)
		}
	}
	seen := make(map[string]struct{}, len(identities))
	out := make([]mixerListenerAssignment, 0, len(identities))
	for _, id := range identities {
		if _, dup := seen[id]; dup || livekit.IsMixerIdentity(id) {
			continue
		}
		seen[id] = struct{}{}
		p, ok := byIdentity[id]
		if !ok {
			p = audiomix.Preference{ListenerIdentity: id, Speakers: map[string]audiomix.SpeakerPreference{}}
		}
		speakers := p.Speakers
		if speakers == nil {
			speakers = map[string]audiomix.SpeakerPreference{}
		}
		out = append(out, mixerListenerAssignment{
			Identity:        id,
			Mode:            p.EffectiveRequestedMode(),
			Revision:        p.Revision,
			AppliedRevision: p.AppliedRevision,
			Speakers:        speakers,
		})
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Identity < out[j].Identity })
	return out
}

func (s *Server) handleMixerRoomToken(w http.ResponseWriter, r *http.Request) {
	var req mixerRoomTokenRequest
	if err := decodeJSON(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	workerID := strings.TrimSpace(req.WorkerID)
	if !validMixerWorkerID(workerID) {
		writeError(w, http.StatusBadRequest, "invalid_request", "worker_id must be 1..128 characters of [A-Za-z0-9._:-]")
		return
	}
	channelID := strings.TrimSpace(req.ChannelID)
	if channelID == "" {
		writeError(w, http.StatusBadRequest, "invalid_request", "channel_id is required")
		return
	}
	roomName := strings.TrimSpace(req.RoomName)
	if len(roomName) > maxMixerRoomNameLength {
		writeError(w, http.StatusBadRequest, "invalid_room", "room_name is too long")
		return
	}
	if livekit.IsLoopbackRoom(roomName) || strings.HasPrefix(roomName, channel.DefaultLiveRoomPrefix) {
		writeError(w, http.StatusBadRequest, "invalid_room", "mixer tokens are never issued for loopback or split live rooms")
		return
	}
	ch, err := s.channels.Get(channelID)
	if err != nil {
		if errors.Is(err, channel.ErrNotFound) {
			writeError(w, http.StatusNotFound, "channel_not_found", err.Error())
			return
		}
		s.logger.Error("lookup channel failed", "channel_id", channelID, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to look up channel")
		return
	}
	if roomName != "" && roomName != ch.RoomName() {
		writeError(w, http.StatusBadRequest, "invalid_room", "room_name does not match the channel voice room")
		return
	}
	if channelIsE2EE(ch) {
		writeError(w, http.StatusConflict, "e2ee_room_forbidden", "the server mixer never joins E2EE channels")
		return
	}
	if !mixerEligibleRoom(ch) {
		writeError(w, http.StatusBadRequest, "invalid_room", "channel room is not eligible for server-side mixing")
		return
	}
	worker, ok := s.audioMix.HealthyWorker(workerID)
	if !ok {
		writeError(w, http.StatusConflict, "worker_not_registered", "mixer worker has no live heartbeat; POST /api/v1/internal/mixer/heartbeat first")
		return
	}
	voiceRT, _, _, err := s.resolveChannelNodes(ch)
	if err != nil {
		writeNodeRegistryError(w, err)
		return
	}
	if !worker.Covers(voiceRT.Node.ID) {
		writeError(w, http.StatusConflict, "node_not_served", "mixer worker does not serve the channel's voice media node")
		return
	}
	// Exactly one worker owns a room; a second mumbo-mixer session with the same
	// identity would displace the owner on the SFU.
	if s.audioMix.OwnerForRoom(voiceRT.Node.ID, ch.RoomName()) != worker.WorkerID {
		writeError(w, http.StatusConflict, "room_not_owned", "room is assigned to a different mixer worker")
		return
	}
	if voiceRT.Minter == nil {
		writeError(w, http.StatusServiceUnavailable, "token_mint_failed", "token minter is not configured")
		return
	}
	trueVal, falseVal := true, false
	res, err := voiceRT.Minter.MintJoinToken(livekit.TokenRequest{
		Identity:          livekit.MixerIdentity,
		DisplayName:       livekit.MixerIdentity,
		RoomName:          ch.RoomName(),
		CanPublish:        &trueVal,
		CanSubscribe:      &trueVal,
		CanPublishData:    &falseVal,
		CanPublishSources: []string{"microphone"},
		Hidden:            true,
		TTL:               s.cfg.EffectiveMixerTokenTTL(),
	})
	if err != nil {
		s.logger.Error("mint mixer room token failed", "channel_id", ch.ID, "node_id", voiceRT.Node.ID, "error", "token mint error")
		writeError(w, http.StatusServiceUnavailable, "token_mint_failed", "failed to issue mixer room token")
		return
	}
	serverTime := res.IssuedAt.UTC()
	if serverTime.IsZero() {
		serverTime = time.Now().UTC()
	}
	ttlSeconds := res.TTLSeconds
	if ttlSeconds <= 0 {
		ttlSeconds = int64(s.cfg.EffectiveMixerTokenTTL() / time.Second)
	}
	expiresAt := res.ExpiresAt
	if expiresAt.IsZero() {
		expiresAt = serverTime.Add(time.Duration(ttlSeconds) * time.Second)
	}
	wsURL := strings.TrimSpace(voiceRT.Node.WSURL)
	if wsURL == "" {
		wsURL = s.cfg.LiveKitURL
	}
	// Never log, audit, or retain the raw minted JWT.
	s.eventLog.Record("mixer_room_token_issued", ch.ID, map[string]any{
		"channel_id": ch.ID,
		"room_name":  ch.RoomName(),
		"node_id":    voiceRT.Node.ID,
		"worker_id":  worker.WorkerID,
	})
	writeJSON(w, http.StatusOK, mixerRoomTokenResponse{
		URL:             redactURLCredentials(wsURL),
		Token:           res.Token,
		ChannelID:       ch.ID,
		RoomName:        ch.RoomName(),
		NodeID:          voiceRT.Node.ID,
		Identity:        livekit.MixerIdentity,
		ExpiresAt:       expiresAt,
		TokenTTLSeconds: ttlSeconds,
		ServerTime:      serverTime,
	})
}

func (s *Server) handleMixerAck(w http.ResponseWriter, r *http.Request) {
	var req mixerAckRequest
	if err := decodeJSON(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	workerID := strings.TrimSpace(req.WorkerID)
	if !validMixerWorkerID(workerID) {
		writeError(w, http.StatusBadRequest, "invalid_request", "worker_id must be 1..128 characters of [A-Za-z0-9._:-]")
		return
	}
	roomName := strings.TrimSpace(req.RoomName)
	if roomName == "" || len(roomName) > maxMixerRoomNameLength || livekit.IsLoopbackRoom(roomName) || strings.HasPrefix(roomName, channel.DefaultLiveRoomPrefix) {
		writeError(w, http.StatusBadRequest, "invalid_request", "room_name must be a channel voice room")
		return
	}
	listener := strings.TrimSpace(req.ListenerIdentity)
	if listener == "" || len(listener) > maxIdentityLength || livekit.IsMixerIdentity(listener) {
		writeError(w, http.StatusBadRequest, "invalid_request", "listener_identity must be 1..128 characters and not reserved")
		return
	}
	if req.AppliedRevision == nil {
		writeError(w, http.StatusBadRequest, "invalid_request", "applied_revision is required")
		return
	}
	worker, ok := s.audioMix.HealthyWorker(workerID)
	if !ok {
		writeError(w, http.StatusConflict, "worker_not_registered", "mixer worker has no live heartbeat; POST /api/v1/internal/mixer/heartbeat first")
		return
	}
	ch, found := s.channels.GetByRoomName(roomName)
	if !found {
		writeError(w, http.StatusNotFound, "channel_not_found", "no channel maps to room_name")
		return
	}
	voiceRT, _, _, err := s.resolveChannelNodes(ch)
	if err != nil {
		writeNodeRegistryError(w, err)
		return
	}
	if !worker.Covers(voiceRT.Node.ID) || s.audioMix.OwnerForRoom(voiceRT.Node.ID, ch.RoomName()) != worker.WorkerID {
		writeError(w, http.StatusConflict, "room_not_owned", "room is assigned to a different mixer worker")
		return
	}
	pref, err := s.audioMix.Ack(roomName, listener, *req.AppliedRevision)
	if err != nil {
		if errors.Is(err, audiomix.ErrRevisionAhead) {
			writeError(w, http.StatusBadRequest, "invalid_revision", "applied_revision exceeds the current preference revision")
			return
		}
		writeError(w, http.StatusBadRequest, "invalid_request", "invalid ack")
		return
	}
	writeJSON(w, http.StatusOK, mixerAckResponse{
		Acknowledged:    true,
		AppliedRevision: pref.AppliedRevision,
		Revision:        pref.Revision,
	})
}
