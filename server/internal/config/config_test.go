package config

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestLoadFromEnvDataPath(t *testing.T) {
	t.Setenv("LIVEKIT_URL", "ws://127.0.0.1:7880")
	t.Setenv("LIVEKIT_API_KEY", "devkey")
	t.Setenv("LIVEKIT_API_SECRET", "secret")

	cfg, err := LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv default: %v", err)
	}
	if cfg.DataPath != DefaultDataPath {
		t.Fatalf("expected default DataPath %q, got %q", DefaultDataPath, cfg.DataPath)
	}

	t.Setenv("MUMBO_DATA_PATH", "")
	cfg, err = LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv empty data path: %v", err)
	}
	if cfg.DataPath != "" {
		t.Fatalf("expected empty DataPath for in-memory mode, got %q", cfg.DataPath)
	}

	t.Setenv("MUMBO_DATA_PATH", "/tmp/custom-channels.json")
	cfg, err = LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv custom data path: %v", err)
	}
	if cfg.DataPath != "/tmp/custom-channels.json" {
		t.Fatalf("expected custom DataPath, got %q", cfg.DataPath)
	}
}

func TestLoadFromEnvPolicyPath(t *testing.T) {
	t.Setenv("LIVEKIT_URL", "ws://127.0.0.1:7880")
	t.Setenv("LIVEKIT_API_KEY", "devkey")
	t.Setenv("LIVEKIT_API_SECRET", "secret")

	cfg, err := LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv default policy path: %v", err)
	}
	if cfg.PolicyPath != "" {
		t.Fatalf("expected empty default PolicyPath, got %q", cfg.PolicyPath)
	}
	if cfg.FieldSource("MUMBO_POLICY_PATH") != "default" {
		t.Fatalf("expected default source, got %q", cfg.FieldSource("MUMBO_POLICY_PATH"))
	}

	t.Setenv("MUMBO_POLICY_PATH", "/tmp/custom-policy.json")
	cfg, err = LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv custom policy path: %v", err)
	}
	if cfg.PolicyPath != "/tmp/custom-policy.json" {
		t.Fatalf("expected custom PolicyPath, got %q", cfg.PolicyPath)
	}
	if cfg.FieldSource("MUMBO_POLICY_PATH") != "env" {
		t.Fatalf("expected env source, got %q", cfg.FieldSource("MUMBO_POLICY_PATH"))
	}
}

func TestLoadFromEnvProfileAndAvatarConfig(t *testing.T) {
	t.Setenv("LIVEKIT_URL", "ws://127.0.0.1:7880")
	t.Setenv("LIVEKIT_API_KEY", "devkey")
	t.Setenv("LIVEKIT_API_SECRET", "secret")

	cfg, err := LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv defaults: %v", err)
	}
	if cfg.AvatarMaxBytes != DefaultAvatarMaxBytes {
		t.Fatalf("expected default AvatarMaxBytes %d, got %d", DefaultAvatarMaxBytes, cfg.AvatarMaxBytes)
	}

	t.Setenv("MUMBO_PROFILE_PATH", "/tmp/profiles.json")
	t.Setenv("MUMBO_AVATAR_DIR", "/tmp/avatars")
	t.Setenv("MUMBO_AVATAR_MAX_BYTES", "524288")
	cfg, err = LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv custom avatar config: %v", err)
	}
	if cfg.ProfilePath != "/tmp/profiles.json" || cfg.AvatarDir != "/tmp/avatars" || cfg.AvatarMaxBytes != 524288 {
		t.Fatalf("unexpected profile/avatar config: %+v", cfg)
	}

	t.Setenv("MUMBO_AVATAR_MAX_BYTES", "0")
	if _, err := LoadFromEnv(); err == nil {
		t.Fatal("expected error for MUMBO_AVATAR_MAX_BYTES=0")
	}

	t.Setenv("MUMBO_AVATAR_MAX_BYTES", "999999999")
	if _, err := LoadFromEnv(); err == nil {
		t.Fatal("expected error for MUMBO_AVATAR_MAX_BYTES exceeding ceiling")
	}
}

func TestLoadFromEnvLiveKitRPCResilience(t *testing.T) {
	t.Setenv("LIVEKIT_URL", "ws://127.0.0.1:7880")
	t.Setenv("LIVEKIT_API_KEY", "devkey")
	t.Setenv("LIVEKIT_API_SECRET", "secret")

	cfg, err := LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv defaults: %v", err)
	}
	if cfg.LiveKitRPCTimeout != DefaultLiveKitRPCTimeout {
		t.Fatalf("unexpected default RPC timeout: %v", cfg.LiveKitRPCTimeout)
	}
	if cfg.LiveKitRPCMaxAttempts != DefaultLiveKitRPCMaxAttempts {
		t.Fatalf("unexpected default RPC max attempts: %d", cfg.LiveKitRPCMaxAttempts)
	}
	if cfg.LiveKitRPCRetryBaseDelay != DefaultLiveKitRPCRetryBaseDelay {
		t.Fatalf("unexpected default retry base delay: %v", cfg.LiveKitRPCRetryBaseDelay)
	}
	if cfg.LiveKitRPCRetryMaxDelay != DefaultLiveKitRPCRetryMaxDelay {
		t.Fatalf("unexpected default retry max delay: %v", cfg.LiveKitRPCRetryMaxDelay)
	}

	t.Setenv("LIVEKIT_RPC_TIMEOUT", "8s")
	t.Setenv("LIVEKIT_RPC_MAX_ATTEMPTS", "5")
	t.Setenv("LIVEKIT_RPC_RETRY_BASE_DELAY", "200ms")
	t.Setenv("LIVEKIT_RPC_RETRY_MAX_DELAY", "3s")
	cfg, err = LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv custom RPC settings: %v", err)
	}
	if cfg.LiveKitRPCTimeout.Seconds() != 8 || cfg.LiveKitRPCMaxAttempts != 5 {
		t.Fatalf("unexpected custom RPC config: %+v", cfg)
	}

	t.Setenv("LIVEKIT_RPC_RETRY_BASE_DELAY", "5s")
	t.Setenv("LIVEKIT_RPC_RETRY_MAX_DELAY", "1s")
	if _, err := LoadFromEnv(); err == nil {
		t.Fatal("expected error when retry base delay exceeds max delay")
	}
}

func TestLoadFromEnvAdminAndTrustedProxies(t *testing.T) {
	t.Setenv("LIVEKIT_URL", "ws://127.0.0.1:7880")
	t.Setenv("LIVEKIT_API_KEY", "devkey")
	t.Setenv("LIVEKIT_API_SECRET", "secret")
	t.Setenv("MUMBO_ADMIN_ENABLED", "")
	t.Setenv("MUMBO_ADMIN_BOOTSTRAP_TOKEN", "")
	t.Setenv("MUMBO_ADMIN_BOOTSTRAP_TOKEN_FILE", "")
	t.Setenv("MUMBO_ADMIN_COOKIE_SECURE", "")
	t.Setenv("MUMBO_TRUSTED_PROXIES", "")
	t.Setenv("MUMBO_METRICS_ADDR", "")
	t.Setenv("MUMBO_REDIS_ADDR", "")

	// Fail-closed defaults.
	cfg, err := LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv defaults: %v", err)
	}
	if cfg.AdminEnabled || cfg.AdminReady() {
		t.Fatal("expected admin disabled by default")
	}
	if cfg.MetricsAddr != "" || cfg.RedisAddr != "" {
		t.Fatalf("expected empty default metrics/redis addr, got metrics=%q redis=%q", cfg.MetricsAddr, cfg.RedisAddr)
	}
	if cfg.AdminListenAddr != DefaultAdminListenAddr {
		t.Fatalf("expected default AdminListenAddr %q, got %q", DefaultAdminListenAddr, cfg.AdminListenAddr)
	}
	if cfg.AdminCookieSecure {
		t.Fatal("expected AdminCookieSecure false by default")
	}
	if cfg.FieldSource("MUMBO_ADMIN_ENABLED") != "default" {
		t.Fatalf("expected default source, got %q", cfg.FieldSource("MUMBO_ADMIN_ENABLED"))
	}

	// Enabling admin without a bootstrap token fails closed.
	t.Setenv("MUMBO_ADMIN_ENABLED", "true")
	if _, err := LoadFromEnv(); err == nil {
		t.Fatal("expected error when MUMBO_ADMIN_ENABLED=true without bootstrap token")
	}

	// Bootstrap token from env + valid IPv4/IPv6 trusted proxy CIDRs.
	t.Setenv("MUMBO_ADMIN_BOOTSTRAP_TOKEN", "env-bootstrap-secret")
	t.Setenv("MUMBO_ADMIN_COOKIE_SECURE", "true")
	t.Setenv("MUMBO_TRUSTED_PROXIES", "10.0.0.1/8, 2001:db8::/32")
	cfg, err = LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv with admin env token: %v", err)
	}
	if !cfg.AdminReady() || !cfg.AdminCookieSecure {
		t.Fatalf("unexpected admin config: %+v", cfg)
	}
	if len(cfg.TrustedProxies) != 2 || cfg.TrustedProxies[0].String() != "10.0.0.0/8" || cfg.TrustedProxies[1].String() != "2001:db8::/32" {
		t.Fatalf("unexpected trusted proxies: %+v", cfg.TrustedProxies)
	}
	if cfg.FieldSource("MUMBO_ADMIN_BOOTSTRAP_TOKEN") != "env" {
		t.Fatalf("expected env source for bootstrap token, got %q", cfg.FieldSource("MUMBO_ADMIN_BOOTSTRAP_TOKEN"))
	}

	// Both token and token file rejected.
	tokenFile := filepath.Join(t.TempDir(), "admin.token")
	if err := os.WriteFile(tokenFile, []byte("file-bootstrap-secret\n"), 0o600); err != nil {
		t.Fatalf("write token file: %v", err)
	}
	t.Setenv("MUMBO_ADMIN_BOOTSTRAP_TOKEN_FILE", tokenFile)
	if _, err := LoadFromEnv(); err == nil {
		t.Fatal("expected error when both token and token file are set")
	}

	// Token file only loads cleanly with source=file.
	t.Setenv("MUMBO_ADMIN_BOOTSTRAP_TOKEN", "")
	cfg, err = LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv with token file: %v", err)
	}
	if cfg.AdminBootstrapToken != "file-bootstrap-secret" {
		t.Fatal("expected trimmed bootstrap token from file")
	}
	if cfg.FieldSource("MUMBO_ADMIN_BOOTSTRAP_TOKEN_FILE") != "file" {
		t.Fatalf("expected file source, got %q", cfg.FieldSource("MUMBO_ADMIN_BOOTSTRAP_TOKEN_FILE"))
	}

	// Empty token file rejected.
	emptyFile := filepath.Join(t.TempDir(), "empty.token")
	if err := os.WriteFile(emptyFile, []byte("  \n"), 0o600); err != nil {
		t.Fatalf("write empty token file: %v", err)
	}
	t.Setenv("MUMBO_ADMIN_BOOTSTRAP_TOKEN_FILE", emptyFile)
	if _, err := LoadFromEnv(); err == nil {
		t.Fatal("expected error for empty bootstrap token file")
	}

	// Malformed CIDR rejected at startup.
	t.Setenv("MUMBO_ADMIN_BOOTSTRAP_TOKEN_FILE", "")
	t.Setenv("MUMBO_ADMIN_BOOTSTRAP_TOKEN", "env-bootstrap-secret")
	for _, bad := range []string{"10.0.0.1", "not-a-cidr", "10.0.0.0/8, invalid", "10.0.0.0/8,"} {
		t.Setenv("MUMBO_TRUSTED_PROXIES", bad)
		if _, err := LoadFromEnv(); err == nil {
			t.Fatalf("expected error for malformed MUMBO_TRUSTED_PROXIES=%q", bad)
		}
	}
}

func TestLoadFromEnvAuditPath(t *testing.T) {
	t.Setenv("LIVEKIT_URL", "ws://127.0.0.1:7880")
	t.Setenv("LIVEKIT_API_KEY", "devkey")
	t.Setenv("LIVEKIT_API_SECRET", "secret")
	t.Setenv("MUMBO_AUDIT_PATH", "")

	cfg, err := LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv default audit path: %v", err)
	}
	if cfg.AuditPath != "" {
		t.Fatalf("expected empty default AuditPath, got %q", cfg.AuditPath)
	}

	t.Setenv("MUMBO_AUDIT_PATH", "/tmp/mumbo-audit.jsonl")
	cfg, err = LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv custom audit path: %v", err)
	}
	if cfg.AuditPath != "/tmp/mumbo-audit.jsonl" || cfg.FieldSource("MUMBO_AUDIT_PATH") != "env" {
		t.Fatalf("unexpected AuditPath config: %q (%s)", cfg.AuditPath, cfg.FieldSource("MUMBO_AUDIT_PATH"))
	}
}

func TestLoadFromEnvAdminMountPathAndUIDir(t *testing.T) {
	t.Setenv("LIVEKIT_URL", "ws://127.0.0.1:7880")
	t.Setenv("LIVEKIT_API_KEY", "devkey")
	t.Setenv("LIVEKIT_API_SECRET", "secret")
	t.Setenv("MUMBO_ADMIN_MOUNT_PATH", "")
	t.Setenv("MUMBO_ADMIN_UI_DIR", "")

	cfg, err := LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv defaults: %v", err)
	}
	if cfg.AdminMountPath != "" || cfg.AdminUIDir != "" {
		t.Fatalf("expected empty defaults, got mount=%q uiDir=%q", cfg.AdminMountPath, cfg.AdminUIDir)
	}

	t.Setenv("MUMBO_ADMIN_MOUNT_PATH", "/admin/")
	t.Setenv("MUMBO_ADMIN_UI_DIR", "/tmp/admin-dist")
	cfg, err = LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv valid mount path: %v", err)
	}
	if cfg.AdminMountPath != "/admin" {
		t.Fatalf("expected normalized mount path /admin, got %q", cfg.AdminMountPath)
	}
	if cfg.AdminUIDir != "/tmp/admin-dist" {
		t.Fatalf("expected AdminUIDir /tmp/admin-dist, got %q", cfg.AdminUIDir)
	}

	for _, bad := range []string{"/", "admin", "/api", "/api/admin", "/mcp", "/mcp/ui", "/healthz", "/readyz", "/metrics", "/admin/../x", "/admin?x=1", "/admin/%2fsub", "/admin%2e%2e/secret", "/admin//nested"} {
		t.Setenv("MUMBO_ADMIN_MOUNT_PATH", bad)
		if _, err := LoadFromEnv(); err == nil {
			t.Fatalf("expected error for invalid MUMBO_ADMIN_MOUNT_PATH=%q", bad)
		}
	}
}

func TestLoadFromEnvLiveKitTokenRevocation(t *testing.T) {
	t.Setenv("LIVEKIT_URL", "ws://127.0.0.1:7880")
	t.Setenv("LIVEKIT_API_KEY", "devkey")
	t.Setenv("LIVEKIT_API_SECRET", "secret")
	t.Setenv("LIVEKIT_TOKEN_REVOCATION_ENABLED", "")
	t.Setenv("LIVEKIT_TOKEN_REVOCATION_TTL", "")

	cfg, err := LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv defaults: %v", err)
	}
	if cfg.LiveKitTokenRevocationEnabled {
		t.Fatal("expected LiveKitTokenRevocationEnabled false by default")
	}
	if cfg.LiveKitTokenRevocationTTL != 0 {
		t.Fatalf("expected default LiveKitTokenRevocationTTL 0, got %v", cfg.LiveKitTokenRevocationTTL)
	}

	t.Setenv("LIVEKIT_TOKEN_REVOCATION_ENABLED", "true")
	t.Setenv("LIVEKIT_TOKEN_REVOCATION_TTL", "2h5m")
	cfg, err = LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv custom token revocation: %v", err)
	}
	if !cfg.LiveKitTokenRevocationEnabled {
		t.Fatal("expected LiveKitTokenRevocationEnabled true")
	}
	if cfg.LiveKitTokenRevocationTTL.Minutes() != 125 {
		t.Fatalf("expected 2h5m TTL, got %v", cfg.LiveKitTokenRevocationTTL)
	}
	if cfg.FieldSource("LIVEKIT_TOKEN_REVOCATION_ENABLED") != "env" || cfg.FieldSource("LIVEKIT_TOKEN_REVOCATION_TTL") != "env" {
		t.Fatalf("expected env sources for token revocation fields")
	}

	t.Setenv("LIVEKIT_TOKEN_REVOCATION_ENABLED", "not-a-bool")
	if _, err := LoadFromEnv(); err == nil {
		t.Fatal("expected error for invalid LIVEKIT_TOKEN_REVOCATION_ENABLED")
	}

	t.Setenv("LIVEKIT_TOKEN_REVOCATION_ENABLED", "true")
	t.Setenv("LIVEKIT_TOKEN_REVOCATION_TTL", "-10s")
	if _, err := LoadFromEnv(); err == nil {
		t.Fatal("expected error for negative LIVEKIT_TOKEN_REVOCATION_TTL")
	}

	t.Setenv("LIVEKIT_TOKEN_REVOCATION_TTL", "not-a-duration")
	if _, err := LoadFromEnv(); err == nil {
		t.Fatal("expected error for invalid LIVEKIT_TOKEN_REVOCATION_TTL")
	}
}

func TestLoadFromEnvRateLimits(t *testing.T) {
	t.Setenv("LIVEKIT_URL", "ws://127.0.0.1:7880")
	t.Setenv("LIVEKIT_API_KEY", "devkey")
	t.Setenv("LIVEKIT_API_SECRET", "secret")
	t.Setenv("MUMBO_TOKEN_RATE_LIMIT_PER_MIN", "")
	t.Setenv("MUMBO_CHANNEL_CREATE_RATE_LIMIT_PER_MIN", "")

	cfg, err := LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv defaults: %v", err)
	}
	if cfg.TokenRateLimitPerMin != DefaultTokenRateLimitPerMin {
		t.Fatalf("expected default TokenRateLimitPerMin %d, got %d", DefaultTokenRateLimitPerMin, cfg.TokenRateLimitPerMin)
	}
	if cfg.ChannelCreateRateLimitPerMin != DefaultChannelCreateRateLimitPerMin {
		t.Fatalf("expected default ChannelCreateRateLimitPerMin %d, got %d", DefaultChannelCreateRateLimitPerMin, cfg.ChannelCreateRateLimitPerMin)
	}
	if cfg.FieldSource("MUMBO_TOKEN_RATE_LIMIT_PER_MIN") != "default" || cfg.FieldSource("MUMBO_CHANNEL_CREATE_RATE_LIMIT_PER_MIN") != "default" {
		t.Fatalf("expected default sources for rate limits")
	}

	t.Setenv("MUMBO_TOKEN_RATE_LIMIT_PER_MIN", "120")
	t.Setenv("MUMBO_CHANNEL_CREATE_RATE_LIMIT_PER_MIN", "15")
	cfg, err = LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv positive overrides: %v", err)
	}
	if cfg.TokenRateLimitPerMin != 120 || cfg.ChannelCreateRateLimitPerMin != 15 {
		t.Fatalf("unexpected rate limit overrides: token=%d channel=%d", cfg.TokenRateLimitPerMin, cfg.ChannelCreateRateLimitPerMin)
	}
	if cfg.FieldSource("MUMBO_TOKEN_RATE_LIMIT_PER_MIN") != "env" || cfg.FieldSource("MUMBO_CHANNEL_CREATE_RATE_LIMIT_PER_MIN") != "env" {
		t.Fatalf("expected env sources for rate limits")
	}

	// Zero disables limiting for each endpoint.
	t.Setenv("MUMBO_TOKEN_RATE_LIMIT_PER_MIN", "0")
	t.Setenv("MUMBO_CHANNEL_CREATE_RATE_LIMIT_PER_MIN", "0")
	cfg, err = LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv zero overrides: %v", err)
	}
	if cfg.TokenRateLimitPerMin != 0 || cfg.ChannelCreateRateLimitPerMin != 0 {
		t.Fatalf("expected disabled (0) rate limits, got token=%d channel=%d", cfg.TokenRateLimitPerMin, cfg.ChannelCreateRateLimitPerMin)
	}

	for _, bad := range []string{"-1", "-100", "abc", "12.5"} {
		t.Setenv("MUMBO_TOKEN_RATE_LIMIT_PER_MIN", bad)
		t.Setenv("MUMBO_CHANNEL_CREATE_RATE_LIMIT_PER_MIN", "10")
		if _, err := LoadFromEnv(); err == nil {
			t.Fatalf("expected error for invalid MUMBO_TOKEN_RATE_LIMIT_PER_MIN=%q", bad)
		}

		t.Setenv("MUMBO_TOKEN_RATE_LIMIT_PER_MIN", "10")
		t.Setenv("MUMBO_CHANNEL_CREATE_RATE_LIMIT_PER_MIN", bad)
		if _, err := LoadFromEnv(); err == nil {
			t.Fatalf("expected error for invalid MUMBO_CHANNEL_CREATE_RATE_LIMIT_PER_MIN=%q", bad)
		}
	}

	// Direct Validate rejects negative values.
	badCfg := cfg
	badCfg.TokenRateLimitPerMin = -1
	if err := badCfg.Validate(); err == nil {
		t.Fatal("expected Validate error for negative TokenRateLimitPerMin")
	}
	badCfg = cfg
	badCfg.ChannelCreateRateLimitPerMin = -1
	if err := badCfg.Validate(); err == nil {
		t.Fatal("expected Validate error for negative ChannelCreateRateLimitPerMin")
	}
}

func TestLoadFromEnvMCPAdminToolsDefault(t *testing.T) {
	t.Setenv("LIVEKIT_URL", "ws://127.0.0.1:7880")
	t.Setenv("LIVEKIT_API_KEY", "devkey")
	t.Setenv("LIVEKIT_API_SECRET", "secret")
	t.Setenv("MUMBO_MCP_ADMIN_TOOLS", "")

	cfg, err := LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv defaults: %v", err)
	}
	if cfg.MCPAllowAdminTools {
		t.Fatal("expected MCPAllowAdminTools false by default (fail-closed)")
	}
	if cfg.FieldSource("MUMBO_MCP_ADMIN_TOOLS") != "default" {
		t.Fatalf("expected default source for MUMBO_MCP_ADMIN_TOOLS, got %q", cfg.FieldSource("MUMBO_MCP_ADMIN_TOOLS"))
	}

	t.Setenv("MUMBO_MCP_ADMIN_TOOLS", "true")
	cfg, err = LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv MUMBO_MCP_ADMIN_TOOLS=true: %v", err)
	}
	if !cfg.MCPAllowAdminTools {
		t.Fatal("expected MCPAllowAdminTools true when MUMBO_MCP_ADMIN_TOOLS=true")
	}
	if cfg.FieldSource("MUMBO_MCP_ADMIN_TOOLS") != "env" {
		t.Fatalf("expected env source for MUMBO_MCP_ADMIN_TOOLS, got %q", cfg.FieldSource("MUMBO_MCP_ADMIN_TOOLS"))
	}

	t.Setenv("MUMBO_MCP_ADMIN_TOOLS", "not-a-bool")
	if _, err := LoadFromEnv(); err == nil {
		t.Fatal("expected error for invalid MUMBO_MCP_ADMIN_TOOLS")
	}
}

func TestLoadFromEnvPublicStatsAndStatusRateLimit(t *testing.T) {
	t.Setenv("LIVEKIT_URL", "ws://127.0.0.1:7880")
	t.Setenv("LIVEKIT_API_KEY", "devkey")
	t.Setenv("LIVEKIT_API_SECRET", "secret")
	t.Setenv("MUMBO_PUBLIC_STATS_ENABLED", "")
	t.Setenv("MUMBO_STATUS_EXPOSE_COUNTS", "")
	t.Setenv("MUMBO_STATUS_RATE_LIMIT_PER_MIN", "")

	cfg, err := LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv defaults: %v", err)
	}
	if !cfg.PublicStatsEnabled {
		t.Fatal("expected PublicStatsEnabled true by default")
	}
	if !cfg.StatusExposeCounts {
		t.Fatal("expected StatusExposeCounts true by default")
	}
	if cfg.FieldSource("MUMBO_STATUS_EXPOSE_COUNTS") != "default" {
		t.Fatalf("expected default source for MUMBO_STATUS_EXPOSE_COUNTS, got %q", cfg.FieldSource("MUMBO_STATUS_EXPOSE_COUNTS"))
	}
	if cfg.StatusRateLimitPerMin != DefaultStatusRateLimitPerMin {
		t.Fatalf("expected default StatusRateLimitPerMin=%d, got %d", DefaultStatusRateLimitPerMin, cfg.StatusRateLimitPerMin)
	}

	t.Setenv("MUMBO_PUBLIC_STATS_ENABLED", "false")
	t.Setenv("MUMBO_STATUS_EXPOSE_COUNTS", "false")
	t.Setenv("MUMBO_STATUS_RATE_LIMIT_PER_MIN", "30")
	cfg, err = LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv overrides: %v", err)
	}
	if cfg.PublicStatsEnabled {
		t.Fatal("expected PublicStatsEnabled false")
	}
	if cfg.StatusExposeCounts {
		t.Fatal("expected StatusExposeCounts false")
	}
	if cfg.StatusRateLimitPerMin != 30 {
		t.Fatalf("expected StatusRateLimitPerMin=30, got %d", cfg.StatusRateLimitPerMin)
	}
	if cfg.FieldSource("MUMBO_PUBLIC_STATS_ENABLED") != "env" {
		t.Fatalf("expected env source for MUMBO_PUBLIC_STATS_ENABLED, got %q", cfg.FieldSource("MUMBO_PUBLIC_STATS_ENABLED"))
	}
	if cfg.FieldSource("MUMBO_STATUS_EXPOSE_COUNTS") != "env" {
		t.Fatalf("expected env source for MUMBO_STATUS_EXPOSE_COUNTS, got %q", cfg.FieldSource("MUMBO_STATUS_EXPOSE_COUNTS"))
	}

	t.Setenv("MUMBO_PUBLIC_STATS_ENABLED", "maybe")
	if _, err := LoadFromEnv(); err == nil {
		t.Fatal("expected error for invalid MUMBO_PUBLIC_STATS_ENABLED")
	}

	t.Setenv("MUMBO_PUBLIC_STATS_ENABLED", "true")
	t.Setenv("MUMBO_STATUS_EXPOSE_COUNTS", "maybe")
	if _, err := LoadFromEnv(); err == nil {
		t.Fatal("expected error for invalid MUMBO_STATUS_EXPOSE_COUNTS")
	}

	t.Setenv("MUMBO_STATUS_EXPOSE_COUNTS", "true")
	t.Setenv("MUMBO_STATUS_RATE_LIMIT_PER_MIN", "-1")
	if _, err := LoadFromEnv(); err == nil {
		t.Fatal("expected error for negative MUMBO_STATUS_RATE_LIMIT_PER_MIN")
	}
}

func TestLoadFromEnvPresenceReconcileInterval(t *testing.T) {
	t.Setenv("LIVEKIT_URL", "ws://127.0.0.1:7880")
	t.Setenv("LIVEKIT_API_KEY", "devkey")
	t.Setenv("LIVEKIT_API_SECRET", "secret")
	t.Setenv("MUMBO_PRESENCE_RECONCILE_INTERVAL", "")

	cfg, err := LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv defaults: %v", err)
	}
	if cfg.PresenceReconcileInterval != DefaultPresenceReconcileInterval {
		t.Fatalf("expected default PresenceReconcileInterval %v, got %v", DefaultPresenceReconcileInterval, cfg.PresenceReconcileInterval)
	}
	if cfg.FieldSource("MUMBO_PRESENCE_RECONCILE_INTERVAL") != "default" {
		t.Fatalf("expected default source, got %q", cfg.FieldSource("MUMBO_PRESENCE_RECONCILE_INTERVAL"))
	}

	t.Setenv("MUMBO_PRESENCE_RECONCILE_INTERVAL", "15s")
	cfg, err = LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv custom interval: %v", err)
	}
	if cfg.PresenceReconcileInterval.Seconds() != 15 {
		t.Fatalf("expected 15s interval, got %v", cfg.PresenceReconcileInterval)
	}
	if cfg.FieldSource("MUMBO_PRESENCE_RECONCILE_INTERVAL") != "env" {
		t.Fatalf("expected env source, got %q", cfg.FieldSource("MUMBO_PRESENCE_RECONCILE_INTERVAL"))
	}

	t.Setenv("MUMBO_PRESENCE_RECONCILE_INTERVAL", "0")
	cfg, err = LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv zero interval: %v", err)
	}
	if cfg.PresenceReconcileInterval != 0 {
		t.Fatalf("expected 0 interval (disabled), got %v", cfg.PresenceReconcileInterval)
	}

	for _, bad := range []string{"-5s", "-1ms", "not-a-duration", "30"} {
		t.Setenv("MUMBO_PRESENCE_RECONCILE_INTERVAL", bad)
		if _, err := LoadFromEnv(); err == nil {
			t.Fatalf("expected error for invalid MUMBO_PRESENCE_RECONCILE_INTERVAL=%q", bad)
		}
	}

	badCfg := cfg
	badCfg.PresenceReconcileInterval = -1
	if err := badCfg.Validate(); err == nil {
		t.Fatal("expected Validate error for negative PresenceReconcileInterval")
	}
}

func TestLoadFromEnvTempChannelGracePeriod(t *testing.T) {
	t.Setenv("LIVEKIT_URL", "ws://127.0.0.1:7880")
	t.Setenv("LIVEKIT_API_KEY", "devkey")
	t.Setenv("LIVEKIT_API_SECRET", "secret")
	t.Setenv("MUMBO_TEMP_CHANNEL_GRACE_PERIOD", "")

	cfg, err := LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv defaults: %v", err)
	}
	if cfg.TempChannelGracePeriod != DefaultTempChannelGracePeriod {
		t.Fatalf("expected default TempChannelGracePeriod %v, got %v", DefaultTempChannelGracePeriod, cfg.TempChannelGracePeriod)
	}
	if cfg.FieldSource("MUMBO_TEMP_CHANNEL_GRACE_PERIOD") != "default" {
		t.Fatalf("expected default source, got %q", cfg.FieldSource("MUMBO_TEMP_CHANNEL_GRACE_PERIOD"))
	}

	t.Setenv("MUMBO_TEMP_CHANNEL_GRACE_PERIOD", "5s")
	cfg, err = LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv custom grace period: %v", err)
	}
	if cfg.TempChannelGracePeriod.Seconds() != 5 {
		t.Fatalf("expected 5s grace period, got %v", cfg.TempChannelGracePeriod)
	}
	if cfg.FieldSource("MUMBO_TEMP_CHANNEL_GRACE_PERIOD") != "env" {
		t.Fatalf("expected env source, got %q", cfg.FieldSource("MUMBO_TEMP_CHANNEL_GRACE_PERIOD"))
	}

	t.Setenv("MUMBO_TEMP_CHANNEL_GRACE_PERIOD", "0")
	cfg, err = LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv zero grace period: %v", err)
	}
	if cfg.TempChannelGracePeriod != 0 {
		t.Fatalf("expected 0 grace period (disabled), got %v", cfg.TempChannelGracePeriod)
	}

	for _, bad := range []string{"-5s", "-1ms", "not-a-duration", "30"} {
		t.Setenv("MUMBO_TEMP_CHANNEL_GRACE_PERIOD", bad)
		if _, err := LoadFromEnv(); err == nil {
			t.Fatalf("expected error for invalid MUMBO_TEMP_CHANNEL_GRACE_PERIOD=%q", bad)
		}
	}

	badCfg := cfg
	badCfg.TempChannelGracePeriod = -1
	if err := badCfg.Validate(); err == nil {
		t.Fatal("expected Validate error for negative TempChannelGracePeriod")
	}
}

func TestLoadFromEnvIdentityConflictPolicy(t *testing.T) {
	t.Setenv("LIVEKIT_URL", "ws://127.0.0.1:7880")
	t.Setenv("LIVEKIT_API_KEY", "devkey")
	t.Setenv("LIVEKIT_API_SECRET", "secret")
	t.Setenv("MUMBO_IDENTITY_CONFLICT_POLICY", "")

	cfg, err := LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv defaults: %v", err)
	}
	if cfg.IdentityConflictPolicy != DefaultIdentityConflictPolicy {
		t.Fatalf("expected default policy %q, got %q", DefaultIdentityConflictPolicy, cfg.IdentityConflictPolicy)
	}
	if cfg.EffectiveIdentityConflictPolicy() != IdentityConflictPolicyAllowSFUDefault {
		t.Fatalf("expected effective default %q, got %q", IdentityConflictPolicyAllowSFUDefault, cfg.EffectiveIdentityConflictPolicy())
	}
	if cfg.FieldSource("MUMBO_IDENTITY_CONFLICT_POLICY") != "default" {
		t.Fatalf("expected default source, got %q", cfg.FieldSource("MUMBO_IDENTITY_CONFLICT_POLICY"))
	}

	for _, tc := range []struct {
		raw  string
		want string
	}{
		{"reject", IdentityConflictPolicyReject},
		{"  TAKEOVER ", IdentityConflictPolicyTakeover},
		{"allow_sfu_default", IdentityConflictPolicyAllowSFUDefault},
	} {
		t.Setenv("MUMBO_IDENTITY_CONFLICT_POLICY", tc.raw)
		cfg, err = LoadFromEnv()
		if err != nil {
			t.Fatalf("LoadFromEnv(%q): %v", tc.raw, err)
		}
		if cfg.IdentityConflictPolicy != tc.want {
			t.Fatalf("raw=%q: expected %q, got %q", tc.raw, tc.want, cfg.IdentityConflictPolicy)
		}
		if cfg.FieldSource("MUMBO_IDENTITY_CONFLICT_POLICY") != "env" {
			t.Fatalf("raw=%q: expected env source, got %q", tc.raw, cfg.FieldSource("MUMBO_IDENTITY_CONFLICT_POLICY"))
		}
	}

	for _, bad := range []string{"kick", "deny", "sfu", "allow"} {
		t.Setenv("MUMBO_IDENTITY_CONFLICT_POLICY", bad)
		if _, err := LoadFromEnv(); err == nil {
			t.Fatalf("expected fail-fast error for invalid MUMBO_IDENTITY_CONFLICT_POLICY=%q", bad)
		}
	}

	badCfg := cfg
	badCfg.IdentityConflictPolicy = "invalid_mode"
	if err := badCfg.Validate(); err == nil {
		t.Fatal("expected Validate error for invalid IdentityConflictPolicy")
	}

	emptyCfg := cfg
	emptyCfg.IdentityConflictPolicy = ""
	if err := emptyCfg.Validate(); err != nil {
		t.Fatalf("expected empty IdentityConflictPolicy to validate as default, got %v", err)
	}
	if emptyCfg.EffectiveIdentityConflictPolicy() != DefaultIdentityConflictPolicy {
		t.Fatalf("expected empty policy to resolve to default %q, got %q", DefaultIdentityConflictPolicy, emptyCfg.EffectiveIdentityConflictPolicy())
	}
}

func TestLoadFromEnvServerLoopbackEnabled(t *testing.T) {
	t.Setenv("LIVEKIT_URL", "ws://127.0.0.1:7880")
	t.Setenv("LIVEKIT_API_KEY", "devkey")
	t.Setenv("LIVEKIT_API_SECRET", "secret")

	cfg, err := LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv default: %v", err)
	}
	if !cfg.ServerLoopbackEnabled {
		t.Fatal("expected ServerLoopbackEnabled to default to true")
	}
	if cfg.FieldSource("MUMBO_SERVER_LOOPBACK_ENABLED") != "default" {
		t.Fatalf("expected default source, got %q", cfg.FieldSource("MUMBO_SERVER_LOOPBACK_ENABLED"))
	}

	t.Setenv("MUMBO_SERVER_LOOPBACK_ENABLED", "false")
	cfg, err = LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv false: %v", err)
	}
	if cfg.ServerLoopbackEnabled {
		t.Fatal("expected ServerLoopbackEnabled=false")
	}
	if cfg.FieldSource("MUMBO_SERVER_LOOPBACK_ENABLED") != "env" {
		t.Fatalf("expected env source, got %q", cfg.FieldSource("MUMBO_SERVER_LOOPBACK_ENABLED"))
	}

	t.Setenv("MUMBO_SERVER_LOOPBACK_ENABLED", "true")
	cfg, err = LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv true: %v", err)
	}
	if !cfg.ServerLoopbackEnabled {
		t.Fatal("expected ServerLoopbackEnabled=true")
	}

	t.Setenv("MUMBO_SERVER_LOOPBACK_ENABLED", "not-a-bool")
	if _, err := LoadFromEnv(); err == nil {
		t.Fatal("expected error for invalid MUMBO_SERVER_LOOPBACK_ENABLED")
	}
}

func TestLoadFromEnvHybridAuth(t *testing.T) {
	t.Setenv("LIVEKIT_URL", "ws://127.0.0.1:7880")
	t.Setenv("LIVEKIT_API_KEY", "devkey")
	t.Setenv("LIVEKIT_API_SECRET", "secret")

	cfg, err := LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv default: %v", err)
	}
	if cfg.EffectiveAuthMode() != "optional" {
		t.Fatalf("expected default auth mode optional, got %q", cfg.EffectiveAuthMode())
	}
	if !cfg.AuthAllowLocalAccounts {
		t.Fatal("expected AuthAllowLocalAccounts to default to true")
	}

	// Passphrase mode without hash must fail validation.
	t.Setenv("MUMBO_AUTH_MODE", "passphrase")
	t.Setenv("MUMBO_INSTANCE_PASSPHRASE_HASH", "")
	if _, err := LoadFromEnv(); err == nil {
		t.Fatal("expected error when MUMBO_AUTH_MODE=passphrase without MUMBO_INSTANCE_PASSPHRASE_HASH")
	}

	// Valid passphrase hash and TTL overrides.
	t.Setenv("MUMBO_INSTANCE_PASSPHRASE_HASH", "pbkdf2-sha256$100000$MDEyMzQ1Njc4OWFiY2RlZg$AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")
	t.Setenv("MUMBO_AUTH_ACCESS_TOKEN_TTL", "10m")
	t.Setenv("MUMBO_AUTH_REFRESH_TOKEN_TTL", "48h")
	t.Setenv("MUMBO_AUTH_ALLOW_LOCAL_ACCOUNTS", "false")
	t.Setenv("MUMBO_AUTH_RATE_LIMIT_PER_MIN", "20")
	cfg, err = LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv passphrase valid: %v", err)
	}
	if cfg.EffectiveAuthMode() != "passphrase" || cfg.AuthAccessTokenTTL != 10*time.Minute || cfg.AuthRefreshTokenTTL != 48*time.Hour || cfg.AuthAllowLocalAccounts || cfg.AuthRateLimitPerMin != 20 {
		t.Fatalf("unexpected hybrid auth config: %+v", cfg)
	}

	// Invalid auth mode rejected.
	t.Setenv("MUMBO_AUTH_MODE", "unknown_mode")
	if _, err := LoadFromEnv(); err == nil {
		t.Fatal("expected error for invalid MUMBO_AUTH_MODE")
	}

	// Refresh TTL shorter than access TTL rejected.
	t.Setenv("MUMBO_AUTH_MODE", "optional")
	t.Setenv("MUMBO_AUTH_ACCESS_TOKEN_TTL", "2h")
	t.Setenv("MUMBO_AUTH_REFRESH_TOKEN_TTL", "1h")
	if _, err := LoadFromEnv(); err == nil {
		t.Fatal("expected error when refresh TTL < access TTL")
	}
}

func TestLoadFromEnvAttachmentS3(t *testing.T) {
	t.Setenv("LIVEKIT_URL", "ws://127.0.0.1:7880")
	t.Setenv("LIVEKIT_API_KEY", "devkey")
	t.Setenv("LIVEKIT_API_SECRET", "secret")
	t.Setenv("MUMBO_DATA_PATH", "")
	t.Setenv("MUMBO_ATTACHMENT_DIR", "")
	t.Setenv("MUMBO_ATTACHMENT_S3_BUCKET", "")
	t.Setenv("MUMBO_ATTACHMENT_S3_ENDPOINT", "")
	t.Setenv("MUMBO_ATTACHMENT_S3_REGION", "")
	t.Setenv("MUMBO_ATTACHMENT_S3_PREFIX", "")
	t.Setenv("MUMBO_ATTACHMENT_S3_ACCESS_KEY_ID", "")
	t.Setenv("MUMBO_ATTACHMENT_S3_SECRET_ACCESS_KEY", "")
	t.Setenv("MUMBO_ATTACHMENT_S3_PATH_STYLE", "")

	cfg, err := LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv defaults: %v", err)
	}
	if cfg.EffectiveAttachmentBackend() != "memory" {
		t.Fatalf("expected memory backend, got %q", cfg.EffectiveAttachmentBackend())
	}
	if cfg.AttachmentS3PathStyle {
		t.Fatal("expected AttachmentS3PathStyle default false")
	}
	for _, key := range []string{
		"MUMBO_ATTACHMENT_S3_BUCKET",
		"MUMBO_ATTACHMENT_S3_ENDPOINT",
		"MUMBO_ATTACHMENT_S3_REGION",
		"MUMBO_ATTACHMENT_S3_PREFIX",
		"MUMBO_ATTACHMENT_S3_ACCESS_KEY_ID",
		"MUMBO_ATTACHMENT_S3_SECRET_ACCESS_KEY",
		"MUMBO_ATTACHMENT_S3_PATH_STYLE",
	} {
		if cfg.FieldSource(key) != "default" {
			t.Fatalf("expected default source for %s, got %q", key, cfg.FieldSource(key))
		}
	}

	// Local disk backend detection.
	t.Setenv("MUMBO_DATA_PATH", "./data/channels.json")
	cfg, err = LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv local_disk: %v", err)
	}
	if cfg.EffectiveAttachmentBackend() != "local_disk" {
		t.Fatalf("expected local_disk backend, got %q", cfg.EffectiveAttachmentBackend())
	}

	// Bucket without access key / secret fails closed.
	t.Setenv("MUMBO_ATTACHMENT_S3_BUCKET", "mumbo-media")
	if _, err := LoadFromEnv(); err == nil {
		t.Fatal("expected error when bucket is set without S3 credentials")
	}

	t.Setenv("MUMBO_ATTACHMENT_S3_ACCESS_KEY_ID", "AKIA-TEST")
	if _, err := LoadFromEnv(); err == nil {
		t.Fatal("expected error when bucket is set without secret access key")
	}

	// Invalid bool rejected.
	t.Setenv("MUMBO_ATTACHMENT_S3_SECRET_ACCESS_KEY", "super-secret-s3")
	t.Setenv("MUMBO_ATTACHMENT_S3_PATH_STYLE", "not-a-bool")
	if _, err := LoadFromEnv(); err == nil {
		t.Fatal("expected error for invalid MUMBO_ATTACHMENT_S3_PATH_STYLE")
	}

	// Embedded endpoint credentials rejected without echoing secret.
	t.Setenv("MUMBO_ATTACHMENT_S3_PATH_STYLE", "true")
	t.Setenv("MUMBO_ATTACHMENT_S3_ENDPOINT", "https://u:endpoint-secret-pw@s3.example.com")
	if _, err := LoadFromEnv(); err == nil {
		t.Fatal("expected error for S3 endpoint with embedded credentials")
	} else if strings.Contains(err.Error(), "endpoint-secret-pw") || strings.Contains(err.Error(), "super-secret-s3") {
		t.Fatalf("config validation error leaked secret: %v", err)
	}

	// Valid override records env sources accurately.
	t.Setenv("MUMBO_ATTACHMENT_S3_ENDPOINT", "http://127.0.0.1:9000")
	t.Setenv("MUMBO_ATTACHMENT_S3_REGION", "us-west-2")
	t.Setenv("MUMBO_ATTACHMENT_S3_PREFIX", "mumbo/attachments")
	cfg, err = LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv valid S3: %v", err)
	}
	if cfg.EffectiveAttachmentBackend() != "s3" {
		t.Fatalf("expected s3 backend, got %q", cfg.EffectiveAttachmentBackend())
	}
	s3Cfg := cfg.AttachmentS3Config()
	if !s3Cfg.Enabled() || s3Cfg.Bucket != "mumbo-media" || s3Cfg.Region != "us-west-2" || s3Cfg.Prefix != "mumbo/attachments" || !s3Cfg.PathStyle {
		t.Fatalf("unexpected AttachmentS3Config: %+v", s3Cfg)
	}
	for _, key := range []string{
		"MUMBO_ATTACHMENT_S3_BUCKET",
		"MUMBO_ATTACHMENT_S3_ENDPOINT",
		"MUMBO_ATTACHMENT_S3_REGION",
		"MUMBO_ATTACHMENT_S3_PREFIX",
		"MUMBO_ATTACHMENT_S3_ACCESS_KEY_ID",
		"MUMBO_ATTACHMENT_S3_SECRET_ACCESS_KEY",
		"MUMBO_ATTACHMENT_S3_PATH_STYLE",
	} {
		if cfg.FieldSource(key) != "env" {
			t.Fatalf("expected env source for %s, got %q", key, cfg.FieldSource(key))
		}
	}
}

func TestLoadFromEnvAttachmentQuotas(t *testing.T) {
	t.Setenv("LIVEKIT_URL", "ws://127.0.0.1:7880")
	t.Setenv("LIVEKIT_API_KEY", "devkey")
	t.Setenv("LIVEKIT_API_SECRET", "secret")
	t.Setenv("MUMBO_ATTACHMENT_MAX_TOTAL_BYTES", "")
	t.Setenv("MUMBO_ATTACHMENT_MAX_UPLOADER_BYTES", "")

	cfg, err := LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv defaults: %v", err)
	}
	if cfg.AttachmentMaxTotalBytes != 0 || cfg.AttachmentMaxUploaderBytes != 0 {
		t.Fatalf("expected 0 unlimited defaults, got total=%d uploader=%d", cfg.AttachmentMaxTotalBytes, cfg.AttachmentMaxUploaderBytes)
	}
	if cfg.FieldSource("MUMBO_ATTACHMENT_MAX_TOTAL_BYTES") != "default" || cfg.FieldSource("MUMBO_ATTACHMENT_MAX_UPLOADER_BYTES") != "default" {
		t.Fatal("expected default sources for attachment quota envs")
	}

	t.Setenv("MUMBO_ATTACHMENT_MAX_TOTAL_BYTES", "104857600")
	t.Setenv("MUMBO_ATTACHMENT_MAX_UPLOADER_BYTES", "10485760")
	cfg, err = LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv custom quotas: %v", err)
	}
	if cfg.AttachmentMaxTotalBytes != 104857600 || cfg.AttachmentMaxUploaderBytes != 10485760 {
		t.Fatalf("unexpected quotas: total=%d uploader=%d", cfg.AttachmentMaxTotalBytes, cfg.AttachmentMaxUploaderBytes)
	}
	if cfg.FieldSource("MUMBO_ATTACHMENT_MAX_TOTAL_BYTES") != "env" || cfg.FieldSource("MUMBO_ATTACHMENT_MAX_UPLOADER_BYTES") != "env" {
		t.Fatal("expected env sources for attachment quota envs")
	}

	t.Setenv("MUMBO_ATTACHMENT_MAX_TOTAL_BYTES", "not-a-number")
	if _, err := LoadFromEnv(); err == nil {
		t.Fatal("expected error for non-numeric MUMBO_ATTACHMENT_MAX_TOTAL_BYTES")
	}
	t.Setenv("MUMBO_ATTACHMENT_MAX_TOTAL_BYTES", "-1")
	if _, err := LoadFromEnv(); err == nil {
		t.Fatal("expected error for negative MUMBO_ATTACHMENT_MAX_TOTAL_BYTES")
	}
	t.Setenv("MUMBO_ATTACHMENT_MAX_TOTAL_BYTES", "100")
	t.Setenv("MUMBO_ATTACHMENT_MAX_UPLOADER_BYTES", "bad")
	if _, err := LoadFromEnv(); err == nil {
		t.Fatal("expected error for non-numeric MUMBO_ATTACHMENT_MAX_UPLOADER_BYTES")
	}
	t.Setenv("MUMBO_ATTACHMENT_MAX_UPLOADER_BYTES", "-5")
	if _, err := LoadFromEnv(); err == nil {
		t.Fatal("expected error for negative MUMBO_ATTACHMENT_MAX_UPLOADER_BYTES")
	}
}

func TestLoadFromEnvLiveWHIPConfig(t *testing.T) {
	t.Setenv("LIVEKIT_URL", "ws://127.0.0.1:7880")
	t.Setenv("LIVEKIT_API_KEY", "devkey")
	t.Setenv("LIVEKIT_API_SECRET", "secret")
	t.Setenv("MUMBO_INGRESS_PUBLIC_WHIP_URL", "")
	t.Setenv("MUMBO_LIVE_MAX_CONCURRENT_STREAMS", "")
	t.Setenv("MUMBO_LIVE_WHIP_IDLE_TTL", "")

	cfg, err := LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv defaults: %v", err)
	}
	if cfg.IngressPublicWHIPURL != "" {
		t.Fatalf("expected empty default IngressPublicWHIPURL, got %q", cfg.IngressPublicWHIPURL)
	}
	if cfg.LiveMaxConcurrentStreams != 2 {
		t.Fatalf("expected default LiveMaxConcurrentStreams=2, got %d", cfg.LiveMaxConcurrentStreams)
	}
	if cfg.LiveWHIPIdleTTL != 30*time.Minute {
		t.Fatalf("expected default LiveWHIPIdleTTL=30m, got %v", cfg.LiveWHIPIdleTTL)
	}
	for _, key := range []string{"MUMBO_INGRESS_PUBLIC_WHIP_URL", "MUMBO_LIVE_MAX_CONCURRENT_STREAMS", "MUMBO_LIVE_WHIP_IDLE_TTL"} {
		if cfg.FieldSource(key) != "default" {
			t.Fatalf("expected default source for %s, got %q", key, cfg.FieldSource(key))
		}
	}

	// Reject embedded userinfo without leaking password.
	t.Setenv("MUMBO_INGRESS_PUBLIC_WHIP_URL", "https://user:super-secret-whip-pw@live.example.com/whip")
	if _, err := LoadFromEnv(); err == nil {
		t.Fatal("expected error for MUMBO_INGRESS_PUBLIC_WHIP_URL with embedded userinfo")
	} else if strings.Contains(err.Error(), "super-secret-whip-pw") {
		t.Fatalf("validation error leaked credentials: %v", err)
	}

	// Reject non-http(s) scheme.
	t.Setenv("MUMBO_INGRESS_PUBLIC_WHIP_URL", "rtmp://live.example.com/whip")
	if _, err := LoadFromEnv(); err == nil {
		t.Fatal("expected error for non-http(s) MUMBO_INGRESS_PUBLIC_WHIP_URL")
	}

	// Valid overrides including TTL=0 (GC disabled).
	t.Setenv("MUMBO_INGRESS_PUBLIC_WHIP_URL", "https://live.example.com/whip")
	t.Setenv("MUMBO_LIVE_MAX_CONCURRENT_STREAMS", "4")
	t.Setenv("MUMBO_LIVE_WHIP_IDLE_TTL", "0")
	cfg, err = LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv valid overrides: %v", err)
	}
	if cfg.IngressPublicWHIPURL != "https://live.example.com/whip" || cfg.LiveMaxConcurrentStreams != 4 || cfg.LiveWHIPIdleTTL != 0 {
		t.Fatalf("unexpected live WHIP config: %+v", cfg)
	}
	for _, key := range []string{"MUMBO_INGRESS_PUBLIC_WHIP_URL", "MUMBO_LIVE_MAX_CONCURRENT_STREAMS", "MUMBO_LIVE_WHIP_IDLE_TTL"} {
		if cfg.FieldSource(key) != "env" {
			t.Fatalf("expected env source for %s, got %q", key, cfg.FieldSource(key))
		}
	}

	// Reject invalid concurrency limits.
	for _, bad := range []string{"0", "-1", "abc"} {
		t.Setenv("MUMBO_LIVE_MAX_CONCURRENT_STREAMS", bad)
		if _, err := LoadFromEnv(); err == nil {
			t.Fatalf("expected error for MUMBO_LIVE_MAX_CONCURRENT_STREAMS=%q", bad)
		}
	}
	t.Setenv("MUMBO_LIVE_MAX_CONCURRENT_STREAMS", "2")

	// Reject invalid idle TTL.
	for _, bad := range []string{"-5s", "not-a-duration"} {
		t.Setenv("MUMBO_LIVE_WHIP_IDLE_TTL", bad)
		if _, err := LoadFromEnv(); err == nil {
			t.Fatalf("expected error for MUMBO_LIVE_WHIP_IDLE_TTL=%q", bad)
		}
	}
}

func TestAttachmentThumbMaxDimValidation(t *testing.T) {
	t.Setenv("LIVEKIT_URL", "ws://127.0.0.1:7880")
	t.Setenv("LIVEKIT_API_KEY", "devkey")
	t.Setenv("LIVEKIT_API_SECRET", "secret")

	cfg, err := LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv default: %v", err)
	}
	if cfg.AttachmentThumbMaxDim != 1024 || DefaultAttachmentThumbMaxDim != 1024 {
		t.Fatalf("expected default AttachmentThumbMaxDim=1024, got cfg=%d const=%d", cfg.AttachmentThumbMaxDim, DefaultAttachmentThumbMaxDim)
	}

	for _, valid := range []string{"0", "128", "1024", "2048"} {
		t.Setenv("MUMBO_ATTACHMENT_THUMB_MAX_DIM", valid)
		if _, err := LoadFromEnv(); err != nil {
			t.Fatalf("expected MUMBO_ATTACHMENT_THUMB_MAX_DIM=%q to be valid, got %v", valid, err)
		}
	}

	for _, invalid := range []string{"-1", "64", "127", "2049", "4096"} {
		t.Setenv("MUMBO_ATTACHMENT_THUMB_MAX_DIM", invalid)
		_, err := LoadFromEnv()
		if err == nil {
			t.Fatalf("expected error for MUMBO_ATTACHMENT_THUMB_MAX_DIM=%q", invalid)
		}
		if !strings.Contains(err.Error(), "MUMBO_ATTACHMENT_THUMB_MAX_DIM") {
			t.Fatalf("expected error to mention MUMBO_ATTACHMENT_THUMB_MAX_DIM, got %v", err)
		}
	}
}

func TestRetentionConfigDefaultsAndValidation(t *testing.T) {
	t.Setenv("LIVEKIT_URL", "ws://127.0.0.1:7880")
	t.Setenv("LIVEKIT_API_KEY", "devkey")
	t.Setenv("LIVEKIT_API_SECRET", "secret")
	t.Setenv("MUMBO_ATTACHMENT_RETENTION_TTL", "")
	t.Setenv("MUMBO_MESSAGE_RETENTION_TTL", "")
	t.Setenv("MUMBO_RETENTION_MAX_TTL", "")
	t.Setenv("MUMBO_MESSAGE_CLEANUP_INTERVAL", "")

	cfg, err := LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv defaults: %v", err)
	}
	if DefaultAttachmentRetentionTTL != 30*24*time.Hour || cfg.AttachmentRetentionTTL != 720*time.Hour {
		t.Fatalf("expected default AttachmentRetentionTTL=720h, got const=%v cfg=%v", DefaultAttachmentRetentionTTL, cfg.AttachmentRetentionTTL)
	}
	if DefaultMessageRetentionTTL != 30*24*time.Hour || cfg.MessageRetentionTTL != 720*time.Hour {
		t.Fatalf("expected default MessageRetentionTTL=720h, got const=%v cfg=%v", DefaultMessageRetentionTTL, cfg.MessageRetentionTTL)
	}
	if DefaultRetentionMaxTTL != 365*24*time.Hour || cfg.RetentionMaxTTL != 8760*time.Hour {
		t.Fatalf("expected default RetentionMaxTTL=8760h, got const=%v cfg=%v", DefaultRetentionMaxTTL, cfg.RetentionMaxTTL)
	}
	if DefaultMessageCleanupInterval != 15*time.Minute || cfg.MessageCleanupInterval != 15*time.Minute {
		t.Fatalf("expected default MessageCleanupInterval=15m, got const=%v cfg=%v", DefaultMessageCleanupInterval, cfg.MessageCleanupInterval)
	}
	for _, key := range []string{"MUMBO_ATTACHMENT_RETENTION_TTL", "MUMBO_MESSAGE_RETENTION_TTL", "MUMBO_RETENTION_MAX_TTL", "MUMBO_MESSAGE_CLEANUP_INTERVAL"} {
		if cfg.FieldSource(key) != "default" {
			t.Fatalf("expected default source for %s, got %q", key, cfg.FieldSource(key))
		}
	}

	// Custom valid overrides track env source.
	t.Setenv("MUMBO_RETENTION_MAX_TTL", "2160h")
	t.Setenv("MUMBO_MESSAGE_RETENTION_TTL", "168h")
	t.Setenv("MUMBO_ATTACHMENT_RETENTION_TTL", "336h")
	t.Setenv("MUMBO_MESSAGE_CLEANUP_INTERVAL", "30m")
	cfg, err = LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv custom retention: %v", err)
	}
	if cfg.RetentionMaxTTL != 2160*time.Hour || cfg.MessageRetentionTTL != 168*time.Hour || cfg.AttachmentRetentionTTL != 336*time.Hour || cfg.MessageCleanupInterval != 30*time.Minute {
		t.Fatalf("unexpected custom retention config: %+v", cfg)
	}
	for _, key := range []string{"MUMBO_ATTACHMENT_RETENTION_TTL", "MUMBO_MESSAGE_RETENTION_TTL", "MUMBO_RETENTION_MAX_TTL", "MUMBO_MESSAGE_CLEANUP_INTERVAL"} {
		if cfg.FieldSource(key) != "env" {
			t.Fatalf("expected env source for %s, got %q", key, cfg.FieldSource(key))
		}
	}

	// Reject 0, negative, < 1h, > max for both messages and attachments.
	for _, bad := range []string{"0", "0s", "-1h", "59m", "2161h"} {
		t.Setenv("MUMBO_MESSAGE_RETENTION_TTL", bad)
		t.Setenv("MUMBO_ATTACHMENT_RETENTION_TTL", "24h")
		if _, err := LoadFromEnv(); err == nil {
			t.Fatalf("expected error for MUMBO_MESSAGE_RETENTION_TTL=%q", bad)
		}
		t.Setenv("MUMBO_MESSAGE_RETENTION_TTL", "24h")
		t.Setenv("MUMBO_ATTACHMENT_RETENTION_TTL", bad)
		if _, err := LoadFromEnv(); err == nil {
			t.Fatalf("expected error for MUMBO_ATTACHMENT_RETENTION_TTL=%q", bad)
		}
	}
	t.Setenv("MUMBO_ATTACHMENT_RETENTION_TTL", "24h")
	t.Setenv("MUMBO_RETENTION_MAX_TTL", "30m")
	if _, err := LoadFromEnv(); err == nil {
		t.Fatal("expected error for MUMBO_RETENTION_MAX_TTL < 1h")
	}
	t.Setenv("MUMBO_RETENTION_MAX_TTL", "2160h")
	t.Setenv("MUMBO_MESSAGE_CLEANUP_INTERVAL", "-1m")
	if _, err := LoadFromEnv(); err == nil {
		t.Fatal("expected error for negative MUMBO_MESSAGE_CLEANUP_INTERVAL")
	}
}
