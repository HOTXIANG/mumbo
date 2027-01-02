package api

import (
	"net/http"
	"net/url"
	"strings"
	"time"
)

type adminStringField struct {
	Value  string `json:"value"`
	Source string `json:"source"`
}

type adminIntField struct {
	Value  int64  `json:"value"`
	Source string `json:"source"`
}

type adminBoolField struct {
	Value  bool   `json:"value"`
	Source string `json:"source"`
}

type adminStringsField struct {
	Value  []string `json:"value"`
	Source string   `json:"source"`
}

type adminSecretField struct {
	Configured bool   `json:"configured"`
	Redacted   bool   `json:"redacted"`
	Source     string `json:"source"`
	Masked     string `json:"masked,omitempty"`
}

type adminConfigResponse struct {
	ServerName                       adminStringField  `json:"server_name"`
	ServerVersion                    adminStringField  `json:"server_version"`
	ProtocolVersion                  adminStringField  `json:"protocol_version"`
	ListenAddr                       adminStringField  `json:"listen_addr"`
	DataPath                         adminStringField  `json:"data_path"`
	DBDriver                         adminStringField  `json:"db_driver"`
	DBDSN                            adminSecretField  `json:"db_dsn"`
	TokenTTLSeconds                  adminIntField     `json:"token_ttl_seconds"`
	IdentityConflictPolicy           adminStringField  `json:"identity_conflict_policy"`
	ShutdownTimeoutSeconds           adminIntField     `json:"shutdown_timeout_seconds"`
	LiveKitURL                       adminStringField  `json:"livekit_url"`
	LiveKitAPIKey                    adminSecretField  `json:"livekit_api_key"`
	LiveKitAPISecret                 adminSecretField  `json:"livekit_api_secret"`
	LiveKitRPCTimeoutSeconds         adminIntField     `json:"livekit_rpc_timeout_seconds"`
	LiveKitRPCMaxAttempts            adminIntField     `json:"livekit_rpc_max_attempts"`
	LiveKitRPCRetryBaseMS            adminIntField     `json:"livekit_rpc_retry_base_ms"`
	LiveKitRPCRetryMaxMS             adminIntField     `json:"livekit_rpc_retry_max_ms"`
	MCPEnabled                       adminBoolField    `json:"mcp_enabled"`
	MCPPath                          adminStringField  `json:"mcp_path"`
	MCPAllowDebugTools               adminBoolField    `json:"mcp_allow_debug_tools"`
	MCPAllowAdminTools               adminBoolField    `json:"mcp_allow_admin_tools"`
	MCPAuthToken                     adminSecretField  `json:"mcp_auth_token"`
	AdminEnabled                     adminBoolField    `json:"admin_enabled"`
	AdminListenAddr                  adminStringField  `json:"admin_listen_addr"`
	AdminMountPath                   adminStringField  `json:"admin_mount_path"`
	AdminCookieSecure                adminBoolField    `json:"admin_cookie_secure"`
	AdminBootstrapToken              adminSecretField  `json:"admin_bootstrap_token"`
	MetricsAddr                      adminStringField  `json:"metrics_addr"`
	RedisAddr                        adminStringField  `json:"redis_addr"`
	ServerLoopbackEnabled            adminBoolField    `json:"server_loopback_enabled"`
	PublicStatsEnabled               adminBoolField    `json:"public_stats_enabled"`
	AuthMode                         adminStringField  `json:"auth_mode"`
	InstancePassphraseHash           adminSecretField  `json:"instance_passphrase_hash"`
	AuthAccessTokenTTLSecs           adminIntField     `json:"auth_access_token_ttl_seconds"`
	AuthRefreshTokenTTLSecs          adminIntField     `json:"auth_refresh_token_ttl_seconds"`
	AuthAllowLocalAccounts           adminBoolField    `json:"auth_allow_local_accounts"`
	TrustedProxies                   adminStringsField `json:"trusted_proxies"`
	AttachmentBackend                adminStringField  `json:"attachment_backend"`
	AttachmentS3Bucket               adminStringField  `json:"attachment_s3_bucket"`
	AttachmentS3Region               adminStringField  `json:"attachment_s3_region"`
	AttachmentS3Prefix               adminStringField  `json:"attachment_s3_prefix"`
	AttachmentS3Endpoint             adminStringField  `json:"attachment_s3_endpoint"`
	AttachmentS3PathStyle            adminBoolField    `json:"attachment_s3_path_style"`
	AttachmentS3AccessKeyID          adminSecretField  `json:"attachment_s3_access_key_id"`
	AttachmentS3SecretAccessKey      adminSecretField  `json:"attachment_s3_secret_access_key"`
	IngressPublicWHIPURL             adminStringField  `json:"ingress_public_whip_url"`
	LiveMaxConcurrentStreams         adminIntField     `json:"live_max_concurrent_streams"`
	LiveWHIPIdleTTLSeconds           adminIntField     `json:"live_whip_idle_ttl_seconds"`
	MessageRetentionTTLSeconds       adminIntField     `json:"message_retention_ttl_seconds"`
	AttachmentRetentionTTLSeconds    adminIntField     `json:"attachment_retention_ttl_seconds"`
	RetentionMaxTTLSeconds           adminIntField     `json:"retention_max_ttl_seconds"`
	MessageCleanupIntervalSeconds    adminIntField     `json:"message_cleanup_interval_seconds"`
	AttachmentCleanupIntervalSeconds adminIntField     `json:"attachment_cleanup_interval_seconds"`
	MixerEnabled                     adminBoolField    `json:"mixer_enabled"`
	MixerSharedSecret                adminSecretField  `json:"mixer_shared_secret"`
	MixerHeartbeatTTLSeconds         adminIntField     `json:"mixer_heartbeat_ttl_seconds"`
	MixerTokenTTLSeconds             adminIntField     `json:"mixer_token_ttl_seconds"`
}

func (s *Server) handleAdminConfig(w http.ResponseWriter, r *http.Request) {
	cfg := s.cfg
	effectiveRetention, retErr := s.resolveEffectiveRetention(r.Context())
	if retErr != nil {
		effectiveRetention = resolvedRetentionPolicy{
			msgTTL:    s.defaultMessageRetentionTTL(),
			attTTL:    s.defaultAttachmentRetentionTTL(),
			maxTTL:    s.retentionMaxTTL(),
			msgSource: cfg.FieldSource("MUMBO_MESSAGE_RETENTION_TTL"),
			attSource: cfg.FieldSource("MUMBO_ATTACHMENT_RETENTION_TTL"),
		}
	}

	proxies := make([]string, 0, len(cfg.TrustedProxies))
	for _, p := range cfg.TrustedProxies {
		proxies = append(proxies, p.Masked().String())
	}

	bootstrapSource := cfg.FieldSource("MUMBO_ADMIN_BOOTSTRAP_TOKEN")
	if strings.TrimSpace(cfg.AdminBootstrapTokenFile) != "" {
		bootstrapSource = cfg.FieldSource("MUMBO_ADMIN_BOOTSTRAP_TOKEN_FILE")
	}

	attachmentBackend := cfg.EffectiveAttachmentBackend()
	attachmentBackendSource := "default"
	switch attachmentBackend {
	case "s3":
		attachmentBackendSource = cfg.FieldSource("MUMBO_ATTACHMENT_S3_BUCKET")
	case "local_disk":
		if strings.TrimSpace(cfg.AttachmentDir) != "" {
			attachmentBackendSource = cfg.FieldSource("MUMBO_ATTACHMENT_DIR")
		} else {
			attachmentBackendSource = cfg.FieldSource("MUMBO_DATA_PATH")
		}
	}

	writeJSON(w, http.StatusOK, adminConfigResponse{
		ServerName: adminStringField{
			Value:  cfg.ServerName,
			Source: cfg.FieldSource("MUMBO_SERVER_NAME"),
		},
		ServerVersion: adminStringField{
			Value:  cfg.ServerVersion,
			Source: cfg.FieldSource("MUMBO_SERVER_VERSION"),
		},
		ProtocolVersion: adminStringField{
			Value:  cfg.ProtocolVersion,
			Source: "default",
		},
		ListenAddr: adminStringField{
			Value:  cfg.ListenAddr,
			Source: cfg.FieldSource("MUMBO_LISTEN_ADDR"),
		},
		DataPath: adminStringField{
			Value:  cfg.DataPath,
			Source: cfg.FieldSource("MUMBO_DATA_PATH"),
		},
		DBDriver: adminStringField{
			Value:  cfg.EffectiveDBDriver(),
			Source: cfg.FieldSource("MUMBO_DB_DRIVER"),
		},
		DBDSN: adminSecretField{
			Configured: strings.TrimSpace(cfg.DBDSN) != "",
			Redacted:   true,
			Source:     cfg.FieldSource("MUMBO_DB_DSN"),
		},
		TokenTTLSeconds: adminIntField{
			Value:  int64(cfg.TokenTTL.Seconds()),
			Source: cfg.FieldSource("MUMBO_TOKEN_TTL"),
		},
		IdentityConflictPolicy: adminStringField{
			Value:  cfg.EffectiveIdentityConflictPolicy(),
			Source: cfg.FieldSource("MUMBO_IDENTITY_CONFLICT_POLICY"),
		},
		ShutdownTimeoutSeconds: adminIntField{
			Value:  int64(cfg.ShutdownTimeout.Seconds()),
			Source: cfg.FieldSource("MUMBO_SHUTDOWN_TIMEOUT"),
		},
		LiveKitURL: adminStringField{
			Value:  redactURLCredentials(cfg.LiveKitURL),
			Source: cfg.FieldSource("LIVEKIT_URL"),
		},
		LiveKitAPIKey: adminSecretField{
			Configured: strings.TrimSpace(cfg.LiveKitAPIKey) != "",
			Redacted:   true,
			Source:     cfg.FieldSource("LIVEKIT_API_KEY"),
			Masked:     maskIdentifier(cfg.LiveKitAPIKey),
		},
		LiveKitAPISecret: adminSecretField{
			Configured: strings.TrimSpace(cfg.LiveKitAPISecret) != "",
			Redacted:   true,
			Source:     cfg.FieldSource("LIVEKIT_API_SECRET"),
		},
		LiveKitRPCTimeoutSeconds: adminIntField{
			Value:  int64(cfg.LiveKitRPCTimeout.Seconds()),
			Source: cfg.FieldSource("LIVEKIT_RPC_TIMEOUT"),
		},
		LiveKitRPCMaxAttempts: adminIntField{
			Value:  int64(cfg.LiveKitRPCMaxAttempts),
			Source: cfg.FieldSource("LIVEKIT_RPC_MAX_ATTEMPTS"),
		},
		LiveKitRPCRetryBaseMS: adminIntField{
			Value:  cfg.LiveKitRPCRetryBaseDelay.Milliseconds(),
			Source: cfg.FieldSource("LIVEKIT_RPC_RETRY_BASE_DELAY"),
		},
		LiveKitRPCRetryMaxMS: adminIntField{
			Value:  cfg.LiveKitRPCRetryMaxDelay.Milliseconds(),
			Source: cfg.FieldSource("LIVEKIT_RPC_RETRY_MAX_DELAY"),
		},
		MCPEnabled: adminBoolField{
			Value:  cfg.MCPEnabled,
			Source: cfg.FieldSource("MUMBO_MCP_ENABLED"),
		},
		MCPPath: adminStringField{
			Value:  cfg.MCPPath,
			Source: cfg.FieldSource("MUMBO_MCP_PATH"),
		},
		MCPAllowDebugTools: adminBoolField{
			Value:  cfg.MCPAllowDebugTools,
			Source: cfg.FieldSource("MUMBO_MCP_DEBUG_TOOLS"),
		},
		MCPAllowAdminTools: adminBoolField{
			Value:  cfg.MCPAllowAdminTools,
			Source: cfg.FieldSource("MUMBO_MCP_ADMIN_TOOLS"),
		},
		MCPAuthToken: adminSecretField{
			Configured: strings.TrimSpace(cfg.MCPAuthToken) != "",
			Redacted:   true,
			Source:     cfg.FieldSource("MUMBO_MCP_AUTH_TOKEN"),
		},
		AdminEnabled: adminBoolField{
			Value:  cfg.AdminEnabled,
			Source: cfg.FieldSource("MUMBO_ADMIN_ENABLED"),
		},
		AdminListenAddr: adminStringField{
			Value:  cfg.AdminListenAddr,
			Source: cfg.FieldSource("MUMBO_ADMIN_LISTEN_ADDR"),
		},
		AdminMountPath: adminStringField{
			Value:  cfg.AdminMountPath,
			Source: cfg.FieldSource("MUMBO_ADMIN_MOUNT_PATH"),
		},
		AdminCookieSecure: adminBoolField{
			Value:  cfg.AdminCookieSecure,
			Source: cfg.FieldSource("MUMBO_ADMIN_COOKIE_SECURE"),
		},
		AdminBootstrapToken: adminSecretField{
			Configured: strings.TrimSpace(cfg.AdminBootstrapToken) != "",
			Redacted:   true,
			Source:     bootstrapSource,
		},
		MetricsAddr: adminStringField{
			Value:  cfg.MetricsAddr,
			Source: cfg.FieldSource("MUMBO_METRICS_ADDR"),
		},
		RedisAddr: adminStringField{
			Value:  cfg.RedisAddr,
			Source: cfg.FieldSource("MUMBO_REDIS_ADDR"),
		},
		ServerLoopbackEnabled: adminBoolField{
			Value:  cfg.ServerLoopbackEnabled,
			Source: cfg.FieldSource("MUMBO_SERVER_LOOPBACK_ENABLED"),
		},
		PublicStatsEnabled: adminBoolField{
			Value:  cfg.PublicStatsEnabled,
			Source: cfg.FieldSource("MUMBO_PUBLIC_STATS_ENABLED"),
		},
		AuthMode: adminStringField{
			Value:  string(cfg.EffectiveAuthMode()),
			Source: cfg.FieldSource("MUMBO_AUTH_MODE"),
		},
		InstancePassphraseHash: adminSecretField{
			Configured: strings.TrimSpace(cfg.InstancePassphraseHash) != "",
			Redacted:   true,
			Source:     cfg.FieldSource("MUMBO_INSTANCE_PASSPHRASE_HASH"),
		},
		AuthAccessTokenTTLSecs: adminIntField{
			Value:  int64(cfg.AuthAccessTokenTTL.Seconds()),
			Source: cfg.FieldSource("MUMBO_AUTH_ACCESS_TOKEN_TTL"),
		},
		AuthRefreshTokenTTLSecs: adminIntField{
			Value:  int64(cfg.AuthRefreshTokenTTL.Seconds()),
			Source: cfg.FieldSource("MUMBO_AUTH_REFRESH_TOKEN_TTL"),
		},
		AuthAllowLocalAccounts: adminBoolField{
			Value:  cfg.AuthAllowLocalAccounts,
			Source: cfg.FieldSource("MUMBO_AUTH_ALLOW_LOCAL_ACCOUNTS"),
		},
		TrustedProxies: adminStringsField{
			Value:  proxies,
			Source: cfg.FieldSource("MUMBO_TRUSTED_PROXIES"),
		},
		AttachmentBackend: adminStringField{
			Value:  attachmentBackend,
			Source: attachmentBackendSource,
		},
		AttachmentS3Bucket: adminStringField{
			Value:  cfg.AttachmentS3Bucket,
			Source: cfg.FieldSource("MUMBO_ATTACHMENT_S3_BUCKET"),
		},
		AttachmentS3Region: adminStringField{
			Value:  cfg.AttachmentS3Region,
			Source: cfg.FieldSource("MUMBO_ATTACHMENT_S3_REGION"),
		},
		AttachmentS3Prefix: adminStringField{
			Value:  cfg.AttachmentS3Prefix,
			Source: cfg.FieldSource("MUMBO_ATTACHMENT_S3_PREFIX"),
		},
		AttachmentS3Endpoint: adminStringField{
			Value:  redactURLCredentials(cfg.AttachmentS3Endpoint),
			Source: cfg.FieldSource("MUMBO_ATTACHMENT_S3_ENDPOINT"),
		},
		AttachmentS3PathStyle: adminBoolField{
			Value:  cfg.AttachmentS3PathStyle,
			Source: cfg.FieldSource("MUMBO_ATTACHMENT_S3_PATH_STYLE"),
		},
		AttachmentS3AccessKeyID: adminSecretField{
			Configured: strings.TrimSpace(cfg.AttachmentS3AccessKeyID) != "",
			Redacted:   true,
			Source:     cfg.FieldSource("MUMBO_ATTACHMENT_S3_ACCESS_KEY_ID"),
			Masked:     maskIdentifier(cfg.AttachmentS3AccessKeyID),
		},
		AttachmentS3SecretAccessKey: adminSecretField{
			Configured: strings.TrimSpace(cfg.AttachmentS3SecretAccessKey) != "",
			Redacted:   true,
			Source:     cfg.FieldSource("MUMBO_ATTACHMENT_S3_SECRET_ACCESS_KEY"),
		},
		IngressPublicWHIPURL: adminStringField{
			Value:  redactURLCredentials(cfg.IngressPublicWHIPURL),
			Source: cfg.FieldSource("MUMBO_INGRESS_PUBLIC_WHIP_URL"),
		},
		LiveMaxConcurrentStreams: adminIntField{
			Value:  int64(cfg.LiveMaxConcurrentStreams),
			Source: cfg.FieldSource("MUMBO_LIVE_MAX_CONCURRENT_STREAMS"),
		},
		LiveWHIPIdleTTLSeconds: adminIntField{
			Value:  int64(cfg.LiveWHIPIdleTTL.Seconds()),
			Source: cfg.FieldSource("MUMBO_LIVE_WHIP_IDLE_TTL"),
		},
		MessageRetentionTTLSeconds: adminIntField{
			Value:  int64(effectiveRetention.msgTTL / time.Second),
			Source: effectiveRetention.msgSource,
		},
		AttachmentRetentionTTLSeconds: adminIntField{
			Value:  int64(effectiveRetention.attTTL / time.Second),
			Source: effectiveRetention.attSource,
		},
		RetentionMaxTTLSeconds: adminIntField{
			Value:  int64(effectiveRetention.maxTTL / time.Second),
			Source: cfg.FieldSource("MUMBO_RETENTION_MAX_TTL"),
		},
		MessageCleanupIntervalSeconds: adminIntField{
			Value:  int64(cfg.MessageCleanupInterval / time.Second),
			Source: cfg.FieldSource("MUMBO_MESSAGE_CLEANUP_INTERVAL"),
		},
		AttachmentCleanupIntervalSeconds: adminIntField{
			Value:  int64(cfg.AttachmentCleanupInterval / time.Second),
			Source: cfg.FieldSource("MUMBO_ATTACHMENT_CLEANUP_INTERVAL"),
		},
		MixerEnabled: adminBoolField{
			Value:  cfg.MixerEnabled,
			Source: cfg.FieldSource("MUMBO_MIXER_ENABLED"),
		},
		// Never expose any portion (masked or otherwise) of the mixer shared secret.
		MixerSharedSecret: adminSecretField{
			Configured: cfg.MixerSharedSecretConfigured(),
			Redacted:   true,
			Source:     cfg.FieldSource("MUMBO_MIXER_SHARED_SECRET"),
		},
		MixerHeartbeatTTLSeconds: adminIntField{
			Value:  int64(cfg.EffectiveMixerHeartbeatTTL() / time.Second),
			Source: cfg.FieldSource("MUMBO_MIXER_HEARTBEAT_TTL"),
		},
		MixerTokenTTLSeconds: adminIntField{
			Value:  int64(cfg.EffectiveMixerTokenTTL() / time.Second),
			Source: cfg.FieldSource("MUMBO_MIXER_TOKEN_TTL"),
		},
	})
}

func maskIdentifier(raw string) string {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return ""
	}
	if len(raw) <= 3 {
		return "***"
	}
	return raw[:3] + "***"
}

func redactURLCredentials(raw string) string {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil {
		return ""
	}
	if u.User != nil {
		u.User = nil
	}
	return u.String()
}
