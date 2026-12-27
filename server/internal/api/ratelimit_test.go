package api

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
)

type fakeClock struct {
	mu  sync.Mutex
	now time.Time
}

func newFakeClock(start time.Time) *fakeClock {
	return &fakeClock{now: start}
}

func (c *fakeClock) Now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.now
}

func (c *fakeClock) Advance(d time.Duration) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.now = c.now.Add(d)
}

func newRateLimitTestServer(
	t *testing.T,
	cfg config.Config,
	opts ...Option,
) (http.Handler, *events.Log) {
	t.Helper()
	if cfg.ListenAddr == "" {
		cfg.ListenAddr = ":0"
	}
	if cfg.LiveKitURL == "" {
		cfg.LiveKitURL = "ws://localhost:7880"
	}
	if cfg.LiveKitAPIKey == "" {
		cfg.LiveKitAPIKey = testAPIKey
	}
	if cfg.LiveKitAPISecret == "" {
		cfg.LiveKitAPISecret = testAPISecret
	}
	if cfg.ServerName == "" {
		cfg.ServerName = "Mumbo Test"
	}
	if cfg.ServerVersion == "" {
		cfg.ServerVersion = "0.1.0"
	}
	if cfg.ProtocolVersion == "" {
		cfg.ProtocolVersion = "1"
	}
	if cfg.TokenTTL <= 0 {
		cfg.TokenTTL = time.Hour
	}
	if cfg.ShutdownTimeout <= 0 {
		cfg.ShutdownTimeout = 5 * time.Second
	}

	store := channel.NewStore()
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	eventLog := events.NewLog(events.DefaultLogCapacity)
	ownerOpts, ownerAuth := newChannelOwnerOptions(t)
	allOpts := append(append(ownerOpts, WithEventLog(eventLog)), opts...)
	return withChannelOwner(NewHandlerWithOptions(cfg, store, minter, minter, nil, allOpts...), ownerAuth), eventLog
}

func doJSONWithAddr(
	t *testing.T,
	h http.Handler,
	method, path, remoteAddr, xff string,
	body any,
) *httptest.ResponseRecorder {
	t.Helper()
	raw, err := json.Marshal(body)
	if err != nil {
		t.Fatalf("marshal body: %v", err)
	}
	req := httptest.NewRequest(method, path, bytes.NewReader(raw))
	req.Header.Set("Content-Type", "application/json")
	if remoteAddr != "" {
		req.RemoteAddr = remoteAddr
	}
	if xff != "" {
		req.Header.Set("X-Forwarded-For", xff)
	}
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	return rec
}

func assertRateLimited(t *testing.T, rec *httptest.ResponseRecorder) int {
	t.Helper()
	if rec.Code != http.StatusTooManyRequests {
		t.Fatalf("expected 429 Too Many Requests, got %d: %s", rec.Code, rec.Body.String())
	}
	retryHeader := rec.Header().Get("Retry-After")
	retrySecs, err := strconv.Atoi(retryHeader)
	if err != nil || retrySecs < 1 {
		t.Fatalf("expected integer Retry-After >= 1, got %q", retryHeader)
	}
	var env errorEnvelope
	if err := json.Unmarshal(rec.Body.Bytes(), &env); err != nil {
		t.Fatalf("decode 429 error envelope: %v", err)
	}
	if env.Error.Code != "rate_limited" {
		t.Fatalf("expected error.code=rate_limited, got %q", env.Error.Code)
	}
	return retrySecs
}

func TestTokenAndChannelRateLimitsAndWindowExpiry(t *testing.T) {
	clock := newFakeClock(time.Date(2026, 12, 24, 12, 0, 0, 0, time.UTC))
	h, eventLog := newRateLimitTestServer(
		t,
		config.Config{},
		WithTokenRateLimiter(2, clock.Now),
		WithChannelCreateRateLimiter(1, clock.Now),
	)

	// Token mint: first 2 succeed, 3rd returns 429.
	for i := range 2 {
		rec := doJSONWithAddr(t, h, http.MethodPost, "/api/v1/channels/root/token", "203.0.113.10:1234", "", map[string]string{
			"identity": fmt.Sprintf("user-%d", i),
		})
		if rec.Code != http.StatusOK {
			t.Fatalf("token request %d: expected 200, got %d: %s", i+1, rec.Code, rec.Body.String())
		}
	}

	clock.Advance(15 * time.Second)
	rec := doJSONWithAddr(t, h, http.MethodPost, "/api/v1/channels/root/token", "203.0.113.10:1234", "", map[string]string{
		"identity": "user-2",
	})
	retrySecs := assertRateLimited(t, rec)
	if retrySecs != 45 {
		t.Fatalf("expected Retry-After=45, got %d", retrySecs)
	}

	// Channel creation has an independent limit/bucket from token minting.
	chRec := doJSONWithAddr(t, h, http.MethodPost, "/api/v1/channels", "203.0.113.10:1234", "", map[string]string{
		"name": "Lobby One",
	})
	if chRec.Code != http.StatusCreated {
		t.Fatalf("channel create 1: expected 201, got %d: %s", chRec.Code, chRec.Body.String())
	}
	chRec2 := doJSONWithAddr(t, h, http.MethodPost, "/api/v1/channels", "203.0.113.10:1234", "", map[string]string{
		"name": "Lobby Two",
	})
	assertRateLimited(t, chRec2)

	// Another IP is unaffected.
	otherIP := doJSONWithAddr(t, h, http.MethodPost, "/api/v1/channels/root/token", "203.0.113.11:5678", "", map[string]string{
		"identity": "other-user",
	})
	if otherIP.Code != http.StatusOK {
		t.Fatalf("different IP token request: expected 200, got %d: %s", otherIP.Code, otherIP.Body.String())
	}

	// Diagnostic event recorded without leaking tokens or secrets.
	evts := eventLog.List("rate_limited", 10)
	if len(evts) != 2 {
		t.Fatalf("expected 2 rate_limited events, got %d", len(evts))
	}
	rawEvents, _ := json.Marshal(evts)
	for _, forbidden := range []string{testAPISecret, "eyJ"} {
		if strings.Contains(string(rawEvents), forbidden) {
			t.Fatalf("rate_limited event leaked forbidden content %q: %s", forbidden, rawEvents)
		}
	}

	// Advancing past the sliding window restores quota cleanly.
	clock.Advance(45 * time.Second) // total elapsed: 60s from first token request
	afterExpiry := doJSONWithAddr(t, h, http.MethodPost, "/api/v1/channels/root/token", "203.0.113.10:1234", "", map[string]string{
		"identity": "user-after-expiry",
	})
	if afterExpiry.Code != http.StatusOK {
		t.Fatalf("token request after window expiry: expected 200, got %d: %s", afterExpiry.Code, afterExpiry.Body.String())
	}
}

func TestRateLimitTrustedProxySemantics(t *testing.T) {
	clock := newFakeClock(time.Date(2026, 12, 24, 12, 0, 0, 0, time.UTC))
	cfg := config.Config{
		TrustedProxies: []netip.Prefix{netip.MustParsePrefix("10.0.0.0/8")},
	}
	h, _ := newRateLimitTestServer(t, cfg, WithTokenRateLimiter(1, clock.Now))

	// Untrusted peer spoofing X-Forwarded-For shares a single bucket by direct IP.
	rec := doJSONWithAddr(t, h, http.MethodPost, "/api/v1/channels/root/token", "198.51.100.20:9000", "203.0.113.1", map[string]string{
		"identity": "spoof-1",
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("untrusted peer 1: expected 200, got %d", rec.Code)
	}
	rec = doJSONWithAddr(t, h, http.MethodPost, "/api/v1/channels/root/token", "198.51.100.20:9001", "203.0.113.2", map[string]string{
		"identity": "spoof-2",
	})
	assertRateLimited(t, rec)

	// Trusted proxy peer honors X-Forwarded-For for distinct client buckets.
	rec = doJSONWithAddr(t, h, http.MethodPost, "/api/v1/channels/root/token", "10.1.2.3:4000", "203.0.113.50", map[string]string{
		"identity": "proxied-a",
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("trusted proxy client A: expected 200, got %d", rec.Code)
	}
	rec = doJSONWithAddr(t, h, http.MethodPost, "/api/v1/channels/root/token", "10.1.2.3:4001", "203.0.113.51", map[string]string{
		"identity": "proxied-b",
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("trusted proxy client B: expected 200, got %d", rec.Code)
	}
	rec = doJSONWithAddr(t, h, http.MethodPost, "/api/v1/channels/root/token", "10.1.2.3:4002", "203.0.113.50", map[string]string{
		"identity": "proxied-a-2",
	})
	assertRateLimited(t, rec)
}

func TestRateLimitDisabledWhenZero(t *testing.T) {
	// Zero in Config disables limiting.
	h, _ := newRateLimitTestServer(t, config.Config{
		TokenRateLimitPerMin:         0,
		ChannelCreateRateLimitPerMin: 0,
	})
	for i := range 5 {
		rec := doJSONWithAddr(t, h, http.MethodPost, "/api/v1/channels/root/token", "203.0.113.9:1000", "", map[string]string{
			"identity": fmt.Sprintf("u-%d", i),
		})
		if rec.Code != http.StatusOK {
			t.Fatalf("disabled token limiter request %d: expected 200, got %d", i+1, rec.Code)
		}
		chRec := doJSONWithAddr(t, h, http.MethodPost, "/api/v1/channels", "203.0.113.9:1000", "", map[string]string{
			"name": fmt.Sprintf("Room %d", i),
		})
		if chRec.Code != http.StatusCreated {
			t.Fatalf("disabled channel limiter request %d: expected 201, got %d", i+1, chRec.Code)
		}
	}

	// Explicit Option(0) overrides a positive Config limit and disables limiting.
	hOverride, _ := newRateLimitTestServer(
		t,
		config.Config{
			TokenRateLimitPerMin:         1,
			ChannelCreateRateLimitPerMin: 1,
		},
		WithTokenRateLimiter(0, nil),
		WithChannelCreateRateLimiter(0, nil),
	)
	for i := range 3 {
		rec := doJSONWithAddr(t, hOverride, http.MethodPost, "/api/v1/channels/root/token", "203.0.113.9:1000", "", map[string]string{
			"identity": fmt.Sprintf("ov-%d", i),
		})
		if rec.Code != http.StatusOK {
			t.Fatalf("override disabled token limiter request %d: expected 200, got %d", i+1, rec.Code)
		}
		chRec := doJSONWithAddr(t, hOverride, http.MethodPost, "/api/v1/channels", "203.0.113.9:1000", "", map[string]string{
			"name": fmt.Sprintf("Override Room %d", i),
		})
		if chRec.Code != http.StatusCreated {
			t.Fatalf("override disabled channel limiter request %d: expected 201, got %d", i+1, chRec.Code)
		}
	}
}

func TestRateLimitExemptEndpointsUnaffected(t *testing.T) {
	clock := newFakeClock(time.Date(2026, 12, 24, 12, 0, 0, 0, time.UTC))
	h, _ := newRateLimitTestServer(
		t,
		config.Config{},
		WithTokenRateLimiter(1, clock.Now),
		WithChannelCreateRateLimiter(1, clock.Now),
	)

	// Exhaust both limiters for 203.0.113.42.
	_ = doJSONWithAddr(t, h, http.MethodPost, "/api/v1/channels/root/token", "203.0.113.42:1111", "", map[string]string{"identity": "a"})
	assertRateLimited(t, doJSONWithAddr(t, h, http.MethodPost, "/api/v1/channels/root/token", "203.0.113.42:1111", "", map[string]string{"identity": "b"}))
	_ = doJSONWithAddr(t, h, http.MethodPost, "/api/v1/channels", "203.0.113.42:1111", "", map[string]string{"name": "Ch1"})
	assertRateLimited(t, doJSONWithAddr(t, h, http.MethodPost, "/api/v1/channels", "203.0.113.42:1111", "", map[string]string{"name": "Ch2"}))

	// GET read endpoints, healthz, readyz, and signed LiveKit webhooks remain unaffected.
	for _, path := range []string{"/healthz", "/readyz", "/api/v1/server", "/api/v1/channels", "/api/v1/channels/root", "/api/v1/presence"} {
		req := httptest.NewRequest(http.MethodGet, path, nil)
		req.RemoteAddr = "203.0.113.42:1111"
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		if rec.Code != http.StatusOK {
			t.Fatalf("GET %s: expected 200 while rate-limited, got %d", path, rec.Code)
		}
	}

	body := []byte(`{"event":"room_started","room":{"name":"mumbo-root"}}`)
	for i := range 3 {
		req := httptest.NewRequest(http.MethodPost, "/api/v1/webhooks/livekit", bytes.NewReader(body))
		req.RemoteAddr = "203.0.113.42:1111"
		req.Header.Set("Authorization", signWebhook(t, body))
		req.Header.Set("Content-Type", "application/webhook+json")
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		if rec.Code != http.StatusOK {
			t.Fatalf("webhook %d: expected 200 while rate-limited, got %d: %s", i+1, rec.Code, rec.Body.String())
		}
	}
}

func TestClientRateLimiterBoundedBucketsAndEviction(t *testing.T) {
	clock := newFakeClock(time.Date(2026, 12, 24, 12, 0, 0, 0, time.UTC))
	const maxBuckets = 8
	lim := newClientRateLimiterWithMaxBuckets(2, time.Minute, maxBuckets, clock.Now)

	for i := range maxBuckets {
		ok, _ := lim.Allow(fmt.Sprintf("192.0.2.%d", i))
		if !ok {
			t.Fatalf("initial IP %d should be allowed", i)
		}
		clock.Advance(time.Second)
	}
	if got := lim.bucketCount(); got != maxBuckets {
		t.Fatalf("expected %d buckets, got %d", maxBuckets, got)
	}

	// Adding more unique IPs evicts the oldest bucket and stays bounded.
	for i := maxBuckets; i < maxBuckets*3; i++ {
		ok, _ := lim.Allow(fmt.Sprintf("192.0.2.%d", i))
		if !ok {
			t.Fatalf("new IP %d should be allowed after eviction", i)
		}
		if got := lim.bucketCount(); got > maxBuckets {
			t.Fatalf("bucket count exceeded cap: got %d > %d", got, maxBuckets)
		}
		clock.Advance(time.Second)
	}
	if got := lim.bucketCount(); got != maxBuckets {
		t.Fatalf("expected steady bucket count %d, got %d", maxBuckets, got)
	}

	// Expired buckets are pruned before inserting new ones.
	clock.Advance(2 * time.Minute)
	ok, _ := lim.Allow("198.51.100.1")
	if !ok {
		t.Fatal("expected request after window expiry to succeed")
	}
	if got := lim.bucketCount(); got != 1 {
		t.Fatalf("expected expired buckets pruned down to 1, got %d", got)
	}
}

func TestClientRateLimiterConcurrentRace(t *testing.T) {
	lim := newClientRateLimiter(50, time.Minute, time.Now)
	var allowedCount atomic.Int64
	var deniedCount atomic.Int64

	var wg sync.WaitGroup
	for g := range 16 {
		wg.Add(1)
		go func(id int) {
			defer wg.Done()
			for i := range 25 {
				key := fmt.Sprintf("203.0.113.%d", id%4)
				if i%5 == 0 {
					key = "203.0.113.1"
				}
				ok, retryAfter := lim.Allow(key)
				if ok {
					allowedCount.Add(1)
				} else {
					if retryAfter < time.Second {
						t.Errorf("expected retryAfter >= 1s, got %v", retryAfter)
					}
					deniedCount.Add(1)
				}
			}
		}(g)
	}
	wg.Wait()

	if total := allowedCount.Load() + deniedCount.Load(); total != 16*25 {
		t.Fatalf("unexpected total decisions: got %d, want %d", total, 16*25)
	}
	if allowedCount.Load() == 0 || deniedCount.Load() == 0 {
		t.Fatalf("expected both allowed and denied decisions under contention, got allowed=%d denied=%d", allowedCount.Load(), deniedCount.Load())
	}
}
