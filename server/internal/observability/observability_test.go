package observability

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/livekit"
)

type fakeRoomLister struct {
	rooms []livekit.RoomSnapshot
	err   error
	delay time.Duration
}

func (f *fakeRoomLister) ListRooms(ctx context.Context) ([]livekit.RoomSnapshot, error) {
	if f.delay > 0 {
		select {
		case <-time.After(f.delay):
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
	if f.err != nil {
		return nil, f.err
	}
	return f.rooms, nil
}

func startFakeRedis(t *testing.T, reply string) string {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen fake redis: %v", err)
	}
	t.Cleanup(func() { _ = ln.Close() })

	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer func() { _ = c.Close() }()
				r := bufio.NewReader(c)
				// Read RESP array header + PING command lines.
				for i := 0; i < 3; i++ {
					if _, err := r.ReadString('\n'); err != nil {
						return
					}
				}
				_, _ = c.Write([]byte(reply))
			}(conn)
		}
	}()
	return ln.Addr().String()
}

func TestCheckerStatesAndRedaction(t *testing.T) {
	tmpDir := t.TempDir()
	dataPath := filepath.Join(tmpDir, "channels.json")
	if err := os.WriteFile(dataPath, []byte("[]"), 0o644); err != nil {
		t.Fatalf("write data file: %v", err)
	}

	redisOK := startFakeRedis(t, "+PONG\r\n")
	redisErr := startFakeRedis(t, "-NOAUTH Authentication required.\r\n")

	t.Run("all healthy with redis", func(t *testing.T) {
		c := NewChecker(CheckerOptions{
			DataPath:  dataPath,
			LiveKit:   &fakeRoomLister{},
			RedisAddr: redisOK,
		})
		report := c.Check(context.Background())
		if !report.Ready || report.Status != StatusOK {
			t.Fatalf("expected ready ok, got %+v", report)
		}
		for _, name := range []string{"persistence", "livekit", "redis"} {
			comp, ok := report.Components[name]
			if !ok || !comp.Ready || comp.Status != StatusOK || comp.LatencyMS < 0 {
				t.Fatalf("unexpected %s health: %+v", name, comp)
			}
		}
	})

	t.Run("redis unconfigured and in-memory persistence", func(t *testing.T) {
		c := NewChecker(CheckerOptions{
			LiveKit: &fakeRoomLister{},
		})
		report := c.Check(context.Background())
		if !report.Ready || report.Status != StatusOK {
			t.Fatalf("expected ready ok, got %+v", report)
		}
		if report.Components["redis"].Status != StatusNotConfigured || !report.Components["redis"].Ready {
			t.Fatalf("unexpected redis status: %+v", report.Components["redis"])
		}
		if report.Components["persistence"].Status != StatusNotConfigured || !report.Components["persistence"].Ready {
			t.Fatalf("unexpected persistence status: %+v", report.Components["persistence"])
		}
	})

	t.Run("redis degraded", func(t *testing.T) {
		c := NewChecker(CheckerOptions{
			DataPath:  dataPath,
			LiveKit:   &fakeRoomLister{},
			RedisAddr: redisErr,
		})
		report := c.Check(context.Background())
		if report.Ready || report.Status != StatusDegraded {
			t.Fatalf("expected degraded not ready, got %+v", report)
		}
		if report.Components["redis"].Status != StatusDegraded || report.Components["redis"].Ready {
			t.Fatalf("unexpected redis health: %+v", report.Components["redis"])
		}
	})

	t.Run("livekit failure redacts sensitive error", func(t *testing.T) {
		const secretErr = "dial tcp https://user:supersecret@livekit.internal:7880: refused"
		c := NewChecker(CheckerOptions{
			DataPath: dataPath,
			LiveKit:  &fakeRoomLister{err: errors.New(secretErr)},
		})
		report := c.Check(context.Background())
		if report.Ready || report.Status != StatusNotReady {
			t.Fatalf("expected not_ready, got %+v", report)
		}
		encoded, err := json.Marshal(report)
		if err != nil {
			t.Fatalf("marshal report: %v", err)
		}
		raw := string(encoded)
		for _, leaked := range []string{"supersecret", "user:", "livekit.internal", "refused"} {
			if strings.Contains(raw, leaked) {
				t.Fatalf("readiness report leaked %q: %s", leaked, raw)
			}
		}
	})

	t.Run("persistence path is directory", func(t *testing.T) {
		c := NewChecker(CheckerOptions{
			DataPath: tmpDir,
			LiveKit:  &fakeRoomLister{},
		})
		report := c.Check(context.Background())
		if report.Ready || report.Status != StatusNotReady {
			t.Fatalf("expected not_ready, got %+v", report)
		}
		if report.Components["persistence"].Status != StatusNotReady || report.Components["persistence"].Ready {
			t.Fatalf("unexpected persistence health: %+v", report.Components["persistence"])
		}
	})

	t.Run("bounded timeout", func(t *testing.T) {
		c := NewChecker(CheckerOptions{
			Timeout: 60 * time.Millisecond,
			LiveKit: &fakeRoomLister{delay: 500 * time.Millisecond},
			PersistenceProbe: func(ctx context.Context) error {
				select {
				case <-time.After(500 * time.Millisecond):
					return nil
				case <-ctx.Done():
					return ctx.Err()
				}
			},
		})
		start := time.Now()
		report := c.Check(context.Background())
		elapsed := time.Since(start)
		if elapsed > 300*time.Millisecond {
			t.Fatalf("check took too long: %v", elapsed)
		}
		if report.Ready || report.Status != StatusNotReady {
			t.Fatalf("expected not_ready on timeout, got %+v", report)
		}
	})
}

func TestMetricsPrometheusFormatAndCardinalityGuards(t *testing.T) {
	startedAt := time.Date(2026, 12, 24, 12, 0, 0, 0, time.UTC)
	m := NewMetrics(startedAt)
	m.now = func() time.Time { return startedAt.Add(42 * time.Second) }
	m.SetSnapshotProvider(func() StateSnapshot {
		return StateSnapshot{
			Channels:           3,
			ActiveRooms:        2,
			ActiveParticipants: 7,
			EventsTotal:        19,
			MCPToolCalls:       5,
			MCPToolErrors:      1,
		}
	})

	m.RegisterRouteTemplate("/custom-mcp")
	m.ObserveHTTP("POST", "POST /api/v1/channels/{id}/token", http.StatusOK, 12*time.Millisecond)
	m.ObserveHTTP("GET", "/api/v1/channels/secret-raw-id-123/token", http.StatusNotFound, 3*time.Millisecond)
	m.ObserveHTTP("GET", "", http.StatusNotFound, 1*time.Millisecond)
	m.ObserveHTTP("POST", "POST /custom-mcp", http.StatusOK, 4*time.Millisecond)
	m.RecordTokenMint(true)
	m.RecordTokenMint(false)
	m.RecordWebhookEvent("participant_joined", true)
	m.RecordWebhookEvent("participant_connection_aborted", true)
	m.RecordWebhookEvent("arbitrary-attacker-event-999", false)
	m.RecordWebhookEvent("", false)
	m.RecordMCPToolCall(false)
	m.RecordModerationAction("kick")
	m.RecordModerationAction("deafen")
	m.RecordModerationAction("undeafen")
	m.RecordModerationAction("move")
	m.RecordModerationAction("update_metadata")
	m.RecordModerationAction("update_subscriptions")
	m.RecordModerationAction("unknown-action-xyz")
	m.RecordPresenceReconcile("ok", 2, 1, 25*time.Millisecond)
	m.RecordPresenceReconcile("error", 0, 0, 50*time.Millisecond)
	m.RecordPresenceReconcile("skipped", 0, 0, 0)
	m.RecordPresenceReconcile("attacker-label-value", 0, 0, time.Millisecond)

	rec := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodGet, "/metrics", nil)
	m.Handler().ServeHTTP(rec, req)

	if rec.Code != http.StatusOK {
		t.Fatalf("GET /metrics: got %d, want 200", rec.Code)
	}
	if ct := rec.Header().Get("Content-Type"); ct != ContentTypePrometheus {
		t.Fatalf("unexpected Content-Type: %q", ct)
	}

	body := rec.Body.String()
	if !strings.HasSuffix(body, "\n") {
		t.Fatal("expected trailing newline in Prometheus exposition output")
	}

	for _, forbidden := range []string{
		"secret-raw-id-123",
		"arbitrary-attacker-event-999",
		"unknown-action-xyz",
		"attacker-label-value",
	} {
		if strings.Contains(body, forbidden) {
			t.Fatalf("metrics output leaked unbounded label %q", forbidden)
		}
	}

	for _, want := range []string{
		"# HELP mumbo_server_uptime_seconds",
		"# TYPE mumbo_server_uptime_seconds gauge",
		"mumbo_server_uptime_seconds 42",
		"mumbo_go_goroutines ",
		"mumbo_go_mem_alloc_bytes ",
		"mumbo_go_mem_sys_bytes ",
		"mumbo_go_gc_cycles_total ",
		"mumbo_channels_total 3",
		"mumbo_active_rooms 2",
		"mumbo_active_participants 7",
		"mumbo_events_total 19",
		`mumbo_http_requests_total{method="POST",route="/api/v1/channels/{id}/token",status_class="2xx"} 1`,
		`mumbo_http_requests_total{method="GET",route="other",status_class="4xx"} 1`,
		`mumbo_http_requests_total{method="GET",route="unmatched",status_class="4xx"} 1`,
		`mumbo_http_requests_total{method="POST",route="/custom-mcp",status_class="2xx"} 1`,
		`mumbo_http_request_duration_seconds_bucket{method="POST",route="/api/v1/channels/{id}/token",le="+Inf"} 1`,
		`mumbo_http_request_duration_seconds_count{method="POST",route="/api/v1/channels/{id}/token"} 1`,
		`mumbo_token_mints_total{outcome="ok"} 1`,
		`mumbo_token_mints_total{outcome="error"} 1`,
		`mumbo_webhook_events_total{event="participant_joined",outcome="verified"} 1`,
		`mumbo_webhook_events_total{event="participant_connection_aborted",outcome="verified"} 1`,
		`mumbo_webhook_events_total{event="other",outcome="failed"} 1`,
		`mumbo_webhook_events_total{event="unknown",outcome="failed"} 1`,
		"mumbo_mcp_tool_calls_total 6",
		"mumbo_mcp_tool_errors_total 1",
		`mumbo_moderation_actions_total{action="kick"} 1`,
		`mumbo_moderation_actions_total{action="deafen"} 1`,
		`mumbo_moderation_actions_total{action="undeafen"} 1`,
		`mumbo_moderation_actions_total{action="move"} 1`,
		`mumbo_moderation_actions_total{action="update_metadata"} 1`,
		`mumbo_moderation_actions_total{action="update_subscriptions"} 1`,
		`mumbo_moderation_actions_total{action="other"} 1`,
		`mumbo_presence_reconcile_runs_total{result="ok"} 1`,
		`mumbo_presence_reconcile_runs_total{result="error"} 1`,
		`mumbo_presence_reconcile_runs_total{result="skipped"} 1`,
		`mumbo_presence_reconcile_runs_total{result="other"} 1`,
		`mumbo_presence_reconcile_ghosts_removed_total 2`,
		`mumbo_presence_reconcile_missing_added_total 1`,
		`mumbo_presence_reconcile_duration_seconds_bucket{le="+Inf"} 3`,
		`mumbo_presence_reconcile_duration_seconds_count 3`,
	} {
		if !strings.Contains(body, want) {
			t.Fatalf("expected metrics output to contain %q\n--- body ---\n%s", want, body)
		}
	}
}

func TestMetricsConcurrency(t *testing.T) {
	m := NewMetrics(time.Now())
	var wg sync.WaitGroup
	for range 16 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for range 20 {
				m.ObserveHTTP("GET", "GET /api/v1/channels", http.StatusOK, time.Millisecond)
				m.RecordTokenMint(true)
				m.RecordWebhookEvent("room_started", true)
				m.RecordMCPToolCall(false)
				m.RecordModerationAction("mute")
				m.RecordPresenceReconcile("ok", 1, 1, time.Millisecond)
				_ = m.Render()
			}
		}()
	}
	wg.Wait()
}

func TestNormalizeAllowlistsSync(t *testing.T) {
	newRoutes := []string{
		"GET /api/v1/admin/rooms/{roomName}/participants",
		"POST /api/v1/admin/rooms/{roomName}/participants/{identity}/kick",
		"POST /api/v1/admin/rooms/{roomName}/participants/{identity}/mute",
		"POST /api/v1/admin/rooms/{roomName}/participants/{identity}/deafen",
		"POST /api/v1/admin/rooms/{roomName}/participants/{identity}/move",
		"POST /api/v1/admin/rooms/{roomName}/participants/{identity}/subscriptions",
		"PUT /api/v1/admin/rooms/{roomName}/metadata",
		"POST /api/v1/admin/rooms/{roomName}/egress/start",
		"GET /api/v1/admin/bans",
		"POST /api/v1/admin/bans",
		"GET /api/v1/admin/bans/{id}",
		"PATCH /api/v1/admin/bans/{id}",
		"DELETE /api/v1/admin/bans/{id}",
		"GET /api/v1/admin/allowlist",
		"PUT /api/v1/admin/allowlist",
		"POST /api/v1/admin/allowlist/{identity}",
		"DELETE /api/v1/admin/allowlist/{identity}",
		"GET /api/v1/admin/webhooks/diagnostics",
		"GET /api/v1/admin/mcp/diagnostics",
		"POST /api/v1/admin/channels/{id}/token",
		"GET /api/v1/admin/channels/{id}/agents",
		"POST /api/v1/admin/channels/{id}/agents",
		"DELETE /api/v1/admin/channels/{id}/agents/{dispatchId}",
		"GET /api/v1/admin/egress",
		"POST /api/v1/admin/egress/{egressID}/stop",
		"GET /api/v1/admin/ingress",
		"POST /api/v1/admin/ingress",
		"DELETE /api/v1/admin/ingress/{ingressID}",
	}
	for _, pat := range newRoutes {
		_, want, _ := strings.Cut(pat, " ")
		if got := NormalizeRoutePattern(pat); got != want {
			t.Errorf("NormalizeRoutePattern(%q) = %q, want %q", pat, got, want)
		}
	}

	staleRoutes := []string{
		"/api/v1/admin/rooms/{room}",
		"/api/v1/admin/rooms/{room}/kick",
		"/api/v1/admin/rooms/{room}/mute",
		"/api/v1/admin/events",
		"/api/v1/admin/diagnostics",
		"/api/v1/admin/webhooks",
		"/api/v1/admin/mcp",
		"/api/v1/admin/channels/{id}/move",
	}
	for _, pat := range staleRoutes {
		if got := NormalizeRoutePattern(pat); got != "other" {
			t.Errorf("stale route %q normalized to %q, want %q", pat, got, "other")
		}
	}

	if got := NormalizeWebhookEvent("participant_connection_aborted"); got != "participant_connection_aborted" {
		t.Errorf("NormalizeWebhookEvent(participant_connection_aborted) = %q", got)
	}

	for _, action := range []string{
		"mute", "unmute", "deafen", "undeafen", "kick", "move",
		"update_metadata", "update_subscriptions", "update_channel", "delete_room",
	} {
		if got := NormalizeModerationAction(action); got != action {
			t.Errorf("NormalizeModerationAction(%q) = %q, want %q", action, got, action)
		}
	}
}

type panickingRoomLister struct {
	panicVal any
}

func (p panickingRoomLister) ListRooms(context.Context) ([]livekit.RoomSnapshot, error) {
	panic(p.panicVal)
}

func TestMetricsPanicCardinalityAndNilSafe(t *testing.T) {
	var nilMetrics *Metrics
	nilMetrics.RecordPanic("http")

	m := NewMetrics(time.Date(2026, 12, 30, 6, 0, 0, 0, time.UTC))
	allowlisted := []string{
		"http",
		"temp_reaper",
		"message_sweeper",
		"attachment_cleaner",
		"whip_reaper",
		"presence_reconciler",
		"health_probe",
		"http_server",
		"other",
	}
	for _, comp := range allowlisted {
		m.RecordPanic(comp)
	}
	m.RecordPanic("attacker-unbounded-component")
	m.RecordPanic("")

	body := string(m.Render())
	if strings.Contains(body, "attacker-unbounded-component") {
		t.Fatalf("metrics leaked unbounded panic component:\n%s", body)
	}
	for _, comp := range allowlisted {
		wantCount := 1
		if comp == "other" {
			wantCount = 3
		}
		want := `mumbo_panics_total{component="` + comp + `"} ` + string(rune('0'+wantCount))
		if !strings.Contains(body, want) {
			t.Fatalf("metrics missing %q\n%s", want, body)
		}
	}
}

func TestLogRecoveredPanicRedactionAndStackCap(t *testing.T) {
	var logBuf bytes.Buffer
	logger := slog.New(slog.NewJSONHandler(&logBuf, nil))
	metrics := NewMetrics(time.Now().UTC())

	if RecoverPanic(logger, metrics, "http", nil) {
		t.Fatal("expected nil fn not to recover")
	}
	if RecoverPanic(logger, metrics, "http", func() {}) {
		t.Fatal("expected normal fn not to recover")
	}
	if !RecoverPanic(logger, metrics, "unknown-worker", func() {
		panic("super-secret-panic-value")
	}) {
		t.Fatal("expected panicking fn to recover")
	}

	raw := logBuf.String()
	if strings.Contains(raw, "super-secret-panic-value") {
		t.Fatalf("panic log leaked raw payload: %s", raw)
	}
	var entry map[string]any
	if err := json.Unmarshal([]byte(strings.TrimSpace(raw)), &entry); err != nil {
		t.Fatalf("unmarshal panic log: %v", err)
	}
	if entry["component"] != "other" || entry["panic_type"] != "string" {
		t.Fatalf("unexpected panic log entry: %+v", entry)
	}

	longStack := bytes.Repeat([]byte("a"), MaxPanicStackBytes+500)
	capped := CapPanicStack(longStack)
	if len(capped) > MaxPanicStackBytes {
		t.Fatalf("CapPanicStack length = %d, want <= %d", len(capped), MaxPanicStackBytes)
	}
	if !strings.HasSuffix(capped, "\n...[truncated]") {
		t.Fatalf("expected truncated suffix, got tail %q", capped[len(capped)-20:])
	}
}

func TestCheckerRecoversPanickingProbes(t *testing.T) {
	var logBuf bytes.Buffer
	metrics := NewMetrics(time.Now().UTC())
	c := NewChecker(CheckerOptions{
		Timeout:   200 * time.Millisecond,
		LiveKit:   panickingRoomLister{panicVal: "livekit-probe-secret"},
		RedisAddr: "127.0.0.1:6379",
		PersistenceProbe: func(context.Context) error {
			panic("persistence-probe-secret")
		},
		RedisProbe: func(context.Context, string) error {
			panic("redis-probe-secret")
		},
		Metrics: metrics,
		Logger:  slog.New(slog.NewJSONHandler(&logBuf, nil)),
	})

	report := c.Check(context.Background())
	if report.Ready || report.Status != StatusNotReady {
		t.Fatalf("expected not_ready report, got %+v", report)
	}
	if report.Components["persistence"].Status != StatusNotReady || report.Components["persistence"].Ready {
		t.Fatalf("unexpected persistence health: %+v", report.Components["persistence"])
	}
	if report.Components["livekit"].Status != StatusNotReady || report.Components["livekit"].Ready {
		t.Fatalf("unexpected livekit health: %+v", report.Components["livekit"])
	}
	if report.Components["redis"].Status != StatusDegraded || report.Components["redis"].Ready {
		t.Fatalf("unexpected redis health: %+v", report.Components["redis"])
	}

	encoded, err := json.Marshal(report)
	if err != nil {
		t.Fatalf("marshal report: %v", err)
	}
	combined := string(encoded) + "\n" + logBuf.String()
	for _, secret := range []string{"livekit-probe-secret", "persistence-probe-secret", "redis-probe-secret"} {
		if strings.Contains(combined, secret) {
			t.Fatalf("checker output leaked %q: %s", secret, combined)
		}
	}
	if !strings.Contains(string(metrics.Render()), `mumbo_panics_total{component="health_probe"} 3`) {
		t.Fatalf("expected health_probe panic counter = 3:\n%s", metrics.Render())
	}
}
