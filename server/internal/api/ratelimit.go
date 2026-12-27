package api

import (
	"math"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/adminauth"
)

const (
	defaultRateLimitWindow     = time.Minute
	defaultRateLimitMaxBuckets = 4096
)

// clientRateLimiter enforces a thread-safe, bounded-memory per-IP sliding-window
// request limit. A nil limiter or max <= 0 disables limiting.
type clientRateLimiter struct {
	mu         sync.Mutex
	max        int
	window     time.Duration
	maxBuckets int
	now        func() time.Time
	attempts   map[string][]time.Time
}

func newClientRateLimiter(maxPerWindow int, window time.Duration, now func() time.Time) *clientRateLimiter {
	return newClientRateLimiterWithMaxBuckets(maxPerWindow, window, defaultRateLimitMaxBuckets, now)
}

func newClientRateLimiterWithMaxBuckets(maxPerWindow int, window time.Duration, maxBuckets int, now func() time.Time) *clientRateLimiter {
	if window <= 0 {
		window = defaultRateLimitWindow
	}
	if maxBuckets <= 0 {
		maxBuckets = defaultRateLimitMaxBuckets
	}
	if now == nil {
		now = time.Now
	}
	return &clientRateLimiter{
		max:        maxPerWindow,
		window:     window,
		maxBuckets: maxBuckets,
		now:        now,
		attempts:   make(map[string][]time.Time),
	}
}

// Allow records a request for key and reports whether it is permitted.
// When denied, retryAfter indicates how long the caller should wait.
func (l *clientRateLimiter) Allow(key string) (bool, time.Duration) {
	if l == nil || l.max <= 0 {
		return true, 0
	}
	key = strings.TrimSpace(key)
	if key == "" {
		key = "unknown"
	}

	l.mu.Lock()
	defer l.mu.Unlock()

	now := l.now()
	cutoff := now.Add(-l.window)

	if len(l.attempts) >= l.maxBuckets {
		l.pruneExpiredLocked(cutoff)
	}

	recent := pruneTimestamps(l.attempts[key], cutoff)
	if len(recent) >= l.max {
		l.attempts[key] = recent
		retryAfter := recent[0].Add(l.window).Sub(now)
		if retryAfter < time.Second {
			retryAfter = time.Second
		}
		return false, retryAfter
	}

	if _, exists := l.attempts[key]; !exists && len(l.attempts) >= l.maxBuckets {
		// Evict the bucket with the oldest most-recent attempt to bound memory.
		l.evictOldestLocked()
	}

	l.attempts[key] = append(recent, now)
	return true, 0
}

func (l *clientRateLimiter) bucketCount() int {
	if l == nil {
		return 0
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	return len(l.attempts)
}

func (l *clientRateLimiter) pruneExpiredLocked(cutoff time.Time) {
	for k, ts := range l.attempts {
		kept := pruneTimestamps(ts, cutoff)
		if len(kept) == 0 {
			delete(l.attempts, k)
		} else {
			l.attempts[k] = kept
		}
	}
}

func (l *clientRateLimiter) evictOldestLocked() {
	var oldestKey string
	var oldestTime time.Time
	first := true
	for k, ts := range l.attempts {
		if len(ts) == 0 {
			delete(l.attempts, k)
			return
		}
		last := ts[len(ts)-1]
		if first || last.Before(oldestTime) {
			oldestKey = k
			oldestTime = last
			first = false
		}
	}
	if !first {
		delete(l.attempts, oldestKey)
	}
}

func pruneTimestamps(ts []time.Time, cutoff time.Time) []time.Time {
	keep := 0
	for _, t := range ts {
		if t.After(cutoff) {
			ts[keep] = t
			keep++
		}
	}
	return ts[:keep]
}

func retryAfterSeconds(d time.Duration) int {
	seconds := int(math.Ceil(d.Seconds()))
	if seconds < 1 {
		return 1
	}
	return seconds
}

func (s *Server) rateLimitMiddleware(scope string, limiter *clientRateLimiter, next http.HandlerFunc) http.HandlerFunc {
	if limiter == nil || limiter.max <= 0 {
		return next
	}
	return func(w http.ResponseWriter, r *http.Request) {
		clientIP := adminauth.ClientIP(r, s.cfg.TrustedProxies)
		allowed, retryAfter := limiter.Allow(clientIP)
		if !allowed {
			secs := retryAfterSeconds(retryAfter)
			w.Header().Set("Retry-After", strconv.Itoa(secs))
			s.eventLog.Record("rate_limited", scope, map[string]any{
				"scope":               scope,
				"method":              r.Method,
				"retry_after_seconds": secs,
			})
			if s.logger != nil {
				s.logger.Warn("rate limit exceeded", "scope", scope, "retry_after_seconds", secs)
			}
			writeError(w, http.StatusTooManyRequests, "rate_limited", "too many requests; retry later")
			return
		}
		next(w, r)
	}
}
