// Package nodes implements Mumbo's distributed Media Node Registry, persistence
// adapters, strict credential redaction, URL/capability validation, and live
// per-node LiveKit client lifecycle management.
package nodes

import (
	"errors"
	"fmt"
	"net/url"
	"regexp"
	"slices"
	"strings"
	"time"
)

const (
	// DefaultNodeID is the stable identifier for the auto-seeded default media node.
	DefaultNodeID = "default"

	// CapabilityVoice marks a node eligible to host channel voice rooms (`mumbo-<id>`).
	CapabilityVoice = "voice"
	// CapabilityStream marks a node eligible to host live video/screen-share/WHIP rooms (`mumbo-live-<id>` or shared).
	CapabilityStream = "stream"

	// HealthUnknown indicates the node has not been probed yet.
	HealthUnknown = "unknown"
	// HealthHealthy indicates the most recent bounded probe succeeded.
	HealthHealthy = "healthy"
	// HealthDegraded indicates the node responded with elevated latency or partial errors.
	HealthDegraded = "degraded"
	// HealthUnhealthy indicates the most recent bounded probe failed.
	HealthUnhealthy = "unhealthy"

	// MaxNodeNameLength bounds display name rune length.
	MaxNodeNameLength = 128
	// MaxRegionLength bounds region label rune length.
	MaxRegionLength = 64
	// DefaultProbeTimeout bounds admin health probe RPC latency.
	DefaultProbeTimeout = 5 * time.Second
)

var (
	// ErrNotFound indicates the requested media node ID does not exist.
	ErrNotFound = errors.New("media node not found")
	// ErrAlreadyExists indicates a media node with the same ID already exists.
	ErrAlreadyExists = errors.New("media node already exists")
	// ErrDuplicateAPIKey indicates another media node already owns the api_key.
	ErrDuplicateAPIKey = errors.New("api_key is already assigned to another media node")
	// ErrDefaultNodeProtected indicates the default media node cannot be deleted or disabled.
	ErrDefaultNodeProtected = errors.New("default media node is protected")
	// ErrNodeDisabled indicates a referenced media node is disabled.
	ErrNodeDisabled = errors.New("media node is disabled")
	// ErrCapabilityMismatch indicates a media node does not advertise the required capability.
	ErrCapabilityMismatch = errors.New("media node lacks required capability")
	// ErrInvalidInput indicates malformed media node fields or URLs.
	ErrInvalidInput = errors.New("invalid media node input")
	// ErrWebhookNodeNotFound indicates a webhook JWT iss did not match any registered node.
	ErrWebhookNodeNotFound = errors.New("webhook api_key does not match any registered media node")
)

var nodeIDPattern = regexp.MustCompile(`^[a-z0-9][a-z0-9_-]{0,62}$`)

// MediaNode represents a registered LiveKit SFU node.
// APIKey and APISecret are tagged json:"-" so they can never be accidentally
// serialized over HTTP, SSE, audit logs, or MCP outputs.
type MediaNode struct {
	ID              string     `json:"id"`
	Name            string     `json:"name"`
	Region          string     `json:"region,omitempty"`
	WSURL           string     `json:"ws_url"`
	APIURL          string     `json:"api_url,omitempty"`
	PublicWHIPURL   string     `json:"public_whip_url,omitempty"`
	APIKey          string     `json:"-"`
	APISecret       string     `json:"-"`
	Capabilities    []string   `json:"capabilities"`
	Enabled         bool       `json:"enabled"`
	IsDefault       bool       `json:"is_default"`
	Priority        int        `json:"priority"`
	MaxRooms        int        `json:"max_rooms"`
	HealthStatus    string     `json:"health_status"`
	HealthLatencyMs int64      `json:"health_latency_ms"`
	LastProbeAt     *time.Time `json:"last_probe_at,omitempty"`
	CreatedAt       time.Time  `json:"created_at"`
	UpdatedAt       time.Time  `json:"updated_at"`
}

// RedactedNode is the safe public/admin/MCP representation of a MediaNode.
// Neither api_secret nor raw api_key is ever exposed.
type RedactedNode struct {
	ID                 string     `json:"id"`
	Name               string     `json:"name"`
	Region             string     `json:"region,omitempty"`
	WSURL              string     `json:"ws_url"`
	APIURL             string     `json:"api_url,omitempty"`
	PublicWHIPURL      string     `json:"public_whip_url,omitempty"`
	HasAPIKey          bool       `json:"has_api_key"`
	APIKeyHint         string     `json:"api_key_hint,omitempty"`
	HasAPISecret       bool       `json:"has_api_secret"`
	Capabilities       []string   `json:"capabilities"`
	Enabled            bool       `json:"enabled"`
	IsDefault          bool       `json:"is_default"`
	Priority           int        `json:"priority"`
	MaxRooms           int        `json:"max_rooms"`
	HealthStatus       string     `json:"health_status"`
	HealthLatencyMs    int64      `json:"health_latency_ms"`
	LastProbeAt        *time.Time `json:"last_probe_at,omitempty"`
	VoiceChannelCount  int        `json:"voice_channel_count,omitempty"`
	StreamChannelCount int        `json:"stream_channel_count,omitempty"`
	CreatedAt          time.Time  `json:"created_at"`
	UpdatedAt          time.Time  `json:"updated_at"`
}

// HasCapability reports whether the node advertises cap.
func (n MediaNode) HasCapability(cap string) bool {
	want := strings.ToLower(strings.TrimSpace(cap))
	for _, c := range n.Capabilities {
		if strings.EqualFold(strings.TrimSpace(c), want) {
			return true
		}
	}
	return false
}

// EffectiveAPIURL returns APIURL when configured, otherwise WSURL (which
// livekit.NormalizeHTTPBaseURL converts to http(s)).
func (n MediaNode) EffectiveAPIURL() string {
	if trimmed := strings.TrimSpace(n.APIURL); trimmed != "" {
		return trimmed
	}
	return strings.TrimSpace(n.WSURL)
}

// Redact converts a MediaNode into a secret-free RedactedNode.
func (n MediaNode) Redact() RedactedNode {
	caps := make([]string, len(n.Capabilities))
	copy(caps, n.Capabilities)
	var lastProbe *time.Time
	if n.LastProbeAt != nil {
		ts := n.LastProbeAt.UTC()
		lastProbe = &ts
	}
	return RedactedNode{
		ID:              n.ID,
		Name:            n.Name,
		Region:          n.Region,
		WSURL:           n.WSURL,
		APIURL:          n.APIURL,
		PublicWHIPURL:   n.PublicWHIPURL,
		HasAPIKey:       strings.TrimSpace(n.APIKey) != "",
		APIKeyHint:      maskAPIKey(n.APIKey),
		HasAPISecret:    strings.TrimSpace(n.APISecret) != "",
		Capabilities:    caps,
		Enabled:         n.Enabled,
		IsDefault:       n.IsDefault,
		Priority:        n.Priority,
		MaxRooms:        n.MaxRooms,
		HealthStatus:    normalizeHealthStatus(n.HealthStatus),
		HealthLatencyMs: n.HealthLatencyMs,
		LastProbeAt:     lastProbe,
		CreatedAt:       n.CreatedAt.UTC(),
		UpdatedAt:       n.UpdatedAt.UTC(),
	}
}

func maskAPIKey(raw string) string {
	key := strings.TrimSpace(raw)
	if key == "" {
		return ""
	}
	if len(key) < 8 {
		return "****"
	}
	return "****" + key[len(key)-4:]
}

func normalizeHealthStatus(raw string) string {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case HealthHealthy:
		return HealthHealthy
	case HealthDegraded:
		return HealthDegraded
	case HealthUnhealthy:
		return HealthUnhealthy
	default:
		return HealthUnknown
	}
}

// CreateRequest describes parameters for registering a new media node.
type CreateRequest struct {
	ID            string   `json:"id"`
	Name          string   `json:"name"`
	Region        string   `json:"region,omitempty"`
	WSURL         string   `json:"ws_url"`
	APIURL        string   `json:"api_url,omitempty"`
	PublicWHIPURL string   `json:"public_whip_url,omitempty"`
	APIKey        string   `json:"api_key"`
	APISecret     string   `json:"api_secret"`
	Capabilities  []string `json:"capabilities"`
	Enabled       *bool    `json:"enabled,omitempty"`
	Priority      int      `json:"priority,omitempty"`
	MaxRooms      int      `json:"max_rooms,omitempty"`
}

// UpdateRequest describes a partial update to an existing media node.
// Omitted APISecret preserves the existing secret; non-empty rotates it atomically.
type UpdateRequest struct {
	Name          *string   `json:"name,omitempty"`
	Region        *string   `json:"region,omitempty"`
	WSURL         *string   `json:"ws_url,omitempty"`
	APIURL        *string   `json:"api_url,omitempty"`
	PublicWHIPURL *string   `json:"public_whip_url,omitempty"`
	APIKey        *string   `json:"api_key,omitempty"`
	APISecret     *string   `json:"api_secret,omitempty"`
	Capabilities  *[]string `json:"capabilities,omitempty"`
	Enabled       *bool     `json:"enabled,omitempty"`
	Priority      *int      `json:"priority,omitempty"`
	MaxRooms      *int      `json:"max_rooms,omitempty"`
}

// ProbeResult captures the sanitized outcome of a bounded Twirp ListRooms probe.
type ProbeResult struct {
	NodeID       string    `json:"node_id"`
	Status       string    `json:"status"`
	LatencyMs    int64     `json:"latency_ms"`
	RoomCount    int       `json:"room_count"`
	ErrorMessage string    `json:"error_message,omitempty"`
	ProbedAt     time.Time `json:"probed_at"`
}

// DefaultNodeConfig carries single-node env configuration used to auto-seed
// the default media node when the registry is empty.
type DefaultNodeConfig struct {
	WSURL         string
	APIURL        string
	PublicWHIPURL string
	APIKey        string
	APISecret     string
	Region        string
	Name          string
}

// ValidateNodeID enforces a clean, lowercase, URL-safe node identifier.
func ValidateNodeID(raw string) (string, error) {
	id := strings.TrimSpace(raw)
	if !nodeIDPattern.MatchString(id) {
		return "", fmt.Errorf("%w: id must match ^[a-z0-9][a-z0-9_-]{0,62}$", ErrInvalidInput)
	}
	return id, nil
}

// ValidateWSURL requires ws:// or wss:// with a non-empty host and rejects embedded userinfo credentials.
func ValidateWSURL(raw string) (string, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "", fmt.Errorf("%w: ws_url is required", ErrInvalidInput)
	}
	u, err := url.Parse(trimmed)
	if err != nil {
		return "", fmt.Errorf("%w: invalid ws_url", ErrInvalidInput)
	}
	if u.User != nil {
		return "", fmt.Errorf("%w: ws_url must not contain embedded userinfo credentials", ErrInvalidInput)
	}
	scheme := strings.ToLower(u.Scheme)
	if (scheme != "ws" && scheme != "wss") || u.Host == "" {
		return "", fmt.Errorf("%w: ws_url must use ws or wss scheme with a non-empty host", ErrInvalidInput)
	}
	u.Scheme = scheme
	u.RawQuery = ""
	u.Fragment = ""
	return strings.TrimRight(u.String(), "/"), nil
}

// ValidateHTTPURL requires http:// or https:// with a non-empty host and rejects embedded userinfo credentials.
func ValidateHTTPURL(field, raw string) (string, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "", nil
	}
	u, err := url.Parse(trimmed)
	if err != nil {
		return "", fmt.Errorf("%w: invalid %s", ErrInvalidInput, field)
	}
	if u.User != nil {
		return "", fmt.Errorf("%w: %s must not contain embedded userinfo credentials", ErrInvalidInput, field)
	}
	scheme := strings.ToLower(u.Scheme)
	if (scheme != "http" && scheme != "https") || u.Host == "" {
		return "", fmt.Errorf("%w: %s must use http or https scheme with a non-empty host", ErrInvalidInput, field)
	}
	u.Scheme = scheme
	u.RawQuery = ""
	u.Fragment = ""
	return strings.TrimRight(u.String(), "/"), nil
}

// NormalizeCapabilities validates, deduplicates, and canonically orders capabilities.
func NormalizeCapabilities(caps []string) ([]string, error) {
	if len(caps) == 0 {
		return nil, fmt.Errorf("%w: capabilities must contain at least one of \"voice\" or \"stream\"", ErrInvalidInput)
	}
	out := make([]string, 0, len(caps))
	for _, raw := range caps {
		c := strings.ToLower(strings.TrimSpace(raw))
		switch c {
		case CapabilityVoice, CapabilityStream:
			if !slices.Contains(out, c) {
				out = append(out, c)
			}
		default:
			return nil, fmt.Errorf("%w: unsupported capability %q (expected \"voice\" or \"stream\")", ErrInvalidInput, raw)
		}
	}
	// Canonical order: voice, then stream.
	ordered := make([]string, 0, len(out))
	if slices.Contains(out, CapabilityVoice) {
		ordered = append(ordered, CapabilityVoice)
	}
	if slices.Contains(out, CapabilityStream) {
		ordered = append(ordered, CapabilityStream)
	}
	return ordered, nil
}

func cloneNode(n MediaNode) MediaNode {
	if n.Capabilities != nil {
		caps := make([]string, len(n.Capabilities))
		copy(caps, n.Capabilities)
		n.Capabilities = caps
	}
	if n.LastProbeAt != nil {
		ts := n.LastProbeAt.UTC()
		n.LastProbeAt = &ts
	}
	return n
}
