package api

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net/http"
	"sort"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/mumbo-org/mumbo/server/internal/acl"
	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/presence"
)

const (
	maxLiveTitleLength          = 128
	liveStreamStatusPending     = "pending"
	liveStreamSourceWHIP        = "whip"
	liveStreamSourceScreenShare = "screen_share"
)

// whipSession retains non-secret metadata for an active channel-scoped WHIP
// ingress endpoint. Stream keys and WHIP URLs are intentionally never stored.
type whipSession struct {
	IngressID           string
	ChannelID           string
	RoomName            string
	ParticipantIdentity string
	OwnerIdentity       string
	Title               string
	Preset              string
	EnableTranscoding   bool
	HasStreamKey        bool
	Status              string
	CreatedAt           time.Time
	UpdatedAt           time.Time
	IdleExpiresAt       *time.Time
}

// LiveSessionRegistry retains non-secret metadata for active channel-scoped
// WHIP ingress endpoints shared across public handlers, admin listeners, and
// the background WHIPReaper.
type LiveSessionRegistry struct {
	mu       sync.RWMutex
	sessions map[string]whipSession
	pending  map[string]int
}

// NewLiveSessionRegistry creates an empty LiveSessionRegistry.
func NewLiveSessionRegistry() *LiveSessionRegistry {
	return &LiveSessionRegistry{
		sessions: make(map[string]whipSession),
		pending:  make(map[string]int),
	}
}

// WithLiveSessionRegistry wires a shared LiveSessionRegistry onto Server.
func WithLiveSessionRegistry(reg *LiveSessionRegistry) Option {
	return func(s *Server) {
		s.liveSessions = reg
	}
}

func (r *LiveSessionRegistry) reserve(channelID string, limit int) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	count := r.pending[channelID]
	for _, sess := range r.sessions {
		if sess.ChannelID == channelID {
			count++
		}
	}
	if count >= limit {
		return false
	}
	r.pending[channelID]++
	return true
}

func (r *LiveSessionRegistry) release(channelID string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.pending[channelID] > 0 {
		r.pending[channelID]--
		if r.pending[channelID] == 0 {
			delete(r.pending, channelID)
		}
	}
}

func (r *LiveSessionRegistry) commitReservation(sess whipSession) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.pending[sess.ChannelID] > 0 {
		r.pending[sess.ChannelID]--
		if r.pending[sess.ChannelID] == 0 {
			delete(r.pending, sess.ChannelID)
		}
	}
	r.sessions[sess.IngressID] = sess
}

func (r *LiveSessionRegistry) get(ingressID string) (whipSession, bool) {
	r.mu.RLock()
	defer r.mu.RUnlock()
	sess, ok := r.sessions[ingressID]
	return sess, ok
}

func (r *LiveSessionRegistry) delete(ingressID string) (whipSession, bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	sess, ok := r.sessions[ingressID]
	if ok {
		delete(r.sessions, ingressID)
	}
	return sess, ok
}

func (r *LiveSessionRegistry) listByChannel(channelID string) []whipSession {
	r.mu.RLock()
	defer r.mu.RUnlock()
	out := make([]whipSession, 0)
	for _, sess := range r.sessions {
		if sess.ChannelID == channelID {
			out = append(out, sess)
		}
	}
	sort.Slice(out, func(i, j int) bool {
		if !out[i].CreatedAt.Equal(out[j].CreatedAt) {
			return out[i].CreatedAt.Before(out[j].CreatedAt)
		}
		return out[i].IngressID < out[j].IngressID
	})
	return out
}

func (r *LiveSessionRegistry) listAll() []whipSession {
	r.mu.RLock()
	defer r.mu.RUnlock()
	out := make([]whipSession, 0, len(r.sessions))
	for _, sess := range r.sessions {
		out = append(out, sess)
	}
	sort.Slice(out, func(i, j int) bool {
		if !out[i].CreatedAt.Equal(out[j].CreatedAt) {
			return out[i].CreatedAt.Before(out[j].CreatedAt)
		}
		return out[i].IngressID < out[j].IngressID
	})
	return out
}

type createWHIPRequest struct {
	Title    string `json:"title,omitempty"`
	Preset   string `json:"preset,omitempty"`
	Password string `json:"password,omitempty"`
}

type createWHIPResponse struct {
	IngressID           string     `json:"ingress_id"`
	ChannelID           string     `json:"channel_id"`
	RoomName            string     `json:"room_name"`
	ParticipantIdentity string     `json:"participant_identity"`
	OwnerIdentity       string     `json:"owner_identity"`
	Title               string     `json:"title"`
	Preset              string     `json:"preset"`
	EnableTranscoding   bool       `json:"enable_transcoding"`
	WHIPURL             string     `json:"whip_url"`
	StreamKey           string     `json:"stream_key"`
	HasStreamKey        bool       `json:"has_stream_key"`
	Status              string     `json:"status"`
	CreatedAt           time.Time  `json:"created_at"`
	IdleExpiresAt       *time.Time `json:"idle_expires_at,omitempty"`
}

type channelLiveStream = presence.LiveStream

type channelLiveResponse struct {
	ChannelID            string              `json:"channel_id"`
	RoomName             string              `json:"room_name"`
	E2EEEnabled          bool                `json:"e2ee_enabled"`
	WHIPAvailable        bool                `json:"whip_available"`
	MaxConcurrentStreams int                 `json:"max_concurrent_streams"`
	ActiveCount          int                 `json:"active_count"`
	Streams              []channelLiveStream `json:"streams"`
}

type deleteWHIPResponse struct {
	IngressID string `json:"ingress_id"`
	ChannelID string `json:"channel_id"`
	RoomName  string `json:"room_name"`
	Deleted   bool   `json:"deleted"`
}

// Keep screen share source constant referenced for upcoming Track 1 integration.
var _ = liveStreamSourceScreenShare

func (s *Server) handleCreateChannelWHIP(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")

	id := strings.TrimSpace(r.PathValue("id"))
	if id == "" {
		writeError(w, http.StatusBadRequest, "invalid_channel_id", "channel id is required")
		return
	}

	authIdentity, tokenRoom, ok := s.authenticateJoinTokenWithRoom(w, r)
	if !ok {
		return
	}

	ch, err := s.channels.Get(id)
	if err != nil {
		if errors.Is(err, channel.ErrNotFound) {
			writeError(w, http.StatusNotFound, "channel_not_found", err.Error())
			return
		}
		s.logger.Error("lookup channel for WHIP failed", "channel_id", id, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to look up channel")
		return
	}

	if tokenRoom != ch.RoomName() {
		writeError(w, http.StatusForbidden, "forbidden", "join token room does not match target channel")
		return
	}

	if ch.E2EEEnabled {
		writeError(w, http.StatusConflict, "e2ee_ingress_forbidden", "cannot create WHIP ingress on an E2EE-enabled channel")
		return
	}

	if !s.enforceMessageAccessPolicy(w, r, "live_whip_create", ch.ID, authIdentity) {
		return
	}

	perms, err := s.evaluateChannelPermissions(r.Context(), ch.ID, acl.Subject{Identity: authIdentity})
	if err != nil {
		s.logger.Error("evaluate channel permissions for WHIP failed", "channel_id", ch.ID, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to evaluate channel permissions")
		return
	}
	if !perms.ScreenShare {
		writeError(w, http.StatusForbidden, "screen_share_forbidden", "screen share permission is required to start a WHIP live stream")
		return
	}

	var req createWHIPRequest
	if err := decodeJSON(w, r, &req); err != nil && !errors.Is(err, io.EOF) {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}

	title := strings.TrimSpace(req.Title)
	if utf8.RuneCountInString(title) > maxLiveTitleLength {
		writeError(w, http.StatusBadRequest, "invalid_request", fmt.Sprintf("title must be at most %d characters", maxLiveTitleLength))
		return
	}

	normalizedPreset, enableTranscoding, videoOpts, err := livekit.BuildWHIPVideoOptions(req.Preset)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_live_preset", err.Error())
		return
	}

	if ch.HasPassword {
		if err := ch.VerifyPassword(req.Password); err != nil {
			if errors.Is(err, channel.ErrPasswordRequired) {
				writeError(w, http.StatusForbidden, "channel_password_required", "channel password is required")
				return
			}
			writeError(w, http.StatusForbidden, "invalid_channel_password", "invalid channel password")
			return
		}
	}

	if s.ingress == nil {
		writeError(w, http.StatusServiceUnavailable, "ingress_unavailable", "LiveKit Ingress manager is not configured")
		return
	}
	secretCreator, ok := s.ingress.(livekit.IngressSecretCreator)
	if !ok {
		writeError(w, http.StatusServiceUnavailable, "ingress_unavailable", "LiveKit Ingress manager does not support one-time stream key creation")
		return
	}

	maxStreams := s.cfg.EffectiveLiveMaxConcurrentStreams()
	if !s.liveSessions.reserve(ch.ID, maxStreams) {
		writeError(w, http.StatusConflict, "live_stream_limit_reached", fmt.Sprintf("channel has reached the maximum of %d concurrent live streams", maxStreams))
		return
	}
	committed := false
	defer func() {
		if !committed {
			s.liveSessions.release(ch.ID)
		}
	}()

	participantIdentity := whipParticipantIdentity(authIdentity)
	ingressName := title
	if ingressName == "" {
		ingressName = ch.Name + " WHIP"
	}
	enabled := true

	ctx, cancel := context.WithTimeout(r.Context(), roomCallTimeout)
	defer cancel()
	created, err := secretCreator.CreateIngressWithSecret(ctx, livekit.CreateIngressRequest{
		InputType:           "WHIP_INPUT",
		Name:                ingressName,
		RoomName:            ch.RoomName(),
		ParticipantIdentity: participantIdentity,
		ParticipantName:     ingressName,
		EnableTranscoding:   &enableTranscoding,
		Video:               videoOpts,
		Enabled:             &enabled,
	})
	if err != nil {
		if errors.Is(err, livekit.ErrInvalidIngressRequest) {
			writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
			return
		}
		s.logger.Error("create WHIP ingress failed", "channel_id", ch.ID, "room_name", ch.RoomName())
		writeError(w, http.StatusBadGateway, "ingress_error", "failed to create WHIP ingress endpoint")
		return
	}

	whipURL := resolvePublicWHIPURL(s.cfg.IngressPublicWHIPURL, created.URL)
	now := time.Now().UTC()
	var idleExpiresAt *time.Time
	if s.cfg.LiveWHIPIdleTTL > 0 {
		exp := now.Add(s.cfg.LiveWHIPIdleTTL)
		idleExpiresAt = &exp
	}

	sess := whipSession{
		IngressID:           created.IngressID,
		ChannelID:           ch.ID,
		RoomName:            ch.RoomName(),
		ParticipantIdentity: created.ParticipantIdentity,
		OwnerIdentity:       authIdentity,
		Title:               title,
		Preset:              normalizedPreset,
		EnableTranscoding:   enableTranscoding,
		HasStreamKey:        created.HasStreamKey,
		Status:              liveStreamStatusPending,
		CreatedAt:           now,
		UpdatedAt:           now,
		IdleExpiresAt:       idleExpiresAt,
	}
	s.liveSessions.commitReservation(sess)
	committed = true

	if s.eventLog != nil {
		s.eventLog.Record("whip_ingress_created", created.IngressID, map[string]any{
			"ingress_id":     created.IngressID,
			"channel_id":     ch.ID,
			"room_name":      ch.RoomName(),
			"owner_identity": authIdentity,
			"preset":         normalizedPreset,
			"has_stream_key": created.HasStreamKey,
		})
	}

	writeJSON(w, http.StatusCreated, createWHIPResponse{
		IngressID:           created.IngressID,
		ChannelID:           ch.ID,
		RoomName:            ch.RoomName(),
		ParticipantIdentity: created.ParticipantIdentity,
		OwnerIdentity:       authIdentity,
		Title:               title,
		Preset:              normalizedPreset,
		EnableTranscoding:   enableTranscoding,
		WHIPURL:             whipURL,
		StreamKey:           created.StreamKey,
		HasStreamKey:        created.HasStreamKey,
		Status:              liveStreamStatusPending,
		CreatedAt:           now,
		IdleExpiresAt:       idleExpiresAt,
	})
}

func (s *Server) handleGetChannelLive(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")

	id := strings.TrimSpace(r.PathValue("id"))
	if id == "" {
		writeError(w, http.StatusBadRequest, "invalid_channel_id", "channel id is required")
		return
	}

	if _, _, ok := s.optionalJoinTokenIdentity(w, r); !ok {
		return
	}

	ch, err := s.channels.Get(id)
	if err != nil {
		if errors.Is(err, channel.ErrNotFound) {
			writeError(w, http.StatusNotFound, "channel_not_found", err.Error())
			return
		}
		s.logger.Error("lookup channel for live listing failed", "channel_id", id, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to look up channel")
		return
	}

	streams := s.mergedLiveStreams(ch.ID, ch.RoomName())

	writeJSON(w, http.StatusOK, channelLiveResponse{
		ChannelID:            ch.ID,
		RoomName:             ch.RoomName(),
		E2EEEnabled:          ch.E2EEEnabled,
		WHIPAvailable:        s.ingress != nil && !ch.E2EEEnabled,
		MaxConcurrentStreams: s.cfg.EffectiveLiveMaxConcurrentStreams(),
		ActiveCount:          len(streams),
		Streams:              streams,
	})
}

func (s *Server) mergedLiveStreams(channelIDFilter, roomNameFilter string) []presence.LiveStream {
	channelIDFilter = strings.TrimSpace(channelIDFilter)
	roomNameFilter = strings.TrimSpace(roomNameFilter)
	if roomNameFilter != "" && livekit.IsLoopbackRoom(roomNameFilter) {
		return []presence.LiveStream{}
	}

	byKey := make(map[string]presence.LiveStream)
	if s.presence != nil {
		for _, st := range s.presence.ListLiveStreams(roomNameFilter) {
			if livekit.IsLoopbackRoom(st.RoomName) {
				continue
			}
			if st.ChannelID == "" && s.channels != nil {
				if ch, ok := s.channels.GetByRoomName(st.RoomName); ok {
					st.ChannelID = ch.ID
				}
			}
			if st.Source == presence.LiveStreamSourceWHIP && st.IngressID != "" && s.liveSessions != nil {
				if sess, ok := s.liveSessions.get(st.IngressID); ok {
					st = mergeTrackedWithSession(st, sess)
				}
			}
			if channelIDFilter != "" && st.ChannelID != channelIDFilter {
				continue
			}
			key := st.RoomName + "\x00" + st.StreamID
			byKey[key] = st
		}
	}

	if s.liveSessions != nil {
		var sessions []whipSession
		if channelIDFilter != "" {
			sessions = s.liveSessions.listByChannel(channelIDFilter)
		} else {
			sessions = s.liveSessions.listAll()
		}
		for _, sess := range sessions {
			if livekit.IsLoopbackRoom(sess.RoomName) {
				continue
			}
			if roomNameFilter != "" && sess.RoomName != roomNameFilter {
				continue
			}
			key := sess.RoomName + "\x00" + sess.IngressID
			if _, exists := byKey[key]; exists {
				continue
			}
			byKey[key] = streamFromSession(sess)
		}
	}

	out := make([]presence.LiveStream, 0, len(byKey))
	for _, st := range byKey {
		out = append(out, st)
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].ChannelID != out[j].ChannelID {
			return out[i].ChannelID < out[j].ChannelID
		}
		var ti, tj time.Time
		if out[i].StartedAt != nil {
			ti = out[i].StartedAt.UTC()
		}
		if out[j].StartedAt != nil {
			tj = out[j].StartedAt.UTC()
		}
		if !ti.Equal(tj) {
			return ti.Before(tj)
		}
		return out[i].StreamID < out[j].StreamID
	})
	return out
}

func streamFromSession(sess whipSession) presence.LiveStream {
	enableTranscoding := sess.EnableTranscoding
	hasStreamKey := sess.HasStreamKey
	startedAt := sess.CreatedAt.UTC()
	updatedAt := sess.UpdatedAt.UTC()
	status := sess.Status
	if status == "" {
		status = liveStreamStatusPending
	}
	return presence.LiveStream{
		StreamID:            sess.IngressID,
		ChannelID:           sess.ChannelID,
		RoomName:            sess.RoomName,
		Source:              liveStreamSourceWHIP,
		IngressID:           sess.IngressID,
		ParticipantIdentity: sess.ParticipantIdentity,
		OwnerIdentity:       sess.OwnerIdentity,
		Title:               sess.Title,
		Preset:              sess.Preset,
		EnableTranscoding:   &enableTranscoding,
		Status:              status,
		HasStreamKey:        &hasStreamKey,
		HasAudio:            true,
		HasVideo:            true,
		StartedAt:           &startedAt,
		UpdatedAt:           &updatedAt,
	}
}

func mergeTrackedWithSession(st presence.LiveStream, sess whipSession) presence.LiveStream {
	if st.ChannelID == "" {
		st.ChannelID = sess.ChannelID
	}
	if st.RoomName == "" {
		st.RoomName = sess.RoomName
	}
	if st.ParticipantIdentity == "" {
		st.ParticipantIdentity = sess.ParticipantIdentity
	}
	if st.OwnerIdentity == "" {
		st.OwnerIdentity = sess.OwnerIdentity
	}
	if st.Title == "" {
		st.Title = sess.Title
	}
	if st.Preset == "" {
		st.Preset = sess.Preset
	}
	if st.EnableTranscoding == nil {
		v := sess.EnableTranscoding
		st.EnableTranscoding = &v
	}
	if st.HasStreamKey == nil {
		v := sess.HasStreamKey
		st.HasStreamKey = &v
	}
	if st.StartedAt == nil && !sess.CreatedAt.IsZero() {
		v := sess.CreatedAt.UTC()
		st.StartedAt = &v
	}
	if st.UpdatedAt == nil && !sess.UpdatedAt.IsZero() {
		v := sess.UpdatedAt.UTC()
		st.UpdatedAt = &v
	}
	return st
}

func (s *Server) handleDeleteChannelWHIP(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")

	id := strings.TrimSpace(r.PathValue("id"))
	if id == "" {
		writeError(w, http.StatusBadRequest, "invalid_channel_id", "channel id is required")
		return
	}
	ingressID := strings.TrimSpace(r.PathValue("ingressID"))
	if ingressID == "" {
		writeError(w, http.StatusBadRequest, "invalid_ingress_id", "ingress id is required")
		return
	}

	isAdmin := false
	actor := ""
	authIdentity := ""
	tokenRoom := ""

	if s.admin != nil {
		if principal, err := s.admin.Authenticate(r); err == nil {
			if !principal.Role.Allows(adminauth.RoleAdmin) {
				writeError(w, http.StatusForbidden, "forbidden", "admin role is required to delete WHIP ingress")
				return
			}
			isAdmin = true
			actor = principal.Subject
		}
	}
	if !isAdmin {
		var ok bool
		authIdentity, tokenRoom, ok = s.authenticateJoinTokenWithRoom(w, r)
		if !ok {
			return
		}
		actor = authIdentity
	}

	ch, err := s.channels.Get(id)
	if err != nil {
		if errors.Is(err, channel.ErrNotFound) {
			writeError(w, http.StatusNotFound, "channel_not_found", err.Error())
			return
		}
		s.logger.Error("lookup channel for WHIP delete failed", "channel_id", id, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to look up channel")
		return
	}

	if !isAdmin && tokenRoom != ch.RoomName() {
		writeError(w, http.StatusForbidden, "forbidden", "join token room does not match target channel")
		return
	}

	sess, ok := s.liveSessions.get(ingressID)
	if !ok || sess.ChannelID != ch.ID || sess.RoomName != ch.RoomName() {
		writeError(w, http.StatusNotFound, "ingress_not_found", "WHIP ingress not found in this channel")
		return
	}

	if !isAdmin && authIdentity != sess.OwnerIdentity {
		perms, err := s.evaluateChannelPermissions(r.Context(), ch.ID, acl.Subject{Identity: authIdentity})
		if err != nil {
			s.logger.Error("evaluate channel permissions for WHIP delete failed", "channel_id", ch.ID, "error", err)
			writeError(w, http.StatusInternalServerError, "internal_error", "failed to evaluate channel permissions")
			return
		}
		if !perms.WriteACL {
			writeError(w, http.StatusForbidden, "forbidden", "only the stream owner, channel moderator, or admin may delete this WHIP ingress")
			return
		}
	}

	if s.ingress == nil {
		writeError(w, http.StatusServiceUnavailable, "ingress_unavailable", "LiveKit Ingress manager is not configured")
		return
	}

	ctx, cancel := context.WithTimeout(r.Context(), roomCallTimeout)
	defer cancel()
	if _, err := s.ingress.DeleteIngress(ctx, ingressID); err != nil {
		if errors.Is(err, livekit.ErrIngressNotFound) {
			s.liveSessions.delete(ingressID)
			writeError(w, http.StatusNotFound, "ingress_not_found", "WHIP ingress not found")
			return
		}
		s.logger.Error("delete WHIP ingress failed", "channel_id", ch.ID, "ingress_id", ingressID)
		writeError(w, http.StatusBadGateway, "ingress_error", "failed to delete WHIP ingress endpoint")
		return
	}

	s.liveSessions.delete(ingressID)
	if s.presence != nil {
		s.presence.RemoveLiveStream(ch.RoomName(), ingressID)
	}
	if s.eventLog != nil {
		s.eventLog.Record("whip_ingress_deleted", ingressID, map[string]any{
			"ingress_id": ingressID,
			"channel_id": ch.ID,
			"room_name":  ch.RoomName(),
			"actor":      actor,
		})
	}

	writeJSON(w, http.StatusOK, deleteWHIPResponse{
		IngressID: ingressID,
		ChannelID: ch.ID,
		RoomName:  ch.RoomName(),
		Deleted:   true,
	})
}

func resolvePublicWHIPURL(publicBase, fallback string) string {
	if trimmed := strings.TrimSpace(publicBase); trimmed != "" {
		return strings.TrimRight(trimmed, "/")
	}
	return strings.TrimSpace(fallback)
}

func whipParticipantIdentity(ownerIdentity string) string {
	var b strings.Builder
	b.Grow(len(ownerIdentity))
	for _, r := range ownerIdentity {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '-' || r == '_' {
			b.WriteRune(r)
			if b.Len() >= 32 {
				break
			}
		}
	}
	safe := b.String()
	if safe == "" {
		safe = "stream"
	}
	var suffix [4]byte
	_, _ = rand.Read(suffix[:])
	return fmt.Sprintf("whip-%s-%s", safe, hex.EncodeToString(suffix[:]))
}
