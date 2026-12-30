package api

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"log/slog"
	"mime/multipart"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	"github.com/mumbo-org/mumbo/server/internal/attachments"
	"github.com/mumbo-org/mumbo/server/internal/audit"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/observability"
	"github.com/mumbo-org/mumbo/server/internal/policy"
	"github.com/mumbo-org/mumbo/server/internal/presence"
)

type panickingPolicyStore struct {
	policy.Store
	panicVal any
}

func (p panickingPolicyStore) GetAllowlist(context.Context) (policy.AllowlistState, error) {
	panic(p.panicVal)
}

type panickingAuditStore struct {
	audit.Store
	panicVal any
}

func (p panickingAuditStore) Query(context.Context, audit.Query) (audit.Page, error) {
	panic(p.panicVal)
}

type spyResponseWriter struct {
	header      http.Header
	body        bytes.Buffer
	status      int
	headerCalls int
	flushes     int
}

func newSpyResponseWriter() *spyResponseWriter {
	return &spyResponseWriter{header: make(http.Header)}
}

func (w *spyResponseWriter) Header() http.Header { return w.header }

func (w *spyResponseWriter) WriteHeader(code int) {
	w.headerCalls++
	if w.status == 0 {
		w.status = code
	}
}

func (w *spyResponseWriter) Write(b []byte) (int, error) {
	if w.status == 0 {
		w.status = http.StatusOK
	}
	return w.body.Write(b)
}

func (w *spyResponseWriter) Flush() {
	if w.status == 0 {
		w.status = http.StatusOK
	}
	w.flushes++
}

type failingRandReader struct{}

func (failingRandReader) Read([]byte) (int, error) {
	return 0, errors.New("entropy source offline")
}

type panickingTempRoomManager struct {
	*spyReaperRoomManager
	shouldPanic atomic.Bool
}

func (p *panickingTempRoomManager) DeleteRoom(ctx context.Context, roomName string) error {
	if p.shouldPanic.CompareAndSwap(true, false) {
		panic("temp-reaper-secret-payload")
	}
	return p.spyReaperRoomManager.DeleteRoom(ctx, roomName)
}

type panickingWHIPIngressManager struct {
	*gcFakeIngressManager
	calls atomic.Int32
}

func (p *panickingWHIPIngressManager) ListIngress(ctx context.Context, roomName string) ([]livekit.IngressSnapshot, error) {
	n := p.calls.Add(1)
	if n <= 2 {
		panic("whip-reaper-secret-payload")
	}
	return p.gcFakeIngressManager.ListIngress(ctx, roomName)
}

func assertJSONInternalError(t *testing.T, rec *httptest.ResponseRecorder) {
	t.Helper()
	if rec.Code != http.StatusInternalServerError {
		t.Fatalf("status = %d, want 500 (body=%q)", rec.Code, rec.Body.String())
	}
	if ct := rec.Header().Get("Content-Type"); ct != "application/json; charset=utf-8" {
		t.Fatalf("Content-Type = %q, want application/json; charset=utf-8", ct)
	}
	var env errorEnvelope
	if err := json.Unmarshal(rec.Body.Bytes(), &env); err != nil {
		t.Fatalf("unmarshal error envelope: %v (body=%q)", err, rec.Body.String())
	}
	if env.Error.Code != "internal_error" || env.Error.Message != "internal server error" {
		t.Fatalf("unexpected error envelope: %+v", env)
	}
}

func TestRecoveryMiddlewareMainHandler(t *testing.T) {
	var logBuf bytes.Buffer
	logger := slog.New(slog.NewJSONHandler(&logBuf, nil))
	metrics := observability.NewMetrics(time.Now().UTC())
	cfg := config.Config{
		ListenAddr:       ":0",
		LiveKitURL:       "ws://localhost:7880",
		LiveKitAPIKey:    "devkey",
		LiveKitAPISecret: "secret-test-key",
		ServerName:       "Mumbo",
		ServerVersion:    "0.1.0",
		ProtocolVersion:  "1",
		TokenTTL:         time.Hour,
	}
	chStore := channel.NewStore()
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	h := NewHandlerWithOptions(
		cfg,
		chStore,
		minter,
		minter,
		logger,
		WithMetrics(metrics),
		WithPolicyStore(panickingPolicyStore{
			Store:    policy.NewMemoryStore(),
			panicVal: "secret-main-panic-token",
		}),
	)

	req := httptest.NewRequest(http.MethodGet, "/api/v1/status?token=secret-query-param", nil)
	req.Header.Set("Authorization", "Bearer secret-jwt-value")
	req.Header.Set("Cookie", "mumbo_session=secret-cookie-value")
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)

	assertJSONInternalError(t, rec)

	rendered := string(metrics.Render())
	for _, want := range []string{
		`mumbo_http_requests_total{method="GET",route="/api/v1/status",status_class="5xx"} 1`,
		`mumbo_panics_total{component="http"} 1`,
	} {
		if !strings.Contains(rendered, want) {
			t.Fatalf("metrics missing %q\n%s", want, rendered)
		}
	}

	logs := logBuf.String()
	if !strings.Contains(logs, `"status":500`) {
		t.Fatalf("expected loggingMiddleware to record status 500, got: %s", logs)
	}
	for _, forbidden := range []string{
		"secret-main-panic-token",
		"secret-query-param",
		"secret-jwt-value",
		"secret-cookie-value",
	} {
		if strings.Contains(logs, forbidden) {
			t.Fatalf("logs leaked %q: %s", forbidden, logs)
		}
	}
}

func TestRecoveryMiddlewareAdminHandler(t *testing.T) {
	var logBuf bytes.Buffer
	logger := slog.New(slog.NewJSONHandler(&logBuf, nil))
	metrics := observability.NewMetrics(time.Now().UTC())
	const bootstrapToken = "bootstrap-admin-token-for-test"
	cfg := config.Config{
		ListenAddr:          ":0",
		AdminEnabled:        true,
		AdminListenAddr:     ":0",
		AdminBootstrapToken: bootstrapToken,
		LiveKitURL:          "ws://localhost:7880",
		LiveKitAPIKey:       "devkey",
		LiveKitAPISecret:    "secret-test-key",
		ServerName:          "Mumbo",
		ServerVersion:       "0.1.0",
		ProtocolVersion:     "1",
		TokenTTL:            time.Hour,
	}
	adminSvc, err := adminauth.NewService(adminauth.Options{
		BootstrapToken: bootstrapToken,
		CookiePath:     adminauth.DefaultCookiePath,
	})
	if err != nil {
		t.Fatalf("adminauth.NewService: %v", err)
	}
	h := NewAdminHandlerWithOptions(
		cfg,
		adminSvc,
		logger,
		WithMetrics(metrics),
		WithAuditStore(panickingAuditStore{
			Store:    audit.NewMemoryStore(),
			panicVal: "secret-admin-panic-token",
		}),
	)
	if h == nil {
		t.Fatal("expected non-nil admin handler")
	}

	loginReq := httptest.NewRequest(http.MethodPost, "/api/v1/admin/auth/login", strings.NewReader(`{"token":"`+bootstrapToken+`"}`))
	loginReq.Header.Set("Content-Type", "application/json")
	loginRec := httptest.NewRecorder()
	h.ServeHTTP(loginRec, loginReq)
	if loginRec.Code != http.StatusOK {
		t.Fatalf("admin login status = %d, want 200 (body=%q)", loginRec.Code, loginRec.Body.String())
	}
	cookies := loginRec.Result().Cookies()
	if len(cookies) == 0 {
		t.Fatal("expected admin session cookie")
	}

	req := httptest.NewRequest(http.MethodGet, "/api/v1/admin/audit?actor=secret-actor-query", nil)
	for _, c := range cookies {
		req.AddCookie(c)
	}
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)

	assertJSONInternalError(t, rec)

	rendered := string(metrics.Render())
	for _, want := range []string{
		`mumbo_http_requests_total{method="GET",route="/api/v1/admin/audit",status_class="5xx"} 1`,
		`mumbo_panics_total{component="http"} 1`,
	} {
		if !strings.Contains(rendered, want) {
			t.Fatalf("metrics missing %q\n%s", want, rendered)
		}
	}

	logs := logBuf.String()
	for _, forbidden := range []string{"secret-admin-panic-token", "secret-actor-query", bootstrapToken} {
		if strings.Contains(logs, forbidden) {
			t.Fatalf("admin logs leaked %q: %s", forbidden, logs)
		}
	}
}

func TestRecoveryMiddlewareErrAbortHandler(t *testing.T) {
	var logBuf bytes.Buffer
	metrics := observability.NewMetrics(time.Now().UTC())
	s := &Server{
		metrics: metrics,
		logger:  slog.New(slog.NewJSONHandler(&logBuf, nil)),
	}
	h := s.loggingMiddleware(s.metricsMiddleware(s.recoveryMiddleware(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {
		panic(http.ErrAbortHandler)
	}))))

	spy := newSpyResponseWriter()
	req := httptest.NewRequest(http.MethodGet, "/api/v1/events", nil)

	var recovered any
	func() {
		defer func() { recovered = recover() }()
		h.ServeHTTP(spy, req)
	}()

	if recovered != http.ErrAbortHandler {
		t.Fatalf("recovered = %v, want http.ErrAbortHandler", recovered)
	}
	if spy.headerCalls != 0 || spy.body.Len() != 0 {
		t.Fatalf("expected no response written, got headers=%d body=%q", spy.headerCalls, spy.body.String())
	}
	if strings.Contains(string(metrics.Render()), "mumbo_panics_total{") {
		t.Fatalf("expected ErrAbortHandler not to increment mumbo_panics_total:\n%s", metrics.Render())
	}
}

func TestRecoveryMiddlewareCommittedSSEHeadersAndImplicitWrite(t *testing.T) {
	t.Run("explicit header flush and SSE write", func(t *testing.T) {
		var logBuf bytes.Buffer
		metrics := observability.NewMetrics(time.Now().UTC())
		s := &Server{
			metrics: metrics,
			logger:  slog.New(slog.NewJSONHandler(&logBuf, nil)),
		}

		var unwrappedOK bool
		h := s.loggingMiddleware(s.metricsMiddleware(s.recoveryMiddleware(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			if rec, ok := w.(*statusRecorder); ok && rec.Unwrap() != nil {
				unwrappedOK = true
			}
			w.Header().Set("Content-Type", "text/event-stream")
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte("data: hello\n\n"))
			if err := http.NewResponseController(w).Flush(); err != nil {
				panic(err)
			}
			panic("secret-sse-panic")
		}))))

		spy := newSpyResponseWriter()
		h.ServeHTTP(spy, httptest.NewRequest(http.MethodGet, "/api/v1/events", nil))

		if !unwrappedOK {
			t.Fatal("expected statusRecorder.Unwrap to return underlying ResponseWriter")
		}
		if spy.headerCalls != 1 {
			t.Fatalf("WriteHeader calls = %d, want 1", spy.headerCalls)
		}
		if spy.flushes != 1 {
			t.Fatalf("Flush calls = %d, want 1", spy.flushes)
		}
		if spy.status != http.StatusOK {
			t.Fatalf("status = %d, want 200", spy.status)
		}
		if spy.body.String() != "data: hello\n\n" {
			t.Fatalf("body = %q, want exact SSE frame", spy.body.String())
		}
		if !strings.Contains(string(metrics.Render()), `mumbo_panics_total{component="http"} 1`) {
			t.Fatalf("expected http panic counter increment:\n%s", metrics.Render())
		}
		if strings.Contains(logBuf.String(), "secret-sse-panic") {
			t.Fatalf("SSE panic log leaked payload: %s", logBuf.String())
		}
	})

	t.Run("implicit Write commits headers before panic", func(t *testing.T) {
		var logBuf bytes.Buffer
		metrics := observability.NewMetrics(time.Now().UTC())
		s := &Server{
			metrics: metrics,
			logger:  slog.New(slog.NewJSONHandler(&logBuf, nil)),
		}
		h := s.recoveryMiddleware(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			_, _ = w.Write([]byte("data: implicit\n\n"))
			panic("secret-implicit-panic")
		}))

		spy := newSpyResponseWriter()
		h.ServeHTTP(spy, httptest.NewRequest(http.MethodGet, "/api/v1/events", nil))

		if spy.headerCalls != 0 {
			t.Fatalf("WriteHeader calls = %d, want 0", spy.headerCalls)
		}
		if spy.status != http.StatusOK {
			t.Fatalf("status = %d, want 200", spy.status)
		}
		if spy.body.String() != "data: implicit\n\n" {
			t.Fatalf("body = %q, want exact implicit SSE frame", spy.body.String())
		}
		if !strings.Contains(string(metrics.Render()), `mumbo_panics_total{component="http"} 1`) {
			t.Fatalf("expected http panic counter increment:\n%s", metrics.Render())
		}
	})
}

func TestRecoveryMiddlewareStrictLogRedaction(t *testing.T) {
	var logBuf bytes.Buffer
	metrics := observability.NewMetrics(time.Now().UTC())
	s := &Server{
		metrics: metrics,
		logger:  slog.New(slog.NewJSONHandler(&logBuf, nil)),
	}

	mux := http.NewServeMux()
	mux.Handle("POST /api/v1/direct-messages/{identity}", http.HandlerFunc(func(http.ResponseWriter, *http.Request) {
		panic("super-secret-panic-payload")
	}))
	h := s.recoveryMiddleware(mux)

	req := httptest.NewRequest(
		http.MethodPost,
		"/api/v1/direct-messages/peer-super-secret-999?token=super-secret-query&refresh=secret-refresh",
		strings.NewReader(`{"content":"super-secret-dm-body"}`),
	)
	req.Header.Set("Authorization", "Bearer super-secret-jwt-token")
	req.Header.Set("Cookie", "mumbo_session=super-secret-cookie")
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	assertJSONInternalError(t, rec)

	// Unmatched loopback request without ServeMux pattern must emit /[loopback-redacted].
	loopbackReq := httptest.NewRequest(http.MethodGet, "/"+livekit.LoopbackRoomPrefix+"secret-session-id", nil)
	loopbackRec := httptest.NewRecorder()
	s.recoveryMiddleware(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {
		panic("loopback-secret-panic")
	})).ServeHTTP(loopbackRec, loopbackReq)
	assertJSONInternalError(t, loopbackRec)

	rawLines := strings.Split(strings.TrimSpace(logBuf.String()), "\n")
	if len(rawLines) != 2 {
		t.Fatalf("expected 2 panic log lines, got %d:\n%s", len(rawLines), logBuf.String())
	}

	var first, second map[string]any
	if err := json.Unmarshal([]byte(rawLines[0]), &first); err != nil {
		t.Fatalf("unmarshal log line 1: %v", err)
	}
	if err := json.Unmarshal([]byte(rawLines[1]), &second); err != nil {
		t.Fatalf("unmarshal log line 2: %v", err)
	}

	if first["component"] != "http" || first["method"] != "POST" || first["route"] != "/api/v1/direct-messages/{identity}" || first["panic_type"] != "string" {
		t.Fatalf("unexpected first panic log fields: %+v", first)
	}
	if second["route"] != "/[loopback-redacted]" {
		t.Fatalf("expected loopback-redacted route, got %+v", second["route"])
	}
	stackStr, _ := first["stack"].(string)
	if len(stackStr) == 0 || len(stackStr) > observability.MaxPanicStackBytes {
		t.Fatalf("unexpected stack length: %d", len(stackStr))
	}

	allLogs := logBuf.String()
	for _, forbidden := range []string{
		"super-secret-jwt-token",
		"super-secret-cookie",
		"super-secret-query",
		"secret-refresh",
		"super-secret-dm-body",
		"peer-super-secret-999",
		"super-secret-panic-payload",
		"secret-session-id",
		"loopback-secret-panic",
	} {
		if strings.Contains(allLogs, forbidden) {
			t.Fatalf("panic logs leaked %q: %s", forbidden, allLogs)
		}
	}
}

func TestAttachmentUploadReturns500OnRNGFailure(t *testing.T) {
	env := newAttachmentTestEnv(t, attachments.DefaultMaxBytes, 0)
	aliceAuth := mintBearerForTest(t, env.minter, "alice", "mumbo-root")
	sample := makeSamplePNG(t, 8, 8)

	var body bytes.Buffer
	mw := multipart.NewWriter(&body)
	fw, err := mw.CreateFormFile("file", "pixel.png")
	if err != nil {
		t.Fatalf("CreateFormFile: %v", err)
	}
	if _, err := fw.Write(sample); err != nil {
		t.Fatalf("write file: %v", err)
	}
	for k, v := range map[string]string{
		"scope":      "channel",
		"channel_id": channel.RootChannelID,
	} {
		if err := mw.WriteField(k, v); err != nil {
			t.Fatalf("WriteField(%s): %v", k, err)
		}
	}
	if err := mw.Close(); err != nil {
		t.Fatalf("close multipart writer: %v", err)
	}

	req := httptest.NewRequest(http.MethodPost, "/api/v1/attachments", &body)
	req.Header.Set("Authorization", aliceAuth)
	req.Header.Set("Content-Type", mw.FormDataContentType())

	origReader := rand.Reader
	rand.Reader = failingRandReader{}
	t.Cleanup(func() { rand.Reader = origReader })

	rec := httptest.NewRecorder()
	env.handler.ServeHTTP(rec, req)
	assertJSONInternalError(t, rec)
}

func TestTempChannelReaperAfterFuncRecoversPanic(t *testing.T) {
	var logBuf bytes.Buffer
	logger := slog.New(slog.NewJSONHandler(&logBuf, nil))
	metrics := observability.NewMetrics(time.Now().UTC())
	clock := newFakeReaperClock(time.Date(2026, 12, 30, 6, 0, 0, 0, time.UTC))
	chStore := channel.NewStore()
	tracker := presence.NewTracker()
	rooms := &panickingTempRoomManager{spyReaperRoomManager: &spyReaperRoomManager{}}
	rooms.shouldPanic.Store(true)

	temp1, err := chStore.Create(channel.CreateRequest{Name: "Temp One", Temporary: true})
	if err != nil {
		t.Fatalf("create temp1: %v", err)
	}
	temp2, err := chStore.Create(channel.CreateRequest{Name: "Temp Two", Temporary: true})
	if err != nil {
		t.Fatalf("create temp2: %v", err)
	}

	reaper := NewTempChannelReaper(TempChannelReaperOptions{
		Channels:    chStore,
		Presence:    tracker,
		Rooms:       rooms,
		GracePeriod: 10 * time.Second,
		Clock:       clock,
		Logger:      logger,
		Metrics:     metrics,
	})
	reaper.Start(context.Background())

	// Fire both timers: first panics in DeleteRoom, second must still complete cleanly.
	clock.Advance(10 * time.Second)

	if reaper.PendingCount() != 0 {
		t.Fatalf("PendingCount = %d, want 0", reaper.PendingCount())
	}
	reaper.Stop()

	if _, err := chStore.Get(temp1.ID); !errors.Is(err, channel.ErrNotFound) {
		t.Fatalf("expected temp1 deleted before room cleanup panic, got err=%v", err)
	}
	if _, err := chStore.Get(temp2.ID); !errors.Is(err, channel.ErrNotFound) {
		t.Fatalf("expected temp2 reaped after recovery, got err=%v", err)
	}
	if !strings.Contains(string(metrics.Render()), `mumbo_panics_total{component="temp_reaper"} 1`) {
		t.Fatalf("expected temp_reaper panic counter:\n%s", metrics.Render())
	}
	if strings.Contains(logBuf.String(), "temp-reaper-secret-payload") {
		t.Fatalf("temp reaper log leaked panic payload: %s", logBuf.String())
	}
}

func TestWHIPReaperRunSurvivesPanickingSweeps(t *testing.T) {
	var logBuf bytes.Buffer
	logger := slog.New(slog.NewJSONHandler(&logBuf, nil))
	metrics := observability.NewMetrics(time.Now().UTC())
	ingress := &panickingWHIPIngressManager{gcFakeIngressManager: newGCFakeIngressManager()}

	reaper := NewWHIPReaper(WHIPReaperOptions{
		Ingress:       ingress,
		IdleTTL:       10 * time.Millisecond,
		SweepInterval: 5 * time.Millisecond,
		Logger:        logger,
		Metrics:       metrics,
	})

	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		defer close(done)
		reaper.Run(ctx)
	}()

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if ingress.calls.Load() >= 4 {
			break
		}
		time.Sleep(5 * time.Millisecond)
	}
	cancel()
	reaper.Stop()

	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("WHIPReaper.Run did not exit after cancel")
	}

	if got := ingress.calls.Load(); got < 4 {
		t.Fatalf("ListIngress calls = %d, want >= 4 after panicking initial + ticker sweeps", got)
	}
	if !strings.Contains(string(metrics.Render()), `mumbo_panics_total{component="whip_reaper"} 2`) {
		t.Fatalf("expected whip_reaper panic counter = 2:\n%s", metrics.Render())
	}
	if strings.Contains(logBuf.String(), "whip-reaper-secret-payload") {
		t.Fatalf("whip reaper log leaked panic payload: %s", logBuf.String())
	}
}
