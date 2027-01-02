package observability

import (
	"bytes"
	"fmt"
	"net/http"
	"runtime"
	"slices"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

// ContentTypePrometheus is the Prometheus text exposition format 0.0.4 media type.
const ContentTypePrometheus = "text/plain; version=0.0.4; charset=utf-8"

var defaultHTTPBuckets = []float64{
	0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10,
}

var allowedRouteTemplates = map[string]struct{}{
	"/healthz":                              {},
	"/readyz":                               {},
	"/metrics":                              {},
	"/mcp":                                  {},
	"/api/v1/server":                        {},
	"/api/v1/auth/session":                  {},
	"/api/v1/auth/refresh":                  {},
	"/api/v1/auth/logout":                   {},
	"/api/v1/auth/me":                       {},
	"/api/v1/status":                        {},
	"/api/v1/channels":                      {},
	"/api/v1/channels/{id}":                 {},
	"/api/v1/channels/{id}/messages":        {},
	"/api/v1/channels/{id}/messages/search": {},
	"/api/v1/channels/{id}/messages/{messageId}":                                {},
	"/api/v1/channels/{id}/messages/{messageId}/reactions/{emoji}":              {},
	"/api/v1/channels/{id}/messages/tree":                                       {},
	"/api/v1/channels/{id}/read-cursor":                                         {},
	"/api/v1/channels/{id}/read-cursors":                                        {},
	"/api/v1/channels/{id}/typing":                                              {},
	"/api/v1/channels/{id}/token":                                               {},
	"/api/v1/channels/{id}/token/refresh":                                       {},
	"/api/v1/channels/{id}/audio-mix/preferences":                               {},
	"/api/v1/internal/mixer/heartbeat":                                          {},
	"/api/v1/internal/mixer/assignments":                                        {},
	"/api/v1/internal/mixer/room-token":                                         {},
	"/api/v1/internal/mixer/ack":                                                {},
	"/api/v1/channels/{id}/participants/{identity}/move":                        {},
	"/api/v1/channels/{id}/live":                                                {},
	"/api/v1/channels/{id}/live/token":                                          {},
	"/api/v1/channels/{id}/live/whip":                                           {},
	"/api/v1/channels/{id}/live/whip/{ingressID}":                               {},
	"/api/v1/direct-messages":                                                   {},
	"/api/v1/direct-messages/{identity}":                                        {},
	"/api/v1/direct-messages/{identity}/search":                                 {},
	"/api/v1/direct-messages/{identity}/messages/{messageId}":                   {},
	"/api/v1/direct-messages/{identity}/messages/{messageId}/reactions/{emoji}": {},
	"/api/v1/direct-messages/{identity}/read-cursor":                            {},
	"/api/v1/direct-messages/{identity}/typing":                                 {},
	"/api/v1/attachments":                                                       {},
	"/api/v1/attachments/{id}":                                                  {},
	"/api/v1/attachments/{id}/live-video":                                       {},
	"/api/v1/loopback/session":                                                  {},
	"/api/v1/loopback/session/{session_id}":                                     {},
	"/api/v1/users/{id}/profile":                                                {},
	"/api/v1/users/{id}/avatar":                                                 {},
	"/api/v1/presence":                                                          {},
	"/api/v1/events":                                                            {},
	"/api/v1/webhooks/livekit":                                                  {},
	"/api/v1/admin/auth/login":                                                  {},
	"/api/v1/admin/auth/logout":                                                 {},
	"/api/v1/admin/auth/me":                                                     {},
	"/api/v1/admin/config":                                                      {},
	"/api/v1/admin/overview":                                                    {},
	"/api/v1/admin/rooms":                                                       {},

	"/api/v1/channels/{id}/invites": {},
	"/api/v1/invites/{id}":          {},

	"/api/v1/admin/rooms/{roomName}/participants":                          {},
	"/api/v1/admin/rooms/{roomName}/participants/{identity}/stats":         {},
	"/api/v1/admin/rooms/{roomName}/participants/{identity}/kick":          {},
	"/api/v1/admin/rooms/{roomName}/participants/{identity}/mute":          {},
	"/api/v1/admin/rooms/{roomName}/participants/{identity}/deafen":        {},
	"/api/v1/admin/rooms/{roomName}/participants/{identity}/move":          {},
	"/api/v1/admin/rooms/{roomName}/participants/{identity}/subscriptions": {},
	"/api/v1/admin/rooms/{roomName}/metadata":                              {},
	"/api/v1/admin/rooms/{roomName}/egress/start":                          {},
	"/api/v1/admin/bans":                              {},
	"/api/v1/admin/bans/{id}":                         {},
	"/api/v1/admin/invites":                           {},
	"/api/v1/admin/invites/{id}":                      {},
	"/api/v1/admin/invites/{id}/revoke":               {},
	"/api/v1/admin/allowlist":                         {},
	"/api/v1/admin/allowlist/{identity}":              {},
	"/api/v1/admin/audit":                             {},
	"/api/v1/admin/events/stream":                     {},
	"/api/v1/admin/webhooks/diagnostics":              {},
	"/api/v1/admin/mcp/diagnostics":                   {},
	"/api/v1/admin/channels":                          {},
	"/api/v1/admin/channels/{id}":                     {},
	"/api/v1/admin/channels/{id}/acl":                 {},
	"/api/v1/admin/channels/{id}/role-overrides":      {},
	"/api/v1/admin/channels/{id}/token":               {},
	"/api/v1/admin/channels/{id}/agents":              {},
	"/api/v1/admin/channels/{id}/agents/{dispatchId}": {},
	"/api/v1/admin/nodes":                             {},
	"/api/v1/admin/nodes/{id}":                        {},
	"/api/v1/admin/nodes/{id}/probe":                  {},
	"/api/v1/admin/roles":                             {},
	"/api/v1/admin/roles/{roleId}":                    {},
	"/api/v1/admin/users":                             {},
	"/api/v1/admin/users/{userId}":                    {},
	"/api/v1/admin/egress":                            {},
	"/api/v1/admin/egress/{egressID}/stop":            {},
	"/api/v1/admin/ingress":                           {},
	"/api/v1/admin/ingress/{ingressID}":               {},
	"/api/v1/admin/live":                              {},
	"/api/v1/admin/retention":                         {},
	"/api/v1/admin/retention/sweep":                   {},
	"/api/v1/admin/users/{id}/bio":                    {},
	"/api/v1/admin/attachments/stats":                 {},
	"/api/v1/admin/attachments/{id}":                  {},
}

var allowedWebhookEvents = map[string]struct{}{
	"room_started":                   {},
	"room_finished":                  {},
	"participant_joined":             {},
	"participant_left":               {},
	"participant_connection_aborted": {},
	"track_published":                {},
	"track_unpublished":              {},
	"egress_started":                 {},
	"egress_updated":                 {},
	"egress_ended":                   {},
	"ingress_started":                {},
	"ingress_state_changed":          {},
	"ingress_ended":                  {},
}

var allowedModerationActions = map[string]struct{}{
	"mute":                 {},
	"unmute":               {},
	"deafen":               {},
	"undeafen":             {},
	"kick":                 {},
	"move":                 {},
	"update_metadata":      {},
	"update_subscriptions": {},
	"update_channel":       {},
	"update_channel_acl":   {},
	"delete_room":          {},
}

// StateSnapshot holds point-in-time operational counts read during scrapes.
type StateSnapshot struct {
	Channels           int
	ActiveRooms        int
	ActiveParticipants int
	EventsTotal        uint64
	MCPToolCalls       uint64
	MCPToolErrors      uint64
}

type httpReqKey struct {
	method      string
	route       string
	statusClass string
}

type httpDurKey struct {
	method string
	route  string
}

type histogram struct {
	buckets []uint64
	count   uint64
	sum     float64
}

type webhookKey struct {
	event   string
	outcome string
}

// Metrics is a thread-safe, zero-dependency Prometheus text exposition 0.0.4
// registry with strictly bounded label cardinality.
type Metrics struct {
	mu          sync.Mutex
	startedAt   time.Time
	now         func() time.Time
	snapshotFn  func() StateSnapshot
	extraRoutes map[string]struct{}

	httpRequests           map[httpReqKey]uint64
	httpDurations          map[httpDurKey]*histogram
	tokenMints             map[string]uint64
	webhooks               map[webhookKey]uint64
	mcpCalls               uint64
	mcpErrors              uint64
	moderation             map[string]uint64
	reconcileRuns          map[string]uint64
	reconcileGhostsRemoved uint64
	reconcileMissingAdded  uint64
	reconcileDuration      histogram
	panics                 map[string]uint64
}

// NewMetrics constructs an empty bounded-cardinality Metrics registry.
func NewMetrics(startedAt time.Time) *Metrics {
	if startedAt.IsZero() {
		startedAt = time.Now().UTC()
	}
	return &Metrics{
		startedAt:     startedAt.UTC(),
		now:           func() time.Time { return time.Now().UTC() },
		extraRoutes:   make(map[string]struct{}),
		httpRequests:  make(map[httpReqKey]uint64),
		httpDurations: make(map[httpDurKey]*histogram),
		tokenMints:    map[string]uint64{"ok": 0, "error": 0},
		webhooks:      make(map[webhookKey]uint64),
		moderation:    make(map[string]uint64),
		reconcileRuns: map[string]uint64{"ok": 0, "error": 0, "skipped": 0},
		reconcileDuration: histogram{
			buckets: make([]uint64, len(defaultHTTPBuckets)),
		},
		panics: make(map[string]uint64),
	}
}

// SetSnapshotProvider wires a callback supplying live operational gauges on scrape.
func (m *Metrics) SetSnapshotProvider(fn func() StateSnapshot) {
	if m == nil {
		return
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	m.snapshotFn = fn
}

// RegisterRouteTemplate allowlists an additional static route template (such as
// a custom MUMBO_MCP_PATH) so HTTP metrics remain bounded without falling back to "other".
func (m *Metrics) RegisterRouteTemplate(pattern string) {
	if m == nil {
		return
	}
	cleaned := stripMethodPrefix(pattern)
	if cleaned == "" || !strings.HasPrefix(cleaned, "/") {
		return
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	m.extraRoutes[cleaned] = struct{}{}
}

// ObserveHTTP records a completed HTTP request labeled strictly by method,
// normalized route template, and status class.
func (m *Metrics) ObserveHTTP(method, pattern string, statusCode int, duration time.Duration) {
	if m == nil {
		return
	}
	normMethod := normalizeHTTPMethod(method)
	normStatus := statusClass(statusCode)
	secs := duration.Seconds()
	if secs < 0 {
		secs = 0
	}

	m.mu.Lock()
	defer m.mu.Unlock()

	normRoute := m.normalizeRouteLocked(pattern)
	m.httpRequests[httpReqKey{
		method:      normMethod,
		route:       normRoute,
		statusClass: normStatus,
	}]++

	dk := httpDurKey{method: normMethod, route: normRoute}
	h, ok := m.httpDurations[dk]
	if !ok {
		h = &histogram{buckets: make([]uint64, len(defaultHTTPBuckets))}
		m.httpDurations[dk] = h
	}
	h.count++
	h.sum += secs
	for i, upper := range defaultHTTPBuckets {
		if secs <= upper {
			h.buckets[i]++
		}
	}
}

// RecordTokenMint increments the token mint counter by bounded outcome ("ok"|"error").
func (m *Metrics) RecordTokenMint(ok bool) {
	if m == nil {
		return
	}
	outcome := "error"
	if ok {
		outcome = "ok"
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	m.tokenMints[outcome]++
}

// RecordWebhookEvent increments the webhook counter by allowlisted event type and outcome.
func (m *Metrics) RecordWebhookEvent(eventType string, verified bool) {
	if m == nil {
		return
	}
	outcome := "failed"
	if verified {
		outcome = "verified"
	}
	ev := NormalizeWebhookEvent(eventType)
	m.mu.Lock()
	defer m.mu.Unlock()
	m.webhooks[webhookKey{event: ev, outcome: outcome}]++
}

// RecordMCPToolCall increments MCP tool call and optional error counters.
func (m *Metrics) RecordMCPToolCall(isError bool) {
	if m == nil {
		return
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	m.mcpCalls++
	if isError {
		m.mcpErrors++
	}
}

// RecordModerationAction increments moderation action counters using a bounded allowlist.
func (m *Metrics) RecordModerationAction(action string) {
	if m == nil {
		return
	}
	label := NormalizeModerationAction(action)
	m.mu.Lock()
	defer m.mu.Unlock()
	m.moderation[label]++
}

// RecordPanic increments the recovered panic counter using a strictly bounded component allowlist.
func (m *Metrics) RecordPanic(component string) {
	if m == nil {
		return
	}
	label := NormalizePanicComponent(component)
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.panics == nil {
		m.panics = make(map[string]uint64)
	}
	m.panics[label]++
}

// RecordPresenceReconcile records a single presence reconciliation attempt with
// bounded result labels ("ok", "error", "skipped"). Skipped runs increment only
// the skipped counter and do not pollute the duration histogram.
func (m *Metrics) RecordPresenceReconcile(result string, ghostsRemoved, missingAdded int, duration time.Duration) {
	if m == nil {
		return
	}
	label := NormalizeReconcileResult(result)
	m.mu.Lock()
	defer m.mu.Unlock()
	m.reconcileRuns[label]++
	if ghostsRemoved > 0 {
		m.reconcileGhostsRemoved += uint64(ghostsRemoved)
	}
	if missingAdded > 0 {
		m.reconcileMissingAdded += uint64(missingAdded)
	}
	if label == "skipped" {
		return
	}
	secs := duration.Seconds()
	if secs < 0 {
		secs = 0
	}
	m.reconcileDuration.count++
	m.reconcileDuration.sum += secs
	for i, upper := range defaultHTTPBuckets {
		if secs <= upper {
			m.reconcileDuration.buckets[i]++
		}
	}
}

// NormalizeReconcileResult maps a reconciliation outcome string into a bounded label.
func NormalizeReconcileResult(result string) string {
	switch strings.TrimSpace(strings.ToLower(result)) {
	case "ok", "error", "skipped":
		return strings.TrimSpace(strings.ToLower(result))
	default:
		return "other"
	}
}

// NormalizeRoutePattern maps a Go ServeMux pattern to a bounded route template label.
func NormalizeRoutePattern(pattern string) string {
	cleaned := stripMethodPrefix(pattern)
	if cleaned == "" {
		return "unmatched"
	}
	if _, ok := allowedRouteTemplates[cleaned]; ok {
		return cleaned
	}
	return "other"
}

// NormalizeWebhookEvent maps an arbitrary webhook event string into a bounded label.
func NormalizeWebhookEvent(eventType string) string {
	ev := strings.TrimSpace(strings.ToLower(eventType))
	if ev == "" {
		return "unknown"
	}
	if _, ok := allowedWebhookEvents[ev]; ok {
		return ev
	}
	return "other"
}

// NormalizeModerationAction maps a moderation action name into a bounded label.
func NormalizeModerationAction(action string) string {
	a := strings.TrimSpace(strings.ToLower(action))
	if _, ok := allowedModerationActions[a]; ok {
		return a
	}
	return "other"
}

func (m *Metrics) normalizeRouteLocked(pattern string) string {
	cleaned := stripMethodPrefix(pattern)
	if cleaned == "" {
		return "unmatched"
	}
	if _, ok := allowedRouteTemplates[cleaned]; ok {
		return cleaned
	}
	if _, ok := m.extraRoutes[cleaned]; ok {
		return cleaned
	}
	return "other"
}

// Handler returns an http.Handler serving Prometheus text format 0.0.4.
func (m *Metrics) Handler() http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", ContentTypePrometheus)
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("X-Content-Type-Options", "nosniff")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(m.Render())
	})
}

// Render encodes all collected metrics in Prometheus text exposition format 0.0.4.
func (m *Metrics) Render() []byte {
	var buf bytes.Buffer
	if m == nil {
		return nil
	}

	var (
		mem        runtime.MemStats
		goroutines = runtime.NumGoroutine()
	)
	runtime.ReadMemStats(&mem)

	m.mu.Lock()
	snapshotFn := m.snapshotFn
	uptime := m.now().Sub(m.startedAt).Seconds()
	if uptime < 0 {
		uptime = 0
	}

	httpReq := make(map[httpReqKey]uint64, len(m.httpRequests))
	for k, v := range m.httpRequests {
		httpReq[k] = v
	}
	httpDur := make(map[httpDurKey]histogram, len(m.httpDurations))
	for k, v := range m.httpDurations {
		httpDur[k] = histogram{
			buckets: slices.Clone(v.buckets),
			count:   v.count,
			sum:     v.sum,
		}
	}
	tokens := make(map[string]uint64, len(m.tokenMints))
	for k, v := range m.tokenMints {
		tokens[k] = v
	}
	webhooks := make(map[webhookKey]uint64, len(m.webhooks))
	for k, v := range m.webhooks {
		webhooks[k] = v
	}
	mcpCalls := m.mcpCalls
	mcpErrors := m.mcpErrors
	moderation := make(map[string]uint64, len(m.moderation))
	for k, v := range m.moderation {
		moderation[k] = v
	}
	reconcileRuns := make(map[string]uint64, len(m.reconcileRuns))
	for k, v := range m.reconcileRuns {
		reconcileRuns[k] = v
	}
	reconcileGhostsRemoved := m.reconcileGhostsRemoved
	reconcileMissingAdded := m.reconcileMissingAdded
	reconcileDur := histogram{
		buckets: slices.Clone(m.reconcileDuration.buckets),
		count:   m.reconcileDuration.count,
		sum:     m.reconcileDuration.sum,
	}
	panics := make(map[string]uint64, len(m.panics))
	for k, v := range m.panics {
		panics[k] = v
	}
	m.mu.Unlock()

	var snap StateSnapshot
	if snapshotFn != nil {
		snap = snapshotFn()
	}
	totalMCPCalls := mcpCalls + snap.MCPToolCalls
	totalMCPErrors := mcpErrors + snap.MCPToolErrors

	writeHeader(&buf, "mumbo_server_uptime_seconds", "gauge", "Control-plane process uptime in seconds.")
	fmt.Fprintf(&buf, "mumbo_server_uptime_seconds %s\n", formatFloat(uptime))

	writeHeader(&buf, "mumbo_go_goroutines", "gauge", "Number of goroutines that currently exist.")
	fmt.Fprintf(&buf, "mumbo_go_goroutines %d\n", goroutines)

	writeHeader(&buf, "mumbo_go_mem_alloc_bytes", "gauge", "Bytes of allocated heap objects.")
	fmt.Fprintf(&buf, "mumbo_go_mem_alloc_bytes %d\n", mem.Alloc)

	writeHeader(&buf, "mumbo_go_mem_sys_bytes", "gauge", "Total bytes of memory obtained from the OS.")
	fmt.Fprintf(&buf, "mumbo_go_mem_sys_bytes %d\n", mem.Sys)

	writeHeader(&buf, "mumbo_go_gc_cycles_total", "counter", "Total number of completed GC cycles.")
	fmt.Fprintf(&buf, "mumbo_go_gc_cycles_total %d\n", mem.NumGC)

	writeHeader(&buf, "mumbo_channels_total", "gauge", "Total number of configured channels.")
	fmt.Fprintf(&buf, "mumbo_channels_total %d\n", snap.Channels)

	writeHeader(&buf, "mumbo_active_rooms", "gauge", "Number of active rooms tracked in presence.")
	fmt.Fprintf(&buf, "mumbo_active_rooms %d\n", snap.ActiveRooms)

	writeHeader(&buf, "mumbo_active_participants", "gauge", "Number of active participants tracked in presence.")
	fmt.Fprintf(&buf, "mumbo_active_participants %d\n", snap.ActiveParticipants)

	writeHeader(&buf, "mumbo_events_total", "gauge", "Total diagnostic events recorded since startup or last reset.")
	fmt.Fprintf(&buf, "mumbo_events_total %d\n", snap.EventsTotal)

	writeHeader(&buf, "mumbo_http_requests_total", "counter", "Total HTTP requests processed, labeled by method, route template, and status class.")
	reqKeys := make([]httpReqKey, 0, len(httpReq))
	for k := range httpReq {
		reqKeys = append(reqKeys, k)
	}
	sort.Slice(reqKeys, func(i, j int) bool {
		if reqKeys[i].method != reqKeys[j].method {
			return reqKeys[i].method < reqKeys[j].method
		}
		if reqKeys[i].route != reqKeys[j].route {
			return reqKeys[i].route < reqKeys[j].route
		}
		return reqKeys[i].statusClass < reqKeys[j].statusClass
	})
	for _, k := range reqKeys {
		fmt.Fprintf(&buf, "mumbo_http_requests_total{method=\"%s\",route=\"%s\",status_class=\"%s\"} %d\n",
			escapeLabel(k.method), escapeLabel(k.route), escapeLabel(k.statusClass), httpReq[k])
	}

	writeHeader(&buf, "mumbo_http_request_duration_seconds", "histogram", "HTTP request latency distribution in seconds, labeled by method and route template.")
	durKeys := make([]httpDurKey, 0, len(httpDur))
	for k := range httpDur {
		durKeys = append(durKeys, k)
	}
	sort.Slice(durKeys, func(i, j int) bool {
		if durKeys[i].method != durKeys[j].method {
			return durKeys[i].method < durKeys[j].method
		}
		return durKeys[i].route < durKeys[j].route
	})
	for _, k := range durKeys {
		h := httpDur[k]
		baseLabels := fmt.Sprintf("method=\"%s\",route=\"%s\"", escapeLabel(k.method), escapeLabel(k.route))
		for i, upper := range defaultHTTPBuckets {
			fmt.Fprintf(&buf, "mumbo_http_request_duration_seconds_bucket{%s,le=\"%s\"} %d\n",
				baseLabels, formatFloat(upper), h.buckets[i])
		}
		fmt.Fprintf(&buf, "mumbo_http_request_duration_seconds_bucket{%s,le=\"+Inf\"} %d\n", baseLabels, h.count)
		fmt.Fprintf(&buf, "mumbo_http_request_duration_seconds_sum{%s} %s\n", baseLabels, formatFloat(h.sum))
		fmt.Fprintf(&buf, "mumbo_http_request_duration_seconds_count{%s} %d\n", baseLabels, h.count)
	}

	writeHeader(&buf, "mumbo_token_mints_total", "counter", "Total LiveKit join token mint attempts by outcome.")
	tokenKeys := make([]string, 0, len(tokens))
	for k := range tokens {
		tokenKeys = append(tokenKeys, k)
	}
	sort.Strings(tokenKeys)
	for _, k := range tokenKeys {
		fmt.Fprintf(&buf, "mumbo_token_mints_total{outcome=\"%s\"} %d\n", escapeLabel(k), tokens[k])
	}

	writeHeader(&buf, "mumbo_webhook_events_total", "counter", "Total inbound LiveKit webhook events by normalized event type and verification outcome.")
	whKeys := make([]webhookKey, 0, len(webhooks))
	for k := range webhooks {
		whKeys = append(whKeys, k)
	}
	sort.Slice(whKeys, func(i, j int) bool {
		if whKeys[i].event != whKeys[j].event {
			return whKeys[i].event < whKeys[j].event
		}
		return whKeys[i].outcome < whKeys[j].outcome
	})
	for _, k := range whKeys {
		fmt.Fprintf(&buf, "mumbo_webhook_events_total{event=\"%s\",outcome=\"%s\"} %d\n",
			escapeLabel(k.event), escapeLabel(k.outcome), webhooks[k])
	}

	writeHeader(&buf, "mumbo_mcp_tool_calls_total", "counter", "Total MCP tool calls executed.")
	fmt.Fprintf(&buf, "mumbo_mcp_tool_calls_total %d\n", totalMCPCalls)

	writeHeader(&buf, "mumbo_mcp_tool_errors_total", "counter", "Total MCP tool calls that returned an error.")
	fmt.Fprintf(&buf, "mumbo_mcp_tool_errors_total %d\n", totalMCPErrors)

	writeHeader(&buf, "mumbo_moderation_actions_total", "counter", "Total moderation actions executed by normalized action type.")
	modKeys := make([]string, 0, len(moderation))
	for k := range moderation {
		modKeys = append(modKeys, k)
	}
	sort.Strings(modKeys)
	for _, k := range modKeys {
		fmt.Fprintf(&buf, "mumbo_moderation_actions_total{action=\"%s\"} %d\n", escapeLabel(k), moderation[k])
	}

	writeHeader(&buf, "mumbo_presence_reconcile_runs_total", "counter", "Total LiveKit room-to-presence reconciliation runs by result.")
	recKeys := make([]string, 0, len(reconcileRuns))
	for k := range reconcileRuns {
		recKeys = append(recKeys, k)
	}
	sort.Strings(recKeys)
	for _, k := range recKeys {
		fmt.Fprintf(&buf, "mumbo_presence_reconcile_runs_total{result=\"%s\"} %d\n", escapeLabel(k), reconcileRuns[k])
	}

	writeHeader(&buf, "mumbo_presence_reconcile_ghosts_removed_total", "counter", "Total ghost participants removed by presence reconciliation.")
	fmt.Fprintf(&buf, "mumbo_presence_reconcile_ghosts_removed_total %d\n", reconcileGhostsRemoved)

	writeHeader(&buf, "mumbo_presence_reconcile_missing_added_total", "counter", "Total missing participants added by presence reconciliation.")
	fmt.Fprintf(&buf, "mumbo_presence_reconcile_missing_added_total %d\n", reconcileMissingAdded)

	writeHeader(&buf, "mumbo_presence_reconcile_duration_seconds", "histogram", "Presence reconciliation duration distribution in seconds.")
	for i, upper := range defaultHTTPBuckets {
		fmt.Fprintf(&buf, "mumbo_presence_reconcile_duration_seconds_bucket{le=\"%s\"} %d\n", formatFloat(upper), reconcileDur.buckets[i])
	}
	fmt.Fprintf(&buf, "mumbo_presence_reconcile_duration_seconds_bucket{le=\"+Inf\"} %d\n", reconcileDur.count)
	fmt.Fprintf(&buf, "mumbo_presence_reconcile_duration_seconds_sum %s\n", formatFloat(reconcileDur.sum))
	fmt.Fprintf(&buf, "mumbo_presence_reconcile_duration_seconds_count %d\n", reconcileDur.count)

	writeHeader(&buf, "mumbo_panics_total", "counter", "Total recovered panics by normalized component.")
	panicKeys := make([]string, 0, len(panics))
	for k := range panics {
		panicKeys = append(panicKeys, k)
	}
	sort.Strings(panicKeys)
	for _, k := range panicKeys {
		fmt.Fprintf(&buf, "mumbo_panics_total{component=\"%s\"} %d\n", escapeLabel(k), panics[k])
	}

	return buf.Bytes()
}

func writeHeader(buf *bytes.Buffer, name, metricType, help string) {
	fmt.Fprintf(buf, "# HELP %s %s\n", name, help)
	fmt.Fprintf(buf, "# TYPE %s %s\n", name, metricType)
}

func escapeLabel(v string) string {
	v = strings.ReplaceAll(v, `\`, `\\`)
	v = strings.ReplaceAll(v, "\n", `\n`)
	v = strings.ReplaceAll(v, `"`, `\"`)
	return v
}

func formatFloat(v float64) string {
	return strconv.FormatFloat(v, 'f', -1, 64)
}

func stripMethodPrefix(pattern string) string {
	cleaned := strings.TrimSpace(pattern)
	if cleaned == "" {
		return ""
	}
	if method, rest, ok := strings.Cut(cleaned, " "); ok && isHTTPMethodToken(method) {
		return strings.TrimSpace(rest)
	}
	return cleaned
}

func isHTTPMethodToken(s string) bool {
	switch s {
	case http.MethodGet, http.MethodHead, http.MethodPost, http.MethodPut,
		http.MethodPatch, http.MethodDelete, http.MethodOptions, http.MethodConnect, http.MethodTrace:
		return true
	default:
		return false
	}
}

func normalizeHTTPMethod(method string) string {
	switch strings.ToUpper(strings.TrimSpace(method)) {
	case http.MethodGet, http.MethodHead, http.MethodPost, http.MethodPut,
		http.MethodPatch, http.MethodDelete, http.MethodOptions:
		return strings.ToUpper(strings.TrimSpace(method))
	default:
		return "OTHER"
	}
}

func statusClass(code int) string {
	switch {
	case code >= 200 && code < 300:
		return "2xx"
	case code >= 300 && code < 400:
		return "3xx"
	case code >= 400 && code < 500:
		return "4xx"
	case code >= 500 && code < 600:
		return "5xx"
	default:
		return "other"
	}
}
