package config

import (
	"errors"
	"fmt"
	"os"
	"strconv"
	"strings"
	"time"
)

const (
	// DefaultListenAddr is the default HTTP listen address for local development.
	DefaultListenAddr = ":8080"
	// DefaultLiveKitURL is the default LiveKit SFU WebSocket URL for local development.
	DefaultLiveKitURL = "ws://localhost:7880"
	// DefaultLiveKitAPIKey is the default LiveKit dev API key.
	DefaultLiveKitAPIKey = "devkey"
	// DefaultLiveKitAPISecret is the default LiveKit dev API secret.
	DefaultLiveKitAPISecret = "secret"
	// DefaultServerName is the default human-readable server name.
	DefaultServerName = "Mumbo"
	// DefaultServerVersion is the default reported server version.
	DefaultServerVersion = "0.1.0"
	// DefaultProtocolVersion is the HTTP control-plane protocol version.
	DefaultProtocolVersion = "1"
	// DefaultTokenTTL is the default validity window for minted LiveKit join tokens.
	DefaultTokenTTL = 2 * time.Hour
	// DefaultDataPath is the default JSON file path for durable channel storage.
	DefaultDataPath = "./data/channels.json"
	// DefaultLiveKitRPCTimeout is the default HTTP timeout per LiveKit Twirp RPC call.
	DefaultLiveKitRPCTimeout = 5 * time.Second
	// DefaultLiveKitRPCMaxAttempts is the default maximum attempts per LiveKit Twirp RPC call.
	DefaultLiveKitRPCMaxAttempts = 3
	// DefaultLiveKitRPCRetryBaseDelay is the default initial exponential backoff delay.
	DefaultLiveKitRPCRetryBaseDelay = 100 * time.Millisecond
	// DefaultLiveKitRPCRetryMaxDelay is the default cap on exponential backoff delay.
	DefaultLiveKitRPCRetryMaxDelay = 2 * time.Second
	// DefaultMCPEnabled enables the native Streamable HTTP MCP endpoint by default.
	DefaultMCPEnabled = true
	// DefaultMCPPath is the default HTTP path for the Streamable HTTP MCP endpoint.
	DefaultMCPPath = "/mcp"
	// DefaultMCPAllowDebugTools enables synthetic debug MCP tools by default for local dev.
	DefaultMCPAllowDebugTools = true
)

// Config holds runtime configuration for mumbo-server.
type Config struct {
	ListenAddr               string
	LiveKitURL               string
	LiveKitAPIKey            string
	LiveKitAPISecret         string
	LiveKitRPCTimeout        time.Duration
	LiveKitRPCMaxAttempts    int
	LiveKitRPCRetryBaseDelay time.Duration
	LiveKitRPCRetryMaxDelay  time.Duration
	DataPath                 string
	ServerName               string
	ServerVersion            string
	ProtocolVersion          string
	ReadHeaderTimeout        time.Duration
	ReadTimeout              time.Duration
	WriteTimeout             time.Duration
	IdleTimeout              time.Duration
	ShutdownTimeout          time.Duration
	TokenTTL                 time.Duration
	MCPEnabled               bool
	MCPPath                  string
	MCPAuthToken             string
	MCPAllowDebugTools       bool
}

// LoadFromEnv returns a Config populated from environment variables with safe
// local development defaults.
func LoadFromEnv() (Config, error) {
	dataPath := DefaultDataPath
	if raw, ok := os.LookupEnv("MUMBO_DATA_PATH"); ok {
		dataPath = strings.TrimSpace(raw)
	}

	cfg := Config{
		ListenAddr:               envOrDefault("MUMBO_LISTEN_ADDR", DefaultListenAddr),
		LiveKitURL:               envOrDefault("LIVEKIT_URL", DefaultLiveKitURL),
		LiveKitAPIKey:            envOrDefault("LIVEKIT_API_KEY", DefaultLiveKitAPIKey),
		LiveKitAPISecret:         envOrDefault("LIVEKIT_API_SECRET", DefaultLiveKitAPISecret),
		LiveKitRPCTimeout:        DefaultLiveKitRPCTimeout,
		LiveKitRPCMaxAttempts:    DefaultLiveKitRPCMaxAttempts,
		LiveKitRPCRetryBaseDelay: DefaultLiveKitRPCRetryBaseDelay,
		LiveKitRPCRetryMaxDelay:  DefaultLiveKitRPCRetryMaxDelay,
		DataPath:                 dataPath,
		ServerName:               envOrDefault("MUMBO_SERVER_NAME", DefaultServerName),
		ServerVersion:            envOrDefault("MUMBO_SERVER_VERSION", DefaultServerVersion),
		ProtocolVersion:          DefaultProtocolVersion,
		ReadHeaderTimeout:        5 * time.Second,
		ReadTimeout:              15 * time.Second,
		WriteTimeout:             15 * time.Second,
		IdleTimeout:              60 * time.Second,
		ShutdownTimeout:          10 * time.Second,
		TokenTTL:                 DefaultTokenTTL,
		MCPEnabled:               DefaultMCPEnabled,
		MCPPath:                  envOrDefault("MUMBO_MCP_PATH", DefaultMCPPath),
		MCPAuthToken:             strings.TrimSpace(os.Getenv("MUMBO_MCP_AUTH_TOKEN")),
		MCPAllowDebugTools:       DefaultMCPAllowDebugTools,
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_MCP_ENABLED")); raw != "" {
		enabled, err := strconv.ParseBool(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_MCP_ENABLED %q: %w", raw, err)
		}
		cfg.MCPEnabled = enabled
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_MCP_DEBUG_TOOLS")); raw != "" {
		allow, err := strconv.ParseBool(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_MCP_DEBUG_TOOLS %q: %w", raw, err)
		}
		cfg.MCPAllowDebugTools = allow
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_TOKEN_TTL")); raw != "" {
		ttl, err := time.ParseDuration(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_TOKEN_TTL %q: %w", raw, err)
		}
		cfg.TokenTTL = ttl
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_SHUTDOWN_TIMEOUT")); raw != "" {
		timeout, err := time.ParseDuration(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_SHUTDOWN_TIMEOUT %q: %w", raw, err)
		}
		cfg.ShutdownTimeout = timeout
	}

	if raw := strings.TrimSpace(os.Getenv("LIVEKIT_RPC_TIMEOUT")); raw != "" {
		timeout, err := time.ParseDuration(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid LIVEKIT_RPC_TIMEOUT %q: %w", raw, err)
		}
		cfg.LiveKitRPCTimeout = timeout
	}

	if raw := strings.TrimSpace(os.Getenv("LIVEKIT_RPC_MAX_ATTEMPTS")); raw != "" {
		attempts, err := strconv.Atoi(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid LIVEKIT_RPC_MAX_ATTEMPTS %q: %w", raw, err)
		}
		cfg.LiveKitRPCMaxAttempts = attempts
	}

	if raw := strings.TrimSpace(os.Getenv("LIVEKIT_RPC_RETRY_BASE_DELAY")); raw != "" {
		delay, err := time.ParseDuration(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid LIVEKIT_RPC_RETRY_BASE_DELAY %q: %w", raw, err)
		}
		cfg.LiveKitRPCRetryBaseDelay = delay
	}

	if raw := strings.TrimSpace(os.Getenv("LIVEKIT_RPC_RETRY_MAX_DELAY")); raw != "" {
		delay, err := time.ParseDuration(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid LIVEKIT_RPC_RETRY_MAX_DELAY %q: %w", raw, err)
		}
		cfg.LiveKitRPCRetryMaxDelay = delay
	}

	if err := cfg.Validate(); err != nil {
		return Config{}, err
	}
	return cfg, nil
}

// Validate checks that required configuration fields are present and well formed.
func (c Config) Validate() error {
	if strings.TrimSpace(c.ListenAddr) == "" {
		return errors.New("listen address must not be empty")
	}
	if strings.TrimSpace(c.LiveKitURL) == "" {
		return errors.New("LIVEKIT_URL must not be empty")
	}
	if strings.TrimSpace(c.LiveKitAPIKey) == "" {
		return errors.New("LIVEKIT_API_KEY must not be empty")
	}
	if strings.TrimSpace(c.LiveKitAPISecret) == "" {
		return errors.New("LIVEKIT_API_SECRET must not be empty")
	}
	if c.TokenTTL <= 0 {
		return errors.New("token TTL must be positive")
	}
	if c.ShutdownTimeout <= 0 {
		return errors.New("shutdown timeout must be positive")
	}
	if c.LiveKitRPCTimeout <= 0 {
		return errors.New("LIVEKIT_RPC_TIMEOUT must be positive")
	}
	if c.LiveKitRPCMaxAttempts <= 0 {
		return errors.New("LIVEKIT_RPC_MAX_ATTEMPTS must be positive")
	}
	if c.LiveKitRPCRetryBaseDelay < 0 {
		return errors.New("LIVEKIT_RPC_RETRY_BASE_DELAY must be non-negative")
	}
	if c.LiveKitRPCRetryMaxDelay < 0 {
		return errors.New("LIVEKIT_RPC_RETRY_MAX_DELAY must be non-negative")
	}
	if c.LiveKitRPCRetryMaxDelay > 0 && c.LiveKitRPCRetryBaseDelay > c.LiveKitRPCRetryMaxDelay {
		return errors.New("LIVEKIT_RPC_RETRY_MAX_DELAY must be >= LIVEKIT_RPC_RETRY_BASE_DELAY")
	}
	if c.MCPEnabled {
		path := strings.TrimSpace(c.MCPPath)
		if path == "" || !strings.HasPrefix(path, "/") {
			return errors.New("MUMBO_MCP_PATH must be non-empty and start with /")
		}
	}
	return nil
}

func envOrDefault(key, fallback string) string {
	if v := strings.TrimSpace(os.Getenv(key)); v != "" {
		return v
	}
	return fallback
}
