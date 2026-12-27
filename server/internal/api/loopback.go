package api

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
)

const (
	defaultLoopbackRateLimitPerMin = 20
	maxLoopbackSessions            = 10000
	loopbackSessionIDPrefix        = "lb-"
)

type loopbackSessionEntry struct {
	roomName  string
	expiresAt time.Time
}

// loopbackSessionStore tracks active ephemeral loopback session IDs to room
// names purely in memory for idempotent cleanup. Raw LiveKit JWTs are never stored.
type loopbackSessionStore struct {
	mu       sync.Mutex
	maxItems int
	now      func() time.Time
	sessions map[string]loopbackSessionEntry
}

func newLoopbackSessionStore(now func() time.Time) *loopbackSessionStore {
	if now == nil {
		now = func() time.Time { return time.Now().UTC() }
	}
	return &loopbackSessionStore{
		maxItems: maxLoopbackSessions,
		now:      now,
		sessions: make(map[string]loopbackSessionEntry),
	}
}

func (st *loopbackSessionStore) put(sessionID, roomName string, expiresAt time.Time) {
	if st == nil || sessionID == "" || roomName == "" {
		return
	}
	st.mu.Lock()
	defer st.mu.Unlock()
	now := st.now().UTC()
	st.pruneExpiredLocked(now)
	if len(st.sessions) >= st.maxItems {
		st.evictOldestLocked()
	}
	st.sessions[sessionID] = loopbackSessionEntry{
		roomName:  roomName,
		expiresAt: expiresAt.UTC(),
	}
}

func (st *loopbackSessionStore) take(sessionID string) (string, bool) {
	if st == nil || sessionID == "" {
		return "", false
	}
	st.mu.Lock()
	defer st.mu.Unlock()
	now := st.now().UTC()
	st.pruneExpiredLocked(now)
	entry, ok := st.sessions[sessionID]
	if !ok {
		return "", false
	}
	delete(st.sessions, sessionID)
	return entry.roomName, true
}

func (st *loopbackSessionStore) pruneExpiredLocked(now time.Time) {
	for id, entry := range st.sessions {
		if !entry.expiresAt.IsZero() && !now.Before(entry.expiresAt) {
			delete(st.sessions, id)
		}
	}
}

func (st *loopbackSessionStore) evictOldestLocked() {
	var oldestID string
	var oldestExp time.Time
	first := true
	for id, entry := range st.sessions {
		if first || entry.expiresAt.Before(oldestExp) {
			oldestID = id
			oldestExp = entry.expiresAt
			first = false
		}
	}
	if !first {
		delete(st.sessions, oldestID)
	}
}

// WithLoopbackRateLimiter overrides the per-IP and per-identity sliding-window
// rate limiters for POST /api/v1/loopback/session. A non-positive limitPerMin
// disables limiting.
func WithLoopbackRateLimiter(limitPerMin int, now func() time.Time) Option {
	return func(s *Server) {
		s.loopbackLimiter = newClientRateLimiter(limitPerMin, defaultRateLimitWindow, now)
		s.loopbackIdentityLimiter = newClientRateLimiter(limitPerMin, defaultRateLimitWindow, now)
		s.loopbackSessions = newLoopbackSessionStore(now)
	}
}

type createLoopbackSessionRequest struct {
	Identity    string `json:"identity"`
	DisplayName string `json:"display_name,omitempty"`
	ChannelID   string `json:"channel_id,omitempty"`
}

type loopbackSessionResponse struct {
	SessionID          string               `json:"session_id"`
	RoomName           string               `json:"room_name"`
	URL                string               `json:"url"`
	AudioProfile       channel.AudioProfile `json:"audio_profile"`
	PublisherIdentity  string               `json:"publisher_identity"`
	SubscriberIdentity string               `json:"subscriber_identity"`
	PublisherToken     string               `json:"publisher_token"`
	SubscriberToken    string               `json:"subscriber_token"`
	TokenTTLSeconds    int64                `json:"token_ttl_seconds"`
	ExpiresAt          time.Time            `json:"expires_at"`
}

func (s *Server) handleCreateLoopbackSession(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")

	if !s.cfg.ServerLoopbackEnabled {
		writeError(w, http.StatusForbidden, "loopback_disabled", "server loopback audio monitoring is disabled")
		return
	}

	var req createLoopbackSessionRequest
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

	if s.loopbackIdentityLimiter != nil && s.loopbackIdentityLimiter.max > 0 {
		allowed, retryAfter := s.loopbackIdentityLimiter.Allow("identity:" + strings.ToLower(identity))
		if !allowed {
			secs := retryAfterSeconds(retryAfter)
			w.Header().Set("Retry-After", strconv.Itoa(secs))
			s.eventLog.Record("rate_limited", "loopback_session_identity", map[string]any{
				"scope":               "loopback_session_identity",
				"method":              r.Method,
				"retry_after_seconds": secs,
			})
			if s.logger != nil {
				s.logger.Warn("rate limit exceeded", "scope", "loopback_session_identity", "retry_after_seconds", secs)
			}
			writeError(w, http.StatusTooManyRequests, "rate_limited", "too many requests; retry later")
			return
		}
	}

	audioProfile := channel.AudioProfileVoice
	if channelID := strings.TrimSpace(req.ChannelID); channelID != "" && s.channels != nil {
		if ch, err := s.channels.Get(channelID); err == nil {
			audioProfile = channel.EffectiveAudioProfile(ch.AudioProfile)
		}
	}

	pairMinter, ok := s.minter.(livekit.LoopbackTokenMinter)
	if !ok {
		s.metrics.RecordTokenMint(false)
		writeError(w, http.StatusInternalServerError, "token_mint_failed", "loopback token minter is not configured")
		return
	}

	sessionNonce, err := randomLoopbackHex(16)
	if err != nil {
		s.logger.Error("generate loopback session id failed", "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to allocate loopback session")
		return
	}
	roomNonce, err := randomLoopbackHex(12)
	if err != nil {
		s.logger.Error("generate loopback room nonce failed", "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to allocate loopback room")
		return
	}

	sessionID := loopbackSessionIDPrefix + sessionNonce
	roomName := livekit.LoopbackRoomPrefix + roomNonce

	res, err := pairMinter.MintLoopbackTokenPair(livekit.LoopbackTokenPairRequest{
		RoomName:    roomName,
		Identity:    identity,
		DisplayName: displayName,
		TTL:         livekit.DefaultLoopbackTokenTTL,
	})
	if err != nil {
		s.metrics.RecordTokenMint(false)
		switch {
		case errors.Is(err, livekit.ErrInvalidTokenRequest):
			writeError(w, http.StatusBadRequest, "invalid_identity", err.Error())
		default:
			s.logger.Error("mint loopback token pair failed", "error", err)
			writeError(w, http.StatusInternalServerError, "token_mint_failed", "failed to issue loopback token pair")
		}
		return
	}

	s.loopbackSessions.put(sessionID, res.RoomName, res.ExpiresAt)
	s.metrics.RecordTokenMint(true)

	// Never record room_name (mumbo-loopback-*), publisher_token, subscriber_token,
	// or LIVEKIT_API_SECRET in logs, event ring buffers, audit logs, or MCP outputs.
	s.eventLog.Record("loopback_session_created", sessionID, map[string]any{
		"session_id":    sessionID,
		"audio_profile": string(audioProfile),
		"ttl_seconds":   res.TTLSeconds,
		"source":        "http",
	})

	writeJSON(w, http.StatusCreated, loopbackSessionResponse{
		SessionID:          sessionID,
		RoomName:           res.RoomName,
		URL:                s.cfg.LiveKitURL,
		AudioProfile:       audioProfile,
		PublisherIdentity:  res.PublisherIdentity,
		SubscriberIdentity: res.SubscriberIdentity,
		PublisherToken:     res.PublisherToken,
		SubscriberToken:    res.SubscriberToken,
		TokenTTLSeconds:    res.TTLSeconds,
		ExpiresAt:          res.ExpiresAt,
	})
}

func (s *Server) handleDeleteLoopbackSession(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")

	sessionID := strings.TrimSpace(r.PathValue("session_id"))
	if sessionID == "" {
		writeError(w, http.StatusBadRequest, "invalid_session_id", "session_id is required")
		return
	}

	roomName, found := s.loopbackSessions.take(sessionID)
	if found && s.rooms != nil {
		ctx, cancel := context.WithTimeout(r.Context(), roomCallTimeout)
		defer cancel()
		if err := s.rooms.DeleteRoom(ctx, roomName); err != nil &&
			!errors.Is(err, livekit.ErrRoomNotFound) &&
			!livekit.IsUncreatedRoomError(err) {
			s.logger.Warn("best-effort loopback room deletion failed",
				"session_id", sessionID,
				"error", err,
			)
		}
	}

	if found {
		s.eventLog.Record("loopback_session_deleted", sessionID, map[string]any{
			"session_id": sessionID,
			"source":     "http",
		})
	}
	w.WriteHeader(http.StatusNoContent)
}

func randomLoopbackHex(numBytes int) (string, error) {
	buf := make([]byte, numBytes)
	if _, err := rand.Read(buf); err != nil {
		return "", err
	}
	return hex.EncodeToString(buf), nil
}
