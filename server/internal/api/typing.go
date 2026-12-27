package api

import (
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/message"
)

const (
	defaultTypingTTL             = 6 * time.Second
	defaultTypingRateLimitPerMin = 60
	maxTypingBuckets             = 1024
	maxTypingEntriesPerBucket    = 256
)

// WithTypingRateLimiter overrides the per-identity sliding-window limiter for
// channel and direct typing indicator endpoints. A non-positive limitPerMin
// disables limiting.
func WithTypingRateLimiter(limitPerMin int) Option {
	return func(s *Server) {
		s.typingLimiter = newClientRateLimiter(limitPerMin, defaultRateLimitWindow, nil)
	}
}

type setTypingRequest struct {
	IsTyping *bool `json:"is_typing,omitempty"`
}

type typingStatusResponse struct {
	Scope        string     `json:"scope"` // "channel" | "direct"
	ChannelID    string     `json:"channel_id,omitempty"`
	PeerIdentity string     `json:"peer_identity,omitempty"`
	Identity     string     `json:"identity"`
	IsTyping     bool       `json:"is_typing"`
	ExpiresAt    *time.Time `json:"expires_at,omitempty"`
}

// typingRegistry is a pure in-memory, mutex-protected, bounded TTL store for
// active typing indicators. It never persists state or spawns background goroutines.
type typingRegistry struct {
	mu                  sync.Mutex
	ttl                 time.Duration
	maxBuckets          int
	maxEntriesPerBucket int
	now                 func() time.Time
	channels            map[string]map[string]time.Time
	direct              map[string]map[string]time.Time
}

func newTypingRegistry() *typingRegistry {
	return &typingRegistry{
		ttl:                 defaultTypingTTL,
		maxBuckets:          maxTypingBuckets,
		maxEntriesPerBucket: maxTypingEntriesPerBucket,
		now:                 func() time.Time { return time.Now().UTC() },
		channels:            make(map[string]map[string]time.Time),
		direct:              make(map[string]map[string]time.Time),
	}
}

func directTypingPairKey(a, b string) string {
	if a <= b {
		return a + "\x00" + b
	}
	return b + "\x00" + a
}

func (r *typingRegistry) pruneBucketLocked(buckets map[string]map[string]time.Time, bucketKey string, now time.Time) {
	bucket, ok := buckets[bucketKey]
	if !ok {
		return
	}
	for id, exp := range bucket {
		if !exp.After(now) {
			delete(bucket, id)
		}
	}
	if len(bucket) == 0 {
		delete(buckets, bucketKey)
	}
}

func (r *typingRegistry) pruneAllLocked(buckets map[string]map[string]time.Time, now time.Time) {
	for bucketKey, bucket := range buckets {
		for id, exp := range bucket {
			if !exp.After(now) {
				delete(bucket, id)
			}
		}
		if len(bucket) == 0 {
			delete(buckets, bucketKey)
		}
	}
}

func (r *typingRegistry) setTypingLocked(buckets map[string]map[string]time.Time, bucketKey, identity string, isTyping bool, now time.Time) (*time.Time, bool) {
	r.pruneBucketLocked(buckets, bucketKey, now)

	if !isTyping {
		bucket, ok := buckets[bucketKey]
		if !ok {
			return nil, false
		}
		exp, exists := bucket[identity]
		if !exists {
			return nil, false
		}
		delete(bucket, identity)
		if len(bucket) == 0 {
			delete(buckets, bucketKey)
		}
		return nil, exp.After(now)
	}

	bucket, ok := buckets[bucketKey]
	if !ok {
		if len(buckets) >= r.maxBuckets {
			r.pruneAllLocked(buckets, now)
			if len(buckets) >= r.maxBuckets {
				return nil, false
			}
		}
		bucket = make(map[string]time.Time)
		buckets[bucketKey] = bucket
	}
	if _, exists := bucket[identity]; !exists && len(bucket) >= r.maxEntriesPerBucket {
		return nil, false
	}

	exp := now.Add(r.ttl)
	bucket[identity] = exp
	return &exp, true
}

func (r *typingRegistry) setChannelTyping(channelID, identity string, isTyping bool, now time.Time) (*time.Time, bool) {
	if r == nil {
		return nil, false
	}
	chID := strings.TrimSpace(channelID)
	id := strings.TrimSpace(identity)
	if chID == "" || id == "" {
		return nil, false
	}
	if now.IsZero() {
		now = r.now()
	} else {
		now = now.UTC()
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.setTypingLocked(r.channels, chID, id, isTyping, now)
}

func (r *typingRegistry) clearChannelTyping(channelID, identity string) bool {
	if r == nil {
		return false
	}
	_, changed := r.setChannelTyping(channelID, identity, false, r.now())
	return changed
}

func (r *typingRegistry) setDirectTyping(senderIdentity, peerIdentity string, isTyping bool, now time.Time) (*time.Time, bool) {
	if r == nil {
		return nil, false
	}
	sender := strings.TrimSpace(senderIdentity)
	peer := strings.TrimSpace(peerIdentity)
	if sender == "" || peer == "" || sender == peer {
		return nil, false
	}
	if now.IsZero() {
		now = r.now()
	} else {
		now = now.UTC()
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.setTypingLocked(r.direct, directTypingPairKey(sender, peer), sender, isTyping, now)
}

func (r *typingRegistry) clearDirectTyping(senderIdentity, peerIdentity string) bool {
	if r == nil {
		return false
	}
	_, changed := r.setDirectTyping(senderIdentity, peerIdentity, false, r.now())
	return changed
}

func decodeSetTypingRequest(w http.ResponseWriter, r *http.Request) (bool, error) {
	if r.Body == nil || r.Body == http.NoBody {
		return true, nil
	}
	r.Body = http.MaxBytesReader(w, r.Body, maxJSONBodyBytes)
	dec := json.NewDecoder(r.Body)
	dec.DisallowUnknownFields()

	var req setTypingRequest
	if err := dec.Decode(&req); err != nil {
		if errors.Is(err, io.EOF) {
			return true, nil
		}
		return false, err
	}
	if err := dec.Decode(&struct{}{}); !errors.Is(err, io.EOF) {
		return false, errors.New("request body must contain a single JSON object")
	}
	if req.IsTyping == nil {
		return true, nil
	}
	return *req.IsTyping, nil
}

func (s *Server) checkTypingRateLimit(w http.ResponseWriter, r *http.Request, scope, authIdentity string) bool {
	if s.typingLimiter == nil || s.typingLimiter.max <= 0 {
		return true
	}
	key := strings.TrimSpace(authIdentity)
	if key == "" {
		key = adminauth.ClientIP(r, s.cfg.TrustedProxies)
	}
	allowed, retryAfter := s.typingLimiter.Allow(key)
	if allowed {
		return true
	}
	secs := retryAfterSeconds(retryAfter)
	w.Header().Set("Retry-After", strconv.Itoa(secs))
	// Never log DM typing rate-limit details to eventLog, auditStore, or slog.
	if scope != "direct_typing" {
		if s.eventLog != nil {
			s.eventLog.Record("rate_limited", scope, map[string]any{
				"scope":               scope,
				"method":              r.Method,
				"retry_after_seconds": secs,
			})
		}
		if s.logger != nil {
			s.logger.Warn("typing rate limit exceeded", "scope", scope, "retry_after_seconds", secs)
		}
	}
	writeError(w, http.StatusTooManyRequests, "rate_limited", "too many typing indicator updates; retry later")
	return false
}

func (s *Server) handleSetChannelTyping(w http.ResponseWriter, r *http.Request) {
	channelID := strings.TrimSpace(r.PathValue("id"))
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

	authIdentity, tokenRoom, ok := s.authenticateJoinTokenWithRoom(w, r)
	if !ok {
		return
	}
	if !s.enforceMessageAccessPolicy(w, r, string(message.ScopeChannel), ch.ID, authIdentity) {
		return
	}
	if !s.requireChannelContentAccess(w, r, s.newChannelViewer(r, authIdentity, tokenRoom), ch, true) {
		return
	}

	isTyping, err := decodeSetTypingRequest(w, r)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if !s.checkTypingRateLimit(w, r, "channel_typing", authIdentity) {
		return
	}

	now := time.Now().UTC()
	expiresAt, changed := s.typing.setChannelTyping(ch.ID, authIdentity, isTyping, now)
	if changed {
		rp := s.resolveReaderProfile(r.Context(), authIdentity, nil)
		s.publicEvents.PublishChannelTypingUpdated(ch.ID, ch.RoomName(), authIdentity, isTyping, expiresAt, rp)
	}
	writeJSON(w, http.StatusOK, typingStatusResponse{
		Scope:     "channel",
		ChannelID: ch.ID,
		Identity:  authIdentity,
		IsTyping:  isTyping,
		ExpiresAt: expiresAt,
	})
}

func (s *Server) handleSetDirectTyping(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	peerIdentity := strings.TrimSpace(r.PathValue("identity"))
	if peerIdentity == "" {
		writeError(w, http.StatusBadRequest, "invalid_identity", "peer identity is required")
		return
	}

	authIdentity, ok := s.authenticateDirectMessageCaller(w, r)
	if !ok {
		return
	}
	if peerIdentity == authIdentity {
		writeError(w, http.StatusBadRequest, "invalid_identity", "cannot send typing indicator to yourself")
		return
	}
	if !verifyDirectMessageAccess(w, r, authIdentity, peerIdentity, "") {
		return
	}
	if !s.enforceMessageAccessPolicy(w, r, string(message.ScopeDirect), "direct", authIdentity) {
		return
	}

	isTyping, err := decodeSetTypingRequest(w, r)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if !s.checkTypingRateLimit(w, r, "direct_typing", authIdentity) {
		return
	}

	// Strictly ephemeral and private: never log DM typing state or peer identities
	// to eventLog, auditStore, or slog.
	now := time.Now().UTC()
	expiresAt, changed := s.typing.setDirectTyping(authIdentity, peerIdentity, isTyping, now)
	if changed {
		rp := s.resolveReaderProfile(r.Context(), authIdentity, nil)
		s.publicEvents.PublishDirectTypingUpdated(authIdentity, peerIdentity, isTyping, expiresAt, rp)
	}
	writeJSON(w, http.StatusOK, typingStatusResponse{
		Scope:        "direct",
		PeerIdentity: peerIdentity,
		Identity:     authIdentity,
		IsTyping:     isTyping,
		ExpiresAt:    expiresAt,
	})
}
