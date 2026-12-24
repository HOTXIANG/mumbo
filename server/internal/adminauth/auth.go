package adminauth

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"strings"
	"sync"
	"time"
)

const (
	// SessionCookieName is the opaque HttpOnly cookie issued for admin browser sessions.
	SessionCookieName = "mumbo_admin_session"
	// CSRFHeaderName is the request header required on mutating cookie-authenticated requests.
	CSRFHeaderName = "X-CSRF-Token"
	// DefaultSubject is the principal subject assigned to bootstrap-token sessions.
	DefaultSubject = "bootstrap-admin"
	// DefaultSessionTTL is the default lifetime for an admin session.
	DefaultSessionTTL = 12 * time.Hour
	// DefaultCookiePath is the default cookie path used on a dedicated admin listener.
	DefaultCookiePath = "/"
	// SharedCookiePath is the cookie path used when admin routes share the main server mux.
	SharedCookiePath = "/api/v1/admin"
	// DefaultRateLimitMaxAttempts is the default maximum login attempts per IP per window.
	DefaultRateLimitMaxAttempts = 10
	// DefaultRateLimitWindow is the default sliding window for per-IP login rate limiting.
	DefaultRateLimitWindow = time.Minute
	// DefaultRateLimitMaxBuckets caps tracked client IP entries in memory.
	DefaultRateLimitMaxBuckets = 4096

	opaqueTokenBytes = 32
)

// Role represents a 3-tier operator RBAC role.
type Role string

const (
	// RoleViewer grants read-only access to redacted operational status and config.
	RoleViewer Role = "viewer"
	// RoleModerator grants viewer access plus future moderation actions.
	RoleModerator Role = "moderator"
	// RoleAdmin grants full administrative control.
	RoleAdmin Role = "admin"
)

func roleRank(r Role) int {
	switch r {
	case RoleViewer:
		return 1
	case RoleModerator:
		return 2
	case RoleAdmin:
		return 3
	default:
		return 0
	}
}

// Valid reports whether r is a recognized RBAC role.
func (r Role) Valid() bool {
	return roleRank(r) > 0
}

// Allows reports whether r satisfies the required minimum role.
func (r Role) Allows(required Role) bool {
	got := roleRank(r)
	need := roleRank(required)
	return got > 0 && need > 0 && got >= need
}

// AuthMethod describes how an admin request was authenticated.
type AuthMethod string

const (
	// AuthMethodSession indicates authentication via the opaque HttpOnly session cookie.
	AuthMethodSession AuthMethod = "session"
	// AuthMethodBearer indicates authentication via Authorization: Bearer <token>.
	AuthMethodBearer AuthMethod = "bearer"
)

// Session is an opaque server-side operator session.
type Session struct {
	ID         string
	Subject    string
	Role       Role
	CSRFToken  string
	AuthMethod AuthMethod
	CreatedAt  time.Time
	ExpiresAt  time.Time
}

// Principal describes the authenticated operator attached to request context.
type Principal struct {
	Subject    string
	Role       Role
	AuthMethod AuthMethod
	CSRFToken  string
	ExpiresAt  time.Time
}

// SessionStore persists opaque server-side admin sessions. Implementations may
// back sessions with memory, Redis, SQLite, or PostgreSQL without changing HTTP
// contracts.
type SessionStore interface {
	Create(ctx context.Context, session Session) error
	Get(ctx context.Context, sessionID string) (Session, bool, error)
	Delete(ctx context.Context, sessionID string) error
}

// Sentinel errors returned by adminauth operations.
var (
	ErrInvalidCredentials = errors.New("invalid admin credentials")
	ErrUnauthenticated    = errors.New("authentication required")
	ErrForbidden          = errors.New("insufficient role")
	ErrForbiddenOrigin    = errors.New("origin header is not allowed")
	ErrInvalidCSRF        = errors.New("missing or invalid CSRF token")
	ErrRateLimited        = errors.New("too many login attempts")
)

// RateLimitError wraps ErrRateLimited with the suggested Retry-After duration.
type RateLimitError struct {
	RetryAfter time.Duration
}

func (e *RateLimitError) Error() string {
	return ErrRateLimited.Error()
}

func (e *RateLimitError) Unwrap() error {
	return ErrRateLimited
}

// MemorySessionStore is a thread-safe in-memory SessionStore keyed by SHA-256
// hashes of opaque session tokens.
type MemorySessionStore struct {
	mu       sync.Mutex
	now      func() time.Time
	sessions map[string]Session
}

// NewMemorySessionStore returns an in-memory SessionStore using time.Now.
func NewMemorySessionStore() *MemorySessionStore {
	return NewMemorySessionStoreWithClock(time.Now)
}

// NewMemorySessionStoreWithClock returns an in-memory SessionStore with a custom clock.
func NewMemorySessionStoreWithClock(now func() time.Time) *MemorySessionStore {
	if now == nil {
		now = time.Now
	}
	return &MemorySessionStore{
		now:      now,
		sessions: make(map[string]Session),
	}
}

// Create stores a new session record keyed by the SHA-256 hash of its ID.
func (s *MemorySessionStore) Create(_ context.Context, session Session) error {
	if strings.TrimSpace(session.ID) == "" {
		return errors.New("session id must not be empty")
	}
	if !session.Role.Valid() {
		return fmt.Errorf("invalid session role %q", session.Role)
	}
	if session.ExpiresAt.IsZero() {
		return errors.New("session expires_at must not be zero")
	}

	key := hashToken(session.ID)
	s.mu.Lock()
	defer s.mu.Unlock()
	s.purgeLocked(s.now())
	// Do not retain raw opaque token in the map value beyond lookup hash.
	stored := session
	stored.ID = ""
	s.sessions[key] = stored
	return nil
}

// Get retrieves an unexpired session by opaque ID.
func (s *MemorySessionStore) Get(_ context.Context, sessionID string) (Session, bool, error) {
	if strings.TrimSpace(sessionID) == "" {
		return Session{}, false, nil
	}
	key := hashToken(sessionID)
	now := s.now()

	s.mu.Lock()
	defer s.mu.Unlock()
	sess, ok := s.sessions[key]
	if !ok {
		return Session{}, false, nil
	}
	if !now.Before(sess.ExpiresAt) {
		delete(s.sessions, key)
		return Session{}, false, nil
	}
	return sess, true, nil
}

// Delete removes a session by opaque ID if present.
func (s *MemorySessionStore) Delete(_ context.Context, sessionID string) error {
	if strings.TrimSpace(sessionID) == "" {
		return nil
	}
	key := hashToken(sessionID)
	s.mu.Lock()
	defer s.mu.Unlock()
	delete(s.sessions, key)
	return nil
}

func (s *MemorySessionStore) purgeLocked(now time.Time) {
	for k, sess := range s.sessions {
		if !now.Before(sess.ExpiresAt) {
			delete(s.sessions, k)
		}
	}
}

// LoginRateLimiter enforces a per-IP sliding-window limit on login attempts.
type LoginRateLimiter struct {
	mu         sync.Mutex
	max        int
	window     time.Duration
	maxBuckets int
	now        func() time.Time
	attempts   map[string][]time.Time
}

// NewLoginRateLimiter returns a per-IP sliding-window login rate limiter.
func NewLoginRateLimiter(maxAttempts int, window time.Duration, now func() time.Time) *LoginRateLimiter {
	if maxAttempts <= 0 {
		maxAttempts = DefaultRateLimitMaxAttempts
	}
	if window <= 0 {
		window = DefaultRateLimitWindow
	}
	if now == nil {
		now = time.Now
	}
	return &LoginRateLimiter{
		max:        maxAttempts,
		window:     window,
		maxBuckets: DefaultRateLimitMaxBuckets,
		now:        now,
		attempts:   make(map[string][]time.Time),
	}
}

// Allow records a login attempt for key and reports whether it is permitted.
// When denied, retryAfter indicates how long the caller should wait.
func (l *LoginRateLimiter) Allow(key string) (bool, time.Duration) {
	if l == nil {
		return true, 0
	}
	key = strings.TrimSpace(key)
	if key == "" {
		key = "unknown"
	}

	now := l.now()
	cutoff := now.Add(-l.window)

	l.mu.Lock()
	defer l.mu.Unlock()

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

func (l *LoginRateLimiter) pruneExpiredLocked(cutoff time.Time) {
	for k, ts := range l.attempts {
		kept := pruneTimestamps(ts, cutoff)
		if len(kept) == 0 {
			delete(l.attempts, k)
		} else {
			l.attempts[k] = kept
		}
	}
}

func (l *LoginRateLimiter) evictOldestLocked() {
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

// Options configures a Service instance.
type Options struct {
	BootstrapToken string
	Store          SessionStore
	Limiter        *LoginRateLimiter
	TrustedProxies []netip.Prefix
	SessionTTL     time.Duration
	CookiePath     string
	CookieSecure   bool
	Clock          func() time.Time
}

// Service implements fail-closed bootstrap authentication, opaque sessions,
// constant-time bearer auth, CSRF/Origin checks, login rate limiting, and RBAC.
type Service struct {
	bootstrapToken string
	store          SessionStore
	limiter        *LoginRateLimiter
	trustedProxies []netip.Prefix
	sessionTTL     time.Duration
	cookiePath     string
	cookieSecure   bool
	now            func() time.Time
}

// NewService constructs an adminauth Service. It fails if bootstrapToken is empty.
func NewService(opts Options) (*Service, error) {
	token := strings.TrimSpace(opts.BootstrapToken)
	if token == "" {
		return nil, errors.New("admin bootstrap token must not be empty")
	}

	now := opts.Clock
	if now == nil {
		now = time.Now
	}

	store := opts.Store
	if store == nil {
		store = NewMemorySessionStoreWithClock(now)
	}

	limiter := opts.Limiter
	if limiter == nil {
		limiter = NewLoginRateLimiter(DefaultRateLimitMaxAttempts, DefaultRateLimitWindow, now)
	}

	ttl := opts.SessionTTL
	if ttl <= 0 {
		ttl = DefaultSessionTTL
	}

	cookiePath := strings.TrimSpace(opts.CookiePath)
	if cookiePath == "" {
		cookiePath = DefaultCookiePath
	}

	proxies := make([]netip.Prefix, len(opts.TrustedProxies))
	for i, p := range opts.TrustedProxies {
		proxies[i] = p.Masked()
	}

	return &Service{
		bootstrapToken: token,
		store:          store,
		limiter:        limiter,
		trustedProxies: proxies,
		sessionTTL:     ttl,
		cookiePath:     cookiePath,
		cookieSecure:   opts.CookieSecure,
		now:            now,
	}, nil
}

// CookiePath returns the configured path attribute for session cookies.
func (s *Service) CookiePath() string {
	return s.cookiePath
}

// CookieSecure reports whether session cookies always set the Secure attribute.
func (s *Service) CookieSecure() bool {
	return s.cookieSecure
}

// TrustedProxies returns a copy of the configured trusted proxy CIDRs.
func (s *Service) TrustedProxies() []netip.Prefix {
	out := make([]netip.Prefix, len(s.trustedProxies))
	copy(out, s.trustedProxies)
	return out
}

// Login validates the bootstrap token (subject to per-IP rate limiting) and
// creates a new opaque session in the configured SessionStore.
func (s *Service) Login(ctx context.Context, r *http.Request, token string) (Session, error) {
	ip := ClientIP(r, s.trustedProxies)
	if allowed, retryAfter := s.limiter.Allow(ip); !allowed {
		return Session{}, &RateLimitError{RetryAfter: retryAfter}
	}

	if !ConstantTimeTokenEqual(strings.TrimSpace(token), s.bootstrapToken) {
		return Session{}, ErrInvalidCredentials
	}

	sessionID, err := generateOpaqueToken(opaqueTokenBytes)
	if err != nil {
		return Session{}, fmt.Errorf("generate session token: %w", err)
	}
	csrfToken, err := generateOpaqueToken(opaqueTokenBytes)
	if err != nil {
		return Session{}, fmt.Errorf("generate csrf token: %w", err)
	}

	now := s.now().UTC()
	sess := Session{
		ID:         sessionID,
		Subject:    DefaultSubject,
		Role:       RoleAdmin,
		CSRFToken:  csrfToken,
		AuthMethod: AuthMethodSession,
		CreatedAt:  now,
		ExpiresAt:  now.Add(s.sessionTTL),
	}
	if err := s.store.Create(ctx, sess); err != nil {
		return Session{}, fmt.Errorf("store session: %w", err)
	}
	return sess, nil
}

// Logout deletes the current session cookie from SessionStore when present.
func (s *Service) Logout(ctx context.Context, r *http.Request) error {
	c, err := r.Cookie(SessionCookieName)
	if err != nil || strings.TrimSpace(c.Value) == "" {
		return nil
	}
	return s.store.Delete(ctx, c.Value)
}

// Authenticate resolves the request principal via either Authorization: Bearer
// or the mumbo_admin_session HttpOnly cookie.
func (s *Service) Authenticate(r *http.Request) (Principal, error) {
	if authHeader := strings.TrimSpace(r.Header.Get("Authorization")); authHeader != "" {
		if !CheckBearerToken(authHeader, s.bootstrapToken) {
			return Principal{}, ErrUnauthenticated
		}
		return Principal{
			Subject:    DefaultSubject,
			Role:       RoleAdmin,
			AuthMethod: AuthMethodBearer,
		}, nil
	}

	c, err := r.Cookie(SessionCookieName)
	if err != nil || strings.TrimSpace(c.Value) == "" {
		return Principal{}, ErrUnauthenticated
	}

	sess, ok, err := s.store.Get(r.Context(), c.Value)
	if err != nil {
		return Principal{}, err
	}
	if !ok {
		return Principal{}, ErrUnauthenticated
	}

	return Principal{
		Subject:    sess.Subject,
		Role:       sess.Role,
		AuthMethod: AuthMethodSession,
		CSRFToken:  sess.CSRFToken,
		ExpiresAt:  sess.ExpiresAt,
	}, nil
}

// ValidateMutationSecurity enforces Origin and X-CSRF-Token checks on mutating
// cookie-authenticated requests. Bearer-authenticated requests bypass CSRF.
func (s *Service) ValidateMutationSecurity(r *http.Request, principal Principal) error {
	if principal.AuthMethod != AuthMethodSession {
		return nil
	}
	if isSafeMethod(r.Method) {
		return nil
	}
	if !IsAllowedOrigin(r.Header.Get("Origin"), r.Host) {
		return ErrForbiddenOrigin
	}
	gotCSRF := strings.TrimSpace(r.Header.Get(CSRFHeaderName))
	if !ConstantTimeTokenEqual(gotCSRF, principal.CSRFToken) {
		return ErrInvalidCSRF
	}
	return nil
}

// RequireRole protects next with authentication, cookie CSRF/Origin validation
// for mutating methods, and 3-tier RBAC authorization.
func (s *Service) RequireRole(minRole Role, next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		principal, err := s.Authenticate(r)
		if err != nil {
			if errors.Is(err, ErrUnauthenticated) {
				WriteError(w, http.StatusUnauthorized, "unauthorized", "authentication required")
				return
			}
			WriteError(w, http.StatusInternalServerError, "internal_error", "authentication check failed")
			return
		}

		if err := s.ValidateMutationSecurity(r, principal); err != nil {
			switch {
			case errors.Is(err, ErrForbiddenOrigin):
				WriteError(w, http.StatusForbidden, "forbidden_origin", "Origin header is not allowed")
			case errors.Is(err, ErrInvalidCSRF):
				WriteError(w, http.StatusForbidden, "invalid_csrf_token", "missing or invalid X-CSRF-Token header")
			default:
				WriteError(w, http.StatusForbidden, "forbidden", "request rejected")
			}
			return
		}

		if !principal.Role.Allows(minRole) {
			WriteError(w, http.StatusForbidden, "forbidden", "insufficient role for this operation")
			return
		}

		ctx := context.WithValue(r.Context(), principalContextKey{}, principal)
		next.ServeHTTP(w, r.WithContext(ctx))
	})
}

// SetSessionCookie writes the opaque HttpOnly SameSite=Strict admin session cookie.
func (s *Service) SetSessionCookie(w http.ResponseWriter, r *http.Request, sessionID string, expiresAt time.Time) {
	maxAge := int(time.Until(expiresAt).Seconds())
	if maxAge < 0 {
		maxAge = 0
	}
	http.SetCookie(w, &http.Cookie{
		Name:     SessionCookieName,
		Value:    sessionID,
		Path:     s.cookiePath,
		Expires:  expiresAt.UTC(),
		MaxAge:   maxAge,
		HttpOnly: true,
		Secure:   s.cookieSecure || r.TLS != nil,
		SameSite: http.SameSiteStrictMode,
	})
}

// ClearSessionCookie expires the admin session cookie on the client.
func (s *Service) ClearSessionCookie(w http.ResponseWriter, r *http.Request) {
	http.SetCookie(w, &http.Cookie{
		Name:     SessionCookieName,
		Value:    "",
		Path:     s.cookiePath,
		Expires:  time.Unix(0, 0).UTC(),
		MaxAge:   -1,
		HttpOnly: true,
		Secure:   s.cookieSecure || r.TLS != nil,
		SameSite: http.SameSiteStrictMode,
	})
}

type principalContextKey struct{}

// PrincipalFromContext retrieves the authenticated Principal stored by RequireRole.
func PrincipalFromContext(ctx context.Context) (Principal, bool) {
	p, ok := ctx.Value(principalContextKey{}).(Principal)
	return p, ok
}

// CheckBearerToken verifies an Authorization: Bearer header against expected
// using constant-time comparison.
func CheckBearerToken(header, expected string) bool {
	header = strings.TrimSpace(header)
	expected = strings.TrimSpace(expected)
	if expected == "" || len(header) < 7 || !strings.EqualFold(header[:7], "bearer ") {
		return false
	}
	got := strings.TrimSpace(header[7:])
	return ConstantTimeTokenEqual(got, expected)
}

// ConstantTimeTokenEqual compares two non-empty secret strings via SHA-256
// digests and subtle.ConstantTimeCompare so neither content nor length leaks.
func ConstantTimeTokenEqual(got, expected string) bool {
	if got == "" || expected == "" {
		return false
	}
	gotHash := sha256.Sum256([]byte(got))
	expectedHash := sha256.Sum256([]byte(expected))
	return subtle.ConstantTimeCompare(gotHash[:], expectedHash[:]) == 1
}

// IsAllowedOrigin validates an Origin header against loopback hosts or the
// request Host. Empty Origin headers are permitted (non-browser clients).
func IsAllowedOrigin(origin, requestHost string) bool {
	origin = strings.TrimSpace(origin)
	if origin == "" {
		return true
	}
	u, err := url.Parse(origin)
	if err != nil {
		return false
	}
	if u.Scheme != "http" && u.Scheme != "https" {
		return false
	}
	if reqHost := strings.TrimSpace(requestHost); reqHost != "" && strings.EqualFold(u.Host, reqHost) {
		return true
	}
	host := strings.ToLower(u.Hostname())
	return host == "localhost" || host == "127.0.0.1" || host == "::1"
}

// ClientIP extracts the effective client IP address for rate limiting.
// Forwarded headers (X-Forwarded-For, X-Real-IP) are ignored unless the direct
// remote peer matches trustedProxies.
func ClientIP(r *http.Request, trustedProxies []netip.Prefix) string {
	remoteHost := strings.TrimSpace(r.RemoteAddr)
	if host, _, err := net.SplitHostPort(remoteHost); err == nil {
		remoteHost = host
	}
	remoteAddr, err := netip.ParseAddr(remoteHost)
	if err != nil {
		return remoteHost
	}
	remoteAddr = remoteAddr.Unmap()

	if !isTrustedProxy(remoteAddr, trustedProxies) {
		return remoteAddr.String()
	}

	if xff := strings.TrimSpace(r.Header.Get("X-Forwarded-For")); xff != "" {
		parts := strings.Split(xff, ",")
		var lastValid netip.Addr
		for i := len(parts) - 1; i >= 0; i-- {
			candidate := strings.TrimSpace(parts[i])
			if candidate == "" {
				continue
			}
			addr, err := netip.ParseAddr(candidate)
			if err != nil {
				break
			}
			addr = addr.Unmap()
			lastValid = addr
			if !isTrustedProxy(addr, trustedProxies) {
				return addr.String()
			}
		}
		if lastValid.IsValid() {
			return lastValid.String()
		}
	}

	if xri := strings.TrimSpace(r.Header.Get("X-Real-IP")); xri != "" {
		if addr, err := netip.ParseAddr(xri); err == nil {
			return addr.Unmap().String()
		}
	}

	return remoteAddr.String()
}

func isTrustedProxy(addr netip.Addr, trusted []netip.Prefix) bool {
	addr = addr.Unmap()
	for _, prefix := range trusted {
		if prefix.Contains(addr) {
			return true
		}
	}
	return false
}

func isSafeMethod(method string) bool {
	switch method {
	case http.MethodGet, http.MethodHead, http.MethodOptions:
		return true
	default:
		return false
	}
}

func hashToken(token string) string {
	sum := sha256.Sum256([]byte(token))
	return hex.EncodeToString(sum[:])
}

func generateOpaqueToken(numBytes int) (string, error) {
	buf := make([]byte, numBytes)
	if _, err := rand.Read(buf); err != nil {
		return "", err
	}
	return base64.RawURLEncoding.EncodeToString(buf), nil
}

// WriteError writes the shared Mumbo ErrorResponse JSON envelope.
func WriteError(w http.ResponseWriter, status int, code, message string) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(map[string]any{
		"error": map[string]string{
			"code":    code,
			"message": message,
		},
	})
}
