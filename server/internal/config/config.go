package config

import (
	"errors"
	"fmt"
	"net/netip"
	"net/url"
	"os"
	"strconv"
	"strings"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/attachments"
	"github.com/mumbo-org/mumbo/server/internal/auth"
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
	// DBDriverJSON selects legacy atomic JSON file / in-memory persistence.
	DBDriverJSON = "json"
	// DBDriverSQLite selects pure-Go SQLite persistence (single-node self-hosting).
	DBDriverSQLite = "sqlite"
	// DBDriverPostgres selects pure-Go PostgreSQL persistence (production HA).
	DBDriverPostgres = "postgres"
	// DefaultDBDriver keeps legacy JSON persistence as the default for local dev and fast tests.
	DefaultDBDriver = DBDriverJSON
	// DefaultDBDSN is empty by default (required when MUMBO_DB_DRIVER is sqlite or postgres).
	DefaultDBDSN = ""
	// DefaultPolicyPath keeps policy storage in memory by default when empty.
	DefaultPolicyPath = ""
	// DefaultACLPath keeps channel ACL storage in memory when both MUMBO_ACL_PATH
	// and MUMBO_DATA_PATH are empty. When MUMBO_DATA_PATH is set and MUMBO_ACL_PATH
	// is empty, ACLs persist alongside channels as acls.json.
	DefaultACLPath = ""
	// DefaultRBACPath keeps RBAC role/override storage in memory when both MUMBO_RBAC_PATH
	// and MUMBO_DATA_PATH are empty. When MUMBO_DATA_PATH is set and MUMBO_RBAC_PATH is empty,
	// RBAC state persists alongside channels as rbac.json.
	DefaultRBACPath = ""
	// DefaultUsersPath keeps registered user storage in memory when both MUMBO_USERS_PATH
	// and MUMBO_DATA_PATH are empty. When MUMBO_DATA_PATH is set and MUMBO_USERS_PATH is empty,
	// users persist alongside channels as users.json.
	DefaultUsersPath = ""
	// DefaultAdminMutationRateLimitPerMin is the default per-IP rate limit for admin RBAC/user mutations.
	DefaultAdminMutationRateLimitPerMin = 60
	// DefaultAuditPath keeps audit logs in memory by default (empty path).
	DefaultAuditPath = ""
	// DefaultMessagePath keeps message storage derived from DataPath (or memory when DataPath is empty).
	DefaultMessagePath = ""
	// DefaultProfilePath keeps user profile storage derived from DataPath (or memory when DataPath is empty).
	DefaultProfilePath = ""
	// DefaultAvatarDir keeps avatar object storage derived from DataPath (or memory when DataPath is empty).
	DefaultAvatarDir = ""
	// DefaultAvatarMaxBytes is the default maximum avatar upload size (2 MiB).
	DefaultAvatarMaxBytes int64 = 2 << 20
	// MaxAllowedAvatarMaxBytes is the upper bound for MUMBO_AVATAR_MAX_BYTES (10 MiB).
	MaxAllowedAvatarMaxBytes int64 = 10 << 20
	// DefaultMessageRateLimitPerMin is the default per-IP rate limit for sending messages.
	DefaultMessageRateLimitPerMin = 60
	// DefaultTreeBroadcastRateLimitPerMin is the default per-IP rate limit for tree broadcasts.
	DefaultTreeBroadcastRateLimitPerMin = 6
	// DefaultAttachmentDir keeps attachment storage derived from DataPath (or memory when DataPath is empty).
	DefaultAttachmentDir = ""
	// DefaultAttachmentMaxBytes is the default maximum size for uploaded image attachments (10 MiB).
	DefaultAttachmentMaxBytes int64 = 10 << 20
	// DefaultAttachmentLiveVideoMaxBytes is the default maximum size for Live Photo companion videos (15 MiB).
	DefaultAttachmentLiveVideoMaxBytes int64 = attachments.DefaultLiveVideoMaxBytes
	// DefaultAttachmentMaxTotalBytes is the default total attachment storage quota (0 = unlimited).
	DefaultAttachmentMaxTotalBytes int64 = 0
	// DefaultAttachmentMaxUploaderBytes is the default per-uploader attachment storage quota (0 = unlimited).
	DefaultAttachmentMaxUploaderBytes int64 = 0
	// DefaultAttachmentOrphanTTL is the default lifetime for unreferenced attachment uploads.
	DefaultAttachmentOrphanTTL = time.Hour
	// DefaultAttachmentRetentionTTL is the default retention TTL for referenced attachments (30 days / 720h).
	DefaultAttachmentRetentionTTL = 30 * 24 * time.Hour
	// DefaultMessageRetentionTTL is the default retention TTL for channel, tree, and direct messages (30 days / 720h).
	DefaultMessageRetentionTTL = 30 * 24 * time.Hour
	// MinRetentionTTL is the hard lower floor for message and attachment retention TTLs (1h).
	MinRetentionTTL = time.Hour
	// DefaultRetentionMaxTTL is the default configurable upper ceiling for retention TTLs (365 days / 8760h).
	DefaultRetentionMaxTTL = 365 * 24 * time.Hour
	// DefaultMessageCleanupInterval is the default interval between background message retention sweeps.
	DefaultMessageCleanupInterval = 15 * time.Minute
	// DefaultAttachmentCleanupInterval is the default interval between orphan cleanup sweeps.
	DefaultAttachmentCleanupInterval = 5 * time.Minute
	// DefaultAttachmentUploadRateLimitPerMin is the default per-IP rate limit for attachment uploads.
	DefaultAttachmentUploadRateLimitPerMin = 20
	// DefaultAttachmentThumbMaxDim is the default maximum width/height for generated thumbnails.
	DefaultAttachmentThumbMaxDim = attachments.DefaultThumbMaxDimension
	// DefaultLiveKitRPCTimeout is the default HTTP timeout per LiveKit Twirp RPC call.
	DefaultLiveKitRPCTimeout = 5 * time.Second
	// DefaultLiveKitRPCMaxAttempts is the default maximum attempts per LiveKit Twirp RPC call.
	DefaultLiveKitRPCMaxAttempts = 3
	// DefaultLiveKitRPCRetryBaseDelay is the default initial exponential backoff delay.
	DefaultLiveKitRPCRetryBaseDelay = 100 * time.Millisecond
	// DefaultLiveKitRPCRetryMaxDelay is the default cap on exponential backoff delay.
	DefaultLiveKitRPCRetryMaxDelay = 2 * time.Second
	// DefaultLiveKitTokenRevocationEnabled keeps LiveKit token revocation opt-in by default.
	DefaultLiveKitTokenRevocationEnabled = false
	// DefaultLiveKitTokenRevocationTTL defers to LiveKit's built-in default (11m10s) when 0.
	DefaultLiveKitTokenRevocationTTL = time.Duration(0)
	// DefaultMCPEnabled enables the native Streamable HTTP MCP endpoint by default.
	DefaultMCPEnabled = true
	// DefaultMCPPath is the default HTTP path for the Streamable HTTP MCP endpoint.
	DefaultMCPPath = "/mcp"
	// DefaultMCPAllowDebugTools enables synthetic debug MCP tools by default for local dev.
	DefaultMCPAllowDebugTools = true
	// DefaultMCPAllowAdminTools keeps operator/admin MCP tools disabled by default (fail-closed),
	// matching DefaultAdminEnabled. Set MUMBO_MCP_ADMIN_TOOLS=true explicitly in trusted/dev environments.
	DefaultMCPAllowAdminTools = false
	// DefaultAdminEnabled keeps operator admin endpoints disabled by default (fail-closed).
	DefaultAdminEnabled = false
	// DefaultAdminListenAddr is the default loopback-only HTTP listen address for admin routes.
	// Ports 8081-8083 are reserved for client MCP debug bridges.
	DefaultAdminListenAddr = "127.0.0.1:8090"
	// DefaultAdminCookieSecure controls the Secure attribute on admin cookies when not over TLS.
	DefaultAdminCookieSecure = false
	// DefaultAdminMountPath disables mounting the admin UI under a sub-path on the main listener by default.
	// Set to e.g. "/admin" to opt in to same-listener mounting.
	DefaultAdminMountPath = ""
	// DefaultAdminUIDir keeps embedded assets (when built with -tags adminui) active with no disk override.
	DefaultAdminUIDir = ""
	// DefaultMetricsAddr keeps the dedicated Prometheus metrics listener disabled by default.
	DefaultMetricsAddr = ""
	// DefaultRedisAddr keeps the optional Redis readiness probe disabled by default.
	// When set, expects a host:port TCP address without a redis:// scheme prefix.
	DefaultRedisAddr = ""
	// DefaultTokenRateLimitPerMin is the default per-IP rate limit for token minting.
	// Set to 0 to disable rate limiting on POST /api/v1/channels/{id}/token.
	DefaultTokenRateLimitPerMin = 60
	// DefaultChannelCreateRateLimitPerMin is the default per-IP rate limit for channel creation.
	// Set to 0 to disable rate limiting on POST /api/v1/channels.
	DefaultChannelCreateRateLimitPerMin = 30
	// DefaultPublicStatsEnabled controls whether GET /api/v1/status exposes active_users.
	DefaultPublicStatsEnabled = true
	// DefaultStatusExposeCounts controls whether GET /api/v1/status exposes active_users and max_users.
	DefaultStatusExposeCounts = true
	// DefaultServerLoopbackEnabled controls whether private server loopback audio
	// monitoring sessions (POST /api/v1/loopback/session) are enabled.
	DefaultServerLoopbackEnabled = true
	// DefaultStatusRateLimitPerMin is the default per-IP rate limit for GET /api/v1/status.
	// Set to 0 to disable rate limiting on GET /api/v1/status.
	DefaultStatusRateLimitPerMin = 120
	// DefaultPresenceReconcileInterval is the default interval for periodic LiveKit
	// room-to-presence reconciliation. Set to 0 to disable periodic reconciliation.
	DefaultPresenceReconcileInterval = 30 * time.Second
	// DefaultTempChannelGracePeriod is the default debounce window before an empty
	// temporary leaf channel is automatically reaped. Set to 0 to disable auto-reaping.
	DefaultTempChannelGracePeriod = 30 * time.Second
	// IdentityConflictPolicyAllowSFUDefault preserves LiveKit SFU's default duplicate-identity behavior.
	IdentityConflictPolicyAllowSFUDefault = "allow_sfu_default"
	// IdentityConflictPolicyReject rejects duplicate active identities in the same room with 409 identity_in_use.
	IdentityConflictPolicyReject = "reject"
	// IdentityConflictPolicyTakeover disconnects the existing active participant before minting a new join token.
	IdentityConflictPolicyTakeover = "takeover"
	// DefaultIdentityConflictPolicy is the default duplicate-identity conflict policy.
	DefaultIdentityConflictPolicy = IdentityConflictPolicyAllowSFUDefault
	// DefaultAuthPath keeps auth storage derived from DataPath (or memory when DataPath is empty).
	DefaultAuthPath = ""
	// DefaultAuthMode preserves backward-compatible guest access unless configured otherwise.
	DefaultAuthMode = string(auth.AuthModeOptional)
	// DefaultAuthAccessTokenTTL is the default validity window for opaque access session tokens.
	DefaultAuthAccessTokenTTL = auth.DefaultAccessTokenTTL
	// DefaultAuthRefreshTokenTTL is the default validity window for single-use rotating refresh tokens.
	DefaultAuthRefreshTokenTTL = auth.DefaultRefreshTokenTTL
	// DefaultAuthAllowLocalAccounts enables optional local registered username/password accounts by default.
	DefaultAuthAllowLocalAccounts = true
	// DefaultAuthRateLimitPerMin is the default per-IP rate limit for /api/v1/auth/session and /refresh.
	DefaultAuthRateLimitPerMin = 30
	// DefaultIngressPublicWHIPURL keeps the public WHIP base URL override empty by default.
	DefaultIngressPublicWHIPURL = ""
	// DefaultLiveMaxConcurrentStreams is the default maximum number of concurrent
	// live streams allowed per channel.
	DefaultLiveMaxConcurrentStreams = 2
	// DefaultLiveWHIPIdleTTL is the default idle expiration window for unused WHIP
	// ingress endpoints. Set to 0 to disable background orphan GC.
	DefaultLiveWHIPIdleTTL = 30 * time.Minute
	// DefaultMixerEnabled enables default server-side mixed downlink audio (ADR-0009)
	// whenever a healthy mixer worker heartbeat covers the channel's voice node.
	DefaultMixerEnabled = true
	// DefaultMixerHeartbeatTTL is the default liveness window for mixer worker heartbeats.
	DefaultMixerHeartbeatTTL = 15 * time.Second
	// MinMixerHeartbeatTTL is the minimum permitted MUMBO_MIXER_HEARTBEAT_TTL.
	MinMixerHeartbeatTTL = 5 * time.Second
	// MaxMixerHeartbeatTTL is the maximum permitted MUMBO_MIXER_HEARTBEAT_TTL.
	MaxMixerHeartbeatTTL = 120 * time.Second
	// DefaultMixerTokenTTL is the default validity of hidden mumbo-mixer room tokens.
	DefaultMixerTokenTTL = 2 * time.Hour
)

// Config holds runtime configuration for mumbo-server.
type Config struct {
	ListenAddr                      string
	LiveKitURL                      string
	LiveKitAPIKey                   string
	LiveKitAPISecret                string
	LiveKitRPCTimeout               time.Duration
	LiveKitRPCMaxAttempts           int
	LiveKitRPCRetryBaseDelay        time.Duration
	LiveKitRPCRetryMaxDelay         time.Duration
	LiveKitTokenRevocationEnabled   bool
	LiveKitTokenRevocationTTL       time.Duration
	DataPath                        string
	NodesPath                       string
	DBDriver                        string
	DBDSN                           string
	PolicyPath                      string
	ACLPath                         string
	RBACPath                        string
	UsersPath                       string
	AuditPath                       string
	MessagePath                     string
	AuthPath                        string
	AuthMode                        string
	InstancePassphraseHash          string
	AuthAccessTokenTTL              time.Duration
	AuthRefreshTokenTTL             time.Duration
	AuthAllowLocalAccounts          bool
	GuestDirectMessages             bool
	AuthRateLimitPerMin             int
	ProfilePath                     string
	AvatarDir                       string
	AvatarMaxBytes                  int64
	AttachmentDir                   string
	AttachmentS3Bucket              string
	AttachmentS3Endpoint            string
	AttachmentS3Region              string
	AttachmentS3Prefix              string
	AttachmentS3AccessKeyID         string
	AttachmentS3SecretAccessKey     string
	AttachmentS3PathStyle           bool
	AttachmentMaxBytes              int64
	AttachmentLiveVideoMaxBytes     int64
	AttachmentMaxTotalBytes         int64
	AttachmentMaxUploaderBytes      int64
	AttachmentOrphanTTL             time.Duration
	AttachmentRetentionTTL          time.Duration
	MessageRetentionTTL             time.Duration
	RetentionMaxTTL                 time.Duration
	MessageCleanupInterval          time.Duration
	AttachmentCleanupInterval       time.Duration
	AttachmentUploadRateLimitPerMin int
	AttachmentThumbMaxDim           int
	ServerName                      string
	ServerVersion                   string
	ProtocolVersion                 string
	ReadHeaderTimeout               time.Duration
	ReadTimeout                     time.Duration
	WriteTimeout                    time.Duration
	IdleTimeout                     time.Duration
	ShutdownTimeout                 time.Duration
	TokenTTL                        time.Duration
	MCPEnabled                      bool
	MCPPath                         string
	MCPAuthToken                    string
	MCPAllowDebugTools              bool
	MCPAllowAdminTools              bool
	AdminEnabled                    bool
	AdminListenAddr                 string
	AdminBootstrapToken             string
	AdminBootstrapTokenFile         string
	AdminCookieSecure               bool
	AdminMountPath                  string
	AdminUIDir                      string
	MetricsAddr                     string
	RedisAddr                       string
	TrustedProxies                  []netip.Prefix
	TokenRateLimitPerMin            int
	ChannelCreateRateLimitPerMin    int
	MessageRateLimitPerMin          int
	TreeBroadcastRateLimitPerMin    int
	PublicStatsEnabled              bool
	StatusExposeCounts              bool
	ServerLoopbackEnabled           bool
	StatusRateLimitPerMin           int
	AdminMutationRateLimitPerMin    int
	PresenceReconcileInterval       time.Duration
	TempChannelGracePeriod          time.Duration
	IdentityConflictPolicy          string
	IngressPublicWHIPURL            string
	LiveMaxConcurrentStreams        int
	LiveWHIPIdleTTL                 time.Duration
	MixerEnabled                    bool
	MixerSharedSecret               string
	MixerHeartbeatTTL               time.Duration
	MixerTokenTTL                   time.Duration
	sources                         map[string]string
}

// IsValidDBDriver reports whether raw is a supported MUMBO_DB_DRIVER value.
func IsValidDBDriver(raw string) bool {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case DBDriverJSON, DBDriverSQLite, DBDriverPostgres:
		return true
	default:
		return false
	}
}

// EffectiveDBDriver returns the normalized database driver, falling back to
// DefaultDBDriver when unset.
func (c Config) EffectiveDBDriver() string {
	normalized := strings.ToLower(strings.TrimSpace(c.DBDriver))
	if normalized == "" {
		return DefaultDBDriver
	}
	return normalized
}

// IsValidIdentityConflictPolicy reports whether raw is a supported
// MUMBO_IDENTITY_CONFLICT_POLICY value.
func IsValidIdentityConflictPolicy(raw string) bool {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case IdentityConflictPolicyAllowSFUDefault,
		IdentityConflictPolicyReject,
		IdentityConflictPolicyTakeover:
		return true
	default:
		return false
	}
}

// EffectiveIdentityConflictPolicy returns the normalized duplicate-identity
// conflict policy, falling back to DefaultIdentityConflictPolicy when unset.
func (c Config) EffectiveIdentityConflictPolicy() string {
	normalized := strings.ToLower(strings.TrimSpace(c.IdentityConflictPolicy))
	if normalized == "" {
		return DefaultIdentityConflictPolicy
	}
	return normalized
}

// EffectiveAuthMode returns the normalized hybrid auth mode, falling back to
// auth.AuthModeOptional when unset.
func (c Config) EffectiveAuthMode() auth.AuthMode {
	return auth.NormalizeAuthMode(c.AuthMode)
}

// MixerSharedSecretConfigured reports whether MUMBO_MIXER_SHARED_SECRET is set.
// Internal mixer routes fail closed when it is not.
func (c Config) MixerSharedSecretConfigured() bool {
	return strings.TrimSpace(c.MixerSharedSecret) != ""
}

// EffectiveMixerHeartbeatTTL returns the mixer heartbeat liveness window,
// falling back to DefaultMixerHeartbeatTTL when unset (zero-value Config).
func (c Config) EffectiveMixerHeartbeatTTL() time.Duration {
	if c.MixerHeartbeatTTL > 0 {
		return c.MixerHeartbeatTTL
	}
	return DefaultMixerHeartbeatTTL
}

// EffectiveMixerTokenTTL returns the hidden mixer room token TTL, falling back
// to DefaultMixerTokenTTL when unset (zero-value Config).
func (c Config) EffectiveMixerTokenTTL() time.Duration {
	if c.MixerTokenTTL > 0 {
		return c.MixerTokenTTL
	}
	return DefaultMixerTokenTTL
}

// EffectiveLiveMaxConcurrentStreams returns the configured per-channel live
// stream concurrency limit, falling back to DefaultLiveMaxConcurrentStreams
// when unset (e.g. zero-value Config in tests).
func (c Config) EffectiveLiveMaxConcurrentStreams() int {
	if c.LiveMaxConcurrentStreams > 0 {
		return c.LiveMaxConcurrentStreams
	}
	return DefaultLiveMaxConcurrentStreams
}

// AttachmentS3Config returns the attachment S3-compatible object storage
// configuration derived from runtime Config fields.
func (c Config) AttachmentS3Config() attachments.S3Config {
	return attachments.S3Config{
		Bucket:          c.AttachmentS3Bucket,
		Endpoint:        c.AttachmentS3Endpoint,
		Region:          c.AttachmentS3Region,
		Prefix:          c.AttachmentS3Prefix,
		AccessKeyID:     c.AttachmentS3AccessKeyID,
		SecretAccessKey: c.AttachmentS3SecretAccessKey,
		PathStyle:       c.AttachmentS3PathStyle,
	}
}

// EffectiveAttachmentBackend returns the effective attachment storage backend
// identifier ("s3", "local_disk", or "memory").
func (c Config) EffectiveAttachmentBackend() string {
	if strings.TrimSpace(c.AttachmentS3Bucket) != "" {
		return "s3"
	}
	if strings.TrimSpace(c.AttachmentDir) != "" || strings.TrimSpace(c.DataPath) != "" {
		return "local_disk"
	}
	return "memory"
}

// FieldSource returns the configuration origin ("default", "env", or "file")
// for the given environment variable key.
func (c Config) FieldSource(envKey string) string {
	if c.sources != nil {
		if src, ok := c.sources[envKey]; ok && src != "" {
			return src
		}
	}
	return "default"
}

// AdminReady reports whether operator admin routes are explicitly enabled with
// a non-empty bootstrap credential.
func (c Config) AdminReady() bool {
	return c.AdminEnabled && strings.TrimSpace(c.AdminBootstrapToken) != ""
}

// LoadFromEnv returns a Config populated from environment variables with safe
// local development defaults.
func LoadFromEnv() (Config, error) {
	sources := make(map[string]string)

	getStr := func(key, fallback string) string {
		if v := strings.TrimSpace(os.Getenv(key)); v != "" {
			sources[key] = "env"
			return v
		}
		sources[key] = "default"
		return fallback
	}

	dataPath := DefaultDataPath
	sources["MUMBO_DATA_PATH"] = "default"
	if raw, ok := os.LookupEnv("MUMBO_DATA_PATH"); ok {
		dataPath = strings.TrimSpace(raw)
		sources["MUMBO_DATA_PATH"] = "env"
	}

	dbDriver := DefaultDBDriver
	sources["MUMBO_DB_DRIVER"] = "default"
	if raw := strings.TrimSpace(os.Getenv("MUMBO_DB_DRIVER")); raw != "" {
		dbDriver = strings.ToLower(raw)
		sources["MUMBO_DB_DRIVER"] = "env"
	}

	dbDSN := DefaultDBDSN
	sources["MUMBO_DB_DSN"] = "default"
	if raw, ok := os.LookupEnv("MUMBO_DB_DSN"); ok {
		dbDSN = strings.TrimSpace(raw)
		sources["MUMBO_DB_DSN"] = "env"
	}

	policyPath := DefaultPolicyPath
	sources["MUMBO_POLICY_PATH"] = "default"
	if raw, ok := os.LookupEnv("MUMBO_POLICY_PATH"); ok {
		policyPath = strings.TrimSpace(raw)
		sources["MUMBO_POLICY_PATH"] = "env"
	}

	aclPath := DefaultACLPath
	sources["MUMBO_ACL_PATH"] = "default"
	if raw, ok := os.LookupEnv("MUMBO_ACL_PATH"); ok {
		aclPath = strings.TrimSpace(raw)
		sources["MUMBO_ACL_PATH"] = "env"
	}

	rbacPath := DefaultRBACPath
	sources["MUMBO_RBAC_PATH"] = "default"
	if raw, ok := os.LookupEnv("MUMBO_RBAC_PATH"); ok {
		rbacPath = strings.TrimSpace(raw)
		sources["MUMBO_RBAC_PATH"] = "env"
	}

	usersPath := DefaultUsersPath
	sources["MUMBO_USERS_PATH"] = "default"
	if raw, ok := os.LookupEnv("MUMBO_USERS_PATH"); ok {
		usersPath = strings.TrimSpace(raw)
		sources["MUMBO_USERS_PATH"] = "env"
	}

	auditPath := DefaultAuditPath
	sources["MUMBO_AUDIT_PATH"] = "default"
	if raw, ok := os.LookupEnv("MUMBO_AUDIT_PATH"); ok {
		auditPath = strings.TrimSpace(raw)
		sources["MUMBO_AUDIT_PATH"] = "env"
	}

	messagePath := DefaultMessagePath
	sources["MUMBO_MESSAGE_PATH"] = "default"
	if raw, ok := os.LookupEnv("MUMBO_MESSAGE_PATH"); ok {
		messagePath = strings.TrimSpace(raw)
		sources["MUMBO_MESSAGE_PATH"] = "env"
	}

	authPath := DefaultAuthPath
	sources["MUMBO_AUTH_PATH"] = "default"
	if raw, ok := os.LookupEnv("MUMBO_AUTH_PATH"); ok {
		authPath = strings.TrimSpace(raw)
		sources["MUMBO_AUTH_PATH"] = "env"
	}

	instancePassphraseHash := strings.TrimSpace(os.Getenv("MUMBO_INSTANCE_PASSPHRASE_HASH"))
	if instancePassphraseHash != "" {
		sources["MUMBO_INSTANCE_PASSPHRASE_HASH"] = "env"
	} else {
		sources["MUMBO_INSTANCE_PASSPHRASE_HASH"] = "default"
	}

	profilePath := DefaultProfilePath
	sources["MUMBO_PROFILE_PATH"] = "default"
	if raw, ok := os.LookupEnv("MUMBO_PROFILE_PATH"); ok {
		profilePath = strings.TrimSpace(raw)
		sources["MUMBO_PROFILE_PATH"] = "env"
	}

	avatarDir := DefaultAvatarDir
	sources["MUMBO_AVATAR_DIR"] = "default"
	if raw, ok := os.LookupEnv("MUMBO_AVATAR_DIR"); ok {
		avatarDir = strings.TrimSpace(raw)
		sources["MUMBO_AVATAR_DIR"] = "env"
	}

	attachmentDir := DefaultAttachmentDir
	sources["MUMBO_ATTACHMENT_DIR"] = "default"
	if raw, ok := os.LookupEnv("MUMBO_ATTACHMENT_DIR"); ok {
		attachmentDir = strings.TrimSpace(raw)
		sources["MUMBO_ATTACHMENT_DIR"] = "env"
	}

	adminListenAddr := DefaultAdminListenAddr
	sources["MUMBO_ADMIN_LISTEN_ADDR"] = "default"
	if raw, ok := os.LookupEnv("MUMBO_ADMIN_LISTEN_ADDR"); ok {
		adminListenAddr = strings.TrimSpace(raw)
		sources["MUMBO_ADMIN_LISTEN_ADDR"] = "env"
	}

	mcpAuthToken := strings.TrimSpace(os.Getenv("MUMBO_MCP_AUTH_TOKEN"))
	if mcpAuthToken != "" {
		sources["MUMBO_MCP_AUTH_TOKEN"] = "env"
	} else {
		sources["MUMBO_MCP_AUTH_TOKEN"] = "default"
	}

	mixerSharedSecret := strings.TrimSpace(os.Getenv("MUMBO_MIXER_SHARED_SECRET"))
	if mixerSharedSecret != "" {
		sources["MUMBO_MIXER_SHARED_SECRET"] = "env"
	} else {
		sources["MUMBO_MIXER_SHARED_SECRET"] = "default"
	}

	cfg := Config{
		ListenAddr:                      getStr("MUMBO_LISTEN_ADDR", DefaultListenAddr),
		LiveKitURL:                      getStr("LIVEKIT_URL", DefaultLiveKitURL),
		LiveKitAPIKey:                   getStr("LIVEKIT_API_KEY", DefaultLiveKitAPIKey),
		LiveKitAPISecret:                getStr("LIVEKIT_API_SECRET", DefaultLiveKitAPISecret),
		LiveKitRPCTimeout:               DefaultLiveKitRPCTimeout,
		LiveKitRPCMaxAttempts:           DefaultLiveKitRPCMaxAttempts,
		LiveKitRPCRetryBaseDelay:        DefaultLiveKitRPCRetryBaseDelay,
		LiveKitRPCRetryMaxDelay:         DefaultLiveKitRPCRetryMaxDelay,
		LiveKitTokenRevocationEnabled:   DefaultLiveKitTokenRevocationEnabled,
		LiveKitTokenRevocationTTL:       DefaultLiveKitTokenRevocationTTL,
		DataPath:                        dataPath,
		NodesPath:                       getStr("MUMBO_NODES_PATH", ""),
		DBDriver:                        dbDriver,
		DBDSN:                           dbDSN,
		PolicyPath:                      policyPath,
		ACLPath:                         aclPath,
		RBACPath:                        rbacPath,
		UsersPath:                       usersPath,
		AuditPath:                       auditPath,
		MessagePath:                     messagePath,
		AuthPath:                        authPath,
		AuthMode:                        DefaultAuthMode,
		InstancePassphraseHash:          instancePassphraseHash,
		AuthAccessTokenTTL:              DefaultAuthAccessTokenTTL,
		AuthRefreshTokenTTL:             DefaultAuthRefreshTokenTTL,
		AuthAllowLocalAccounts:          DefaultAuthAllowLocalAccounts,
		AuthRateLimitPerMin:             DefaultAuthRateLimitPerMin,
		ProfilePath:                     profilePath,
		AvatarDir:                       avatarDir,
		AvatarMaxBytes:                  DefaultAvatarMaxBytes,
		AttachmentDir:                   attachmentDir,
		AttachmentS3Bucket:              getStr("MUMBO_ATTACHMENT_S3_BUCKET", ""),
		AttachmentS3Endpoint:            getStr("MUMBO_ATTACHMENT_S3_ENDPOINT", ""),
		AttachmentS3Region:              getStr("MUMBO_ATTACHMENT_S3_REGION", ""),
		AttachmentS3Prefix:              getStr("MUMBO_ATTACHMENT_S3_PREFIX", ""),
		AttachmentS3AccessKeyID:         getStr("MUMBO_ATTACHMENT_S3_ACCESS_KEY_ID", ""),
		AttachmentS3SecretAccessKey:     getStr("MUMBO_ATTACHMENT_S3_SECRET_ACCESS_KEY", ""),
		AttachmentS3PathStyle:           false,
		AttachmentMaxBytes:              DefaultAttachmentMaxBytes,
		AttachmentLiveVideoMaxBytes:     DefaultAttachmentLiveVideoMaxBytes,
		AttachmentMaxTotalBytes:         DefaultAttachmentMaxTotalBytes,
		AttachmentMaxUploaderBytes:      DefaultAttachmentMaxUploaderBytes,
		AttachmentOrphanTTL:             DefaultAttachmentOrphanTTL,
		AttachmentRetentionTTL:          DefaultAttachmentRetentionTTL,
		MessageRetentionTTL:             DefaultMessageRetentionTTL,
		RetentionMaxTTL:                 DefaultRetentionMaxTTL,
		MessageCleanupInterval:          DefaultMessageCleanupInterval,
		AttachmentCleanupInterval:       DefaultAttachmentCleanupInterval,
		AttachmentUploadRateLimitPerMin: DefaultAttachmentUploadRateLimitPerMin,
		AttachmentThumbMaxDim:           DefaultAttachmentThumbMaxDim,
		ServerName:                      getStr("MUMBO_SERVER_NAME", DefaultServerName),
		ServerVersion:                   getStr("MUMBO_SERVER_VERSION", DefaultServerVersion),
		ProtocolVersion:                 DefaultProtocolVersion,
		ReadHeaderTimeout:               5 * time.Second,
		ReadTimeout:                     15 * time.Second,
		WriteTimeout:                    15 * time.Second,
		IdleTimeout:                     60 * time.Second,
		ShutdownTimeout:                 10 * time.Second,
		TokenTTL:                        DefaultTokenTTL,
		MCPEnabled:                      DefaultMCPEnabled,
		MCPPath:                         getStr("MUMBO_MCP_PATH", DefaultMCPPath),
		MCPAuthToken:                    mcpAuthToken,
		MCPAllowDebugTools:              DefaultMCPAllowDebugTools,
		MCPAllowAdminTools:              DefaultMCPAllowAdminTools,
		AdminEnabled:                    DefaultAdminEnabled,
		AdminListenAddr:                 adminListenAddr,
		AdminCookieSecure:               DefaultAdminCookieSecure,
		AdminMountPath:                  normalizeMountPath(getStr("MUMBO_ADMIN_MOUNT_PATH", DefaultAdminMountPath)),
		AdminUIDir:                      getStr("MUMBO_ADMIN_UI_DIR", DefaultAdminUIDir),
		MetricsAddr:                     getStr("MUMBO_METRICS_ADDR", DefaultMetricsAddr),
		RedisAddr:                       getStr("MUMBO_REDIS_ADDR", DefaultRedisAddr),
		TokenRateLimitPerMin:            DefaultTokenRateLimitPerMin,
		ChannelCreateRateLimitPerMin:    DefaultChannelCreateRateLimitPerMin,
		MessageRateLimitPerMin:          DefaultMessageRateLimitPerMin,
		TreeBroadcastRateLimitPerMin:    DefaultTreeBroadcastRateLimitPerMin,
		PublicStatsEnabled:              DefaultPublicStatsEnabled,
		StatusExposeCounts:              DefaultStatusExposeCounts,
		ServerLoopbackEnabled:           DefaultServerLoopbackEnabled,
		StatusRateLimitPerMin:           DefaultStatusRateLimitPerMin,
		AdminMutationRateLimitPerMin:    DefaultAdminMutationRateLimitPerMin,
		PresenceReconcileInterval:       DefaultPresenceReconcileInterval,
		TempChannelGracePeriod:          DefaultTempChannelGracePeriod,
		IdentityConflictPolicy:          DefaultIdentityConflictPolicy,
		IngressPublicWHIPURL:            getStr("MUMBO_INGRESS_PUBLIC_WHIP_URL", DefaultIngressPublicWHIPURL),
		LiveMaxConcurrentStreams:        DefaultLiveMaxConcurrentStreams,
		LiveWHIPIdleTTL:                 DefaultLiveWHIPIdleTTL,
		MixerEnabled:                    DefaultMixerEnabled,
		MixerSharedSecret:               mixerSharedSecret,
		MixerHeartbeatTTL:               DefaultMixerHeartbeatTTL,
		MixerTokenTTL:                   DefaultMixerTokenTTL,
		sources:                         sources,
	}
	sources["MUMBO_MIXER_ENABLED"] = "default"
	sources["MUMBO_MIXER_HEARTBEAT_TTL"] = "default"
	sources["MUMBO_MIXER_TOKEN_TTL"] = "default"
	sources["MUMBO_LIVE_MAX_CONCURRENT_STREAMS"] = "default"
	sources["MUMBO_LIVE_WHIP_IDLE_TTL"] = "default"
	sources["MUMBO_TEMP_CHANNEL_GRACE_PERIOD"] = "default"
	sources["MUMBO_IDENTITY_CONFLICT_POLICY"] = "default"
	sources["MUMBO_AVATAR_MAX_BYTES"] = "default"
	sources["MUMBO_ATTACHMENT_S3_PATH_STYLE"] = "default"
	sources["MUMBO_ATTACHMENT_MAX_BYTES"] = "default"
	sources["MUMBO_ATTACHMENT_LIVE_VIDEO_MAX_BYTES"] = "default"
	sources["MUMBO_ATTACHMENT_MAX_TOTAL_BYTES"] = "default"
	sources["MUMBO_ATTACHMENT_MAX_UPLOADER_BYTES"] = "default"
	sources["MUMBO_ATTACHMENT_ORPHAN_TTL"] = "default"
	sources["MUMBO_ATTACHMENT_RETENTION_TTL"] = "default"
	sources["MUMBO_MESSAGE_RETENTION_TTL"] = "default"
	sources["MUMBO_RETENTION_MAX_TTL"] = "default"
	sources["MUMBO_MESSAGE_CLEANUP_INTERVAL"] = "default"
	sources["MUMBO_ATTACHMENT_CLEANUP_INTERVAL"] = "default"
	sources["MUMBO_ATTACHMENT_UPLOAD_RATE_LIMIT_PER_MIN"] = "default"
	sources["MUMBO_ATTACHMENT_THUMB_MAX_DIM"] = "default"

	if raw := strings.TrimSpace(os.Getenv("MUMBO_AVATAR_MAX_BYTES")); raw != "" {
		limit, err := strconv.ParseInt(raw, 10, 64)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_AVATAR_MAX_BYTES %q: %w", raw, err)
		}
		if limit <= 0 || limit > MaxAllowedAvatarMaxBytes {
			return Config{}, fmt.Errorf("invalid MUMBO_AVATAR_MAX_BYTES %q: must be between 1 and %d", raw, MaxAllowedAvatarMaxBytes)
		}
		cfg.AvatarMaxBytes = limit
		sources["MUMBO_AVATAR_MAX_BYTES"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_ATTACHMENT_S3_PATH_STYLE")); raw != "" {
		pathStyle, err := strconv.ParseBool(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_ATTACHMENT_S3_PATH_STYLE %q: %w", raw, err)
		}
		cfg.AttachmentS3PathStyle = pathStyle
		sources["MUMBO_ATTACHMENT_S3_PATH_STYLE"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_ATTACHMENT_MAX_BYTES")); raw != "" {
		maxBytes, err := strconv.ParseInt(raw, 10, 64)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_ATTACHMENT_MAX_BYTES %q: %w", raw, err)
		}
		cfg.AttachmentMaxBytes = maxBytes
		sources["MUMBO_ATTACHMENT_MAX_BYTES"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_ATTACHMENT_LIVE_VIDEO_MAX_BYTES")); raw != "" {
		maxBytes, err := strconv.ParseInt(raw, 10, 64)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_ATTACHMENT_LIVE_VIDEO_MAX_BYTES %q: %w", raw, err)
		}
		cfg.AttachmentLiveVideoMaxBytes = maxBytes
		sources["MUMBO_ATTACHMENT_LIVE_VIDEO_MAX_BYTES"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_ATTACHMENT_MAX_TOTAL_BYTES")); raw != "" {
		maxTotal, err := strconv.ParseInt(raw, 10, 64)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_ATTACHMENT_MAX_TOTAL_BYTES %q: %w", raw, err)
		}
		cfg.AttachmentMaxTotalBytes = maxTotal
		sources["MUMBO_ATTACHMENT_MAX_TOTAL_BYTES"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_ATTACHMENT_MAX_UPLOADER_BYTES")); raw != "" {
		maxUploader, err := strconv.ParseInt(raw, 10, 64)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_ATTACHMENT_MAX_UPLOADER_BYTES %q: %w", raw, err)
		}
		cfg.AttachmentMaxUploaderBytes = maxUploader
		sources["MUMBO_ATTACHMENT_MAX_UPLOADER_BYTES"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_ATTACHMENT_ORPHAN_TTL")); raw != "" {
		ttl, err := time.ParseDuration(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_ATTACHMENT_ORPHAN_TTL %q: %w", raw, err)
		}
		cfg.AttachmentOrphanTTL = ttl
		sources["MUMBO_ATTACHMENT_ORPHAN_TTL"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_ATTACHMENT_RETENTION_TTL")); raw != "" {
		ttl, err := time.ParseDuration(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_ATTACHMENT_RETENTION_TTL %q: %w", raw, err)
		}
		cfg.AttachmentRetentionTTL = ttl
		sources["MUMBO_ATTACHMENT_RETENTION_TTL"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_MESSAGE_RETENTION_TTL")); raw != "" {
		ttl, err := time.ParseDuration(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_MESSAGE_RETENTION_TTL %q: %w", raw, err)
		}
		cfg.MessageRetentionTTL = ttl
		sources["MUMBO_MESSAGE_RETENTION_TTL"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_RETENTION_MAX_TTL")); raw != "" {
		ttl, err := time.ParseDuration(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_RETENTION_MAX_TTL %q: %w", raw, err)
		}
		cfg.RetentionMaxTTL = ttl
		sources["MUMBO_RETENTION_MAX_TTL"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_MESSAGE_CLEANUP_INTERVAL")); raw != "" {
		interval, err := time.ParseDuration(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_MESSAGE_CLEANUP_INTERVAL %q: %w", raw, err)
		}
		cfg.MessageCleanupInterval = interval
		sources["MUMBO_MESSAGE_CLEANUP_INTERVAL"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_ATTACHMENT_CLEANUP_INTERVAL")); raw != "" {
		interval, err := time.ParseDuration(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_ATTACHMENT_CLEANUP_INTERVAL %q: %w", raw, err)
		}
		cfg.AttachmentCleanupInterval = interval
		sources["MUMBO_ATTACHMENT_CLEANUP_INTERVAL"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_ATTACHMENT_UPLOAD_RATE_LIMIT_PER_MIN")); raw != "" {
		limit, err := strconv.Atoi(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_ATTACHMENT_UPLOAD_RATE_LIMIT_PER_MIN %q: %w", raw, err)
		}
		cfg.AttachmentUploadRateLimitPerMin = limit
		sources["MUMBO_ATTACHMENT_UPLOAD_RATE_LIMIT_PER_MIN"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_ATTACHMENT_THUMB_MAX_DIM")); raw != "" {
		dim, err := strconv.Atoi(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_ATTACHMENT_THUMB_MAX_DIM %q: %w", raw, err)
		}
		cfg.AttachmentThumbMaxDim = dim
		sources["MUMBO_ATTACHMENT_THUMB_MAX_DIM"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_MCP_ENABLED")); raw != "" {
		enabled, err := strconv.ParseBool(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_MCP_ENABLED %q: %w", raw, err)
		}
		cfg.MCPEnabled = enabled
		sources["MUMBO_MCP_ENABLED"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_MCP_DEBUG_TOOLS")); raw != "" {
		allow, err := strconv.ParseBool(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_MCP_DEBUG_TOOLS %q: %w", raw, err)
		}
		cfg.MCPAllowDebugTools = allow
		sources["MUMBO_MCP_DEBUG_TOOLS"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_MCP_ADMIN_TOOLS")); raw != "" {
		allow, err := strconv.ParseBool(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_MCP_ADMIN_TOOLS %q: %w", raw, err)
		}
		cfg.MCPAllowAdminTools = allow
		sources["MUMBO_MCP_ADMIN_TOOLS"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_TOKEN_TTL")); raw != "" {
		ttl, err := time.ParseDuration(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_TOKEN_TTL %q: %w", raw, err)
		}
		cfg.TokenTTL = ttl
		sources["MUMBO_TOKEN_TTL"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_SHUTDOWN_TIMEOUT")); raw != "" {
		timeout, err := time.ParseDuration(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_SHUTDOWN_TIMEOUT %q: %w", raw, err)
		}
		cfg.ShutdownTimeout = timeout
		sources["MUMBO_SHUTDOWN_TIMEOUT"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("LIVEKIT_RPC_TIMEOUT")); raw != "" {
		timeout, err := time.ParseDuration(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid LIVEKIT_RPC_TIMEOUT %q: %w", raw, err)
		}
		cfg.LiveKitRPCTimeout = timeout
		sources["LIVEKIT_RPC_TIMEOUT"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("LIVEKIT_RPC_MAX_ATTEMPTS")); raw != "" {
		attempts, err := strconv.Atoi(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid LIVEKIT_RPC_MAX_ATTEMPTS %q: %w", raw, err)
		}
		cfg.LiveKitRPCMaxAttempts = attempts
		sources["LIVEKIT_RPC_MAX_ATTEMPTS"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("LIVEKIT_RPC_RETRY_BASE_DELAY")); raw != "" {
		delay, err := time.ParseDuration(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid LIVEKIT_RPC_RETRY_BASE_DELAY %q: %w", raw, err)
		}
		cfg.LiveKitRPCRetryBaseDelay = delay
		sources["LIVEKIT_RPC_RETRY_BASE_DELAY"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("LIVEKIT_RPC_RETRY_MAX_DELAY")); raw != "" {
		delay, err := time.ParseDuration(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid LIVEKIT_RPC_RETRY_MAX_DELAY %q: %w", raw, err)
		}
		cfg.LiveKitRPCRetryMaxDelay = delay
		sources["LIVEKIT_RPC_RETRY_MAX_DELAY"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("LIVEKIT_TOKEN_REVOCATION_ENABLED")); raw != "" {
		enabled, err := strconv.ParseBool(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid LIVEKIT_TOKEN_REVOCATION_ENABLED %q: %w", raw, err)
		}
		cfg.LiveKitTokenRevocationEnabled = enabled
		sources["LIVEKIT_TOKEN_REVOCATION_ENABLED"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("LIVEKIT_TOKEN_REVOCATION_TTL")); raw != "" {
		ttl, err := time.ParseDuration(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid LIVEKIT_TOKEN_REVOCATION_TTL %q: %w", raw, err)
		}
		cfg.LiveKitTokenRevocationTTL = ttl
		sources["LIVEKIT_TOKEN_REVOCATION_TTL"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_ADMIN_ENABLED")); raw != "" {
		enabled, err := strconv.ParseBool(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_ADMIN_ENABLED %q: %w", raw, err)
		}
		cfg.AdminEnabled = enabled
		sources["MUMBO_ADMIN_ENABLED"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_ADMIN_COOKIE_SECURE")); raw != "" {
		secure, err := strconv.ParseBool(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_ADMIN_COOKIE_SECURE %q: %w", raw, err)
		}
		cfg.AdminCookieSecure = secure
		sources["MUMBO_ADMIN_COOKIE_SECURE"] = "env"
	}

	rawAdminToken := strings.TrimSpace(os.Getenv("MUMBO_ADMIN_BOOTSTRAP_TOKEN"))
	rawAdminTokenFile := strings.TrimSpace(os.Getenv("MUMBO_ADMIN_BOOTSTRAP_TOKEN_FILE"))
	if rawAdminToken != "" && rawAdminTokenFile != "" {
		return Config{}, errors.New("set only one of MUMBO_ADMIN_BOOTSTRAP_TOKEN or MUMBO_ADMIN_BOOTSTRAP_TOKEN_FILE")
	}
	if rawAdminToken != "" {
		cfg.AdminBootstrapToken = rawAdminToken
		sources["MUMBO_ADMIN_BOOTSTRAP_TOKEN"] = "env"
	} else if rawAdminTokenFile != "" {
		data, err := os.ReadFile(rawAdminTokenFile)
		if err != nil {
			return Config{}, fmt.Errorf("failed to read MUMBO_ADMIN_BOOTSTRAP_TOKEN_FILE: %w", err)
		}
		token := strings.TrimSpace(string(data))
		if token == "" {
			return Config{}, errors.New("MUMBO_ADMIN_BOOTSTRAP_TOKEN_FILE must not be empty")
		}
		cfg.AdminBootstrapToken = token
		cfg.AdminBootstrapTokenFile = rawAdminTokenFile
		sources["MUMBO_ADMIN_BOOTSTRAP_TOKEN_FILE"] = "file"
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_TRUSTED_PROXIES")); raw != "" {
		proxies, err := parseTrustedProxies(raw)
		if err != nil {
			return Config{}, err
		}
		cfg.TrustedProxies = proxies
		sources["MUMBO_TRUSTED_PROXIES"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_TOKEN_RATE_LIMIT_PER_MIN")); raw != "" {
		limit, err := strconv.Atoi(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_TOKEN_RATE_LIMIT_PER_MIN %q: %w", raw, err)
		}
		cfg.TokenRateLimitPerMin = limit
		sources["MUMBO_TOKEN_RATE_LIMIT_PER_MIN"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_CHANNEL_CREATE_RATE_LIMIT_PER_MIN")); raw != "" {
		limit, err := strconv.Atoi(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_CHANNEL_CREATE_RATE_LIMIT_PER_MIN %q: %w", raw, err)
		}
		cfg.ChannelCreateRateLimitPerMin = limit
		sources["MUMBO_CHANNEL_CREATE_RATE_LIMIT_PER_MIN"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_MESSAGE_RATE_LIMIT_PER_MIN")); raw != "" {
		limit, err := strconv.Atoi(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_MESSAGE_RATE_LIMIT_PER_MIN %q: %w", raw, err)
		}
		cfg.MessageRateLimitPerMin = limit
		sources["MUMBO_MESSAGE_RATE_LIMIT_PER_MIN"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_TREE_BROADCAST_RATE_LIMIT_PER_MIN")); raw != "" {
		limit, err := strconv.Atoi(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_TREE_BROADCAST_RATE_LIMIT_PER_MIN %q: %w", raw, err)
		}
		cfg.TreeBroadcastRateLimitPerMin = limit
		sources["MUMBO_TREE_BROADCAST_RATE_LIMIT_PER_MIN"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_PUBLIC_STATS_ENABLED")); raw != "" {
		enabled, err := strconv.ParseBool(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_PUBLIC_STATS_ENABLED %q: %w", raw, err)
		}
		cfg.PublicStatsEnabled = enabled
		sources["MUMBO_PUBLIC_STATS_ENABLED"] = "env"
	}

	sources["MUMBO_STATUS_EXPOSE_COUNTS"] = "default"
	if raw := strings.TrimSpace(os.Getenv("MUMBO_STATUS_EXPOSE_COUNTS")); raw != "" {
		enabled, err := strconv.ParseBool(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_STATUS_EXPOSE_COUNTS %q: %w", raw, err)
		}
		cfg.StatusExposeCounts = enabled
		sources["MUMBO_STATUS_EXPOSE_COUNTS"] = "env"
	}

	sources["MUMBO_SERVER_LOOPBACK_ENABLED"] = "default"
	if raw := strings.TrimSpace(os.Getenv("MUMBO_SERVER_LOOPBACK_ENABLED")); raw != "" {
		enabled, err := strconv.ParseBool(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_SERVER_LOOPBACK_ENABLED %q: %w", raw, err)
		}
		cfg.ServerLoopbackEnabled = enabled
		sources["MUMBO_SERVER_LOOPBACK_ENABLED"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_STATUS_RATE_LIMIT_PER_MIN")); raw != "" {
		limit, err := strconv.Atoi(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_STATUS_RATE_LIMIT_PER_MIN %q: %w", raw, err)
		}
		cfg.StatusRateLimitPerMin = limit
		sources["MUMBO_STATUS_RATE_LIMIT_PER_MIN"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_ADMIN_MUTATION_RATE_LIMIT_PER_MIN")); raw != "" {
		limit, err := strconv.Atoi(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_ADMIN_MUTATION_RATE_LIMIT_PER_MIN %q: %w", raw, err)
		}
		cfg.AdminMutationRateLimitPerMin = limit
		sources["MUMBO_ADMIN_MUTATION_RATE_LIMIT_PER_MIN"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_PRESENCE_RECONCILE_INTERVAL")); raw != "" {
		interval, err := time.ParseDuration(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_PRESENCE_RECONCILE_INTERVAL %q: %w", raw, err)
		}
		cfg.PresenceReconcileInterval = interval
		sources["MUMBO_PRESENCE_RECONCILE_INTERVAL"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_TEMP_CHANNEL_GRACE_PERIOD")); raw != "" {
		grace, err := time.ParseDuration(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_TEMP_CHANNEL_GRACE_PERIOD %q: %w", raw, err)
		}
		cfg.TempChannelGracePeriod = grace
		sources["MUMBO_TEMP_CHANNEL_GRACE_PERIOD"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_IDENTITY_CONFLICT_POLICY")); raw != "" {
		normalized := strings.ToLower(raw)
		if !IsValidIdentityConflictPolicy(normalized) {
			return Config{}, fmt.Errorf(
				"invalid MUMBO_IDENTITY_CONFLICT_POLICY %q: must be one of %q, %q, %q",
				raw,
				IdentityConflictPolicyAllowSFUDefault,
				IdentityConflictPolicyReject,
				IdentityConflictPolicyTakeover,
			)
		}
		cfg.IdentityConflictPolicy = normalized
		sources["MUMBO_IDENTITY_CONFLICT_POLICY"] = "env"
	}

	sources["MUMBO_AUTH_MODE"] = "default"
	if raw := strings.TrimSpace(os.Getenv("MUMBO_AUTH_MODE")); raw != "" {
		mode := auth.NormalizeAuthMode(raw)
		if !mode.Valid() {
			return Config{}, fmt.Errorf("invalid MUMBO_AUTH_MODE %q: must be one of optional, required, passphrase, invite_only", raw)
		}
		cfg.AuthMode = string(mode)
		sources["MUMBO_AUTH_MODE"] = "env"
	}

	sources["MUMBO_AUTH_ACCESS_TOKEN_TTL"] = "default"
	if raw := strings.TrimSpace(os.Getenv("MUMBO_AUTH_ACCESS_TOKEN_TTL")); raw != "" {
		ttl, err := time.ParseDuration(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_AUTH_ACCESS_TOKEN_TTL %q: %w", raw, err)
		}
		cfg.AuthAccessTokenTTL = ttl
		sources["MUMBO_AUTH_ACCESS_TOKEN_TTL"] = "env"
	}

	sources["MUMBO_AUTH_REFRESH_TOKEN_TTL"] = "default"
	if raw := strings.TrimSpace(os.Getenv("MUMBO_AUTH_REFRESH_TOKEN_TTL")); raw != "" {
		ttl, err := time.ParseDuration(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_AUTH_REFRESH_TOKEN_TTL %q: %w", raw, err)
		}
		cfg.AuthRefreshTokenTTL = ttl
		sources["MUMBO_AUTH_REFRESH_TOKEN_TTL"] = "env"
	}

	sources["MUMBO_AUTH_ALLOW_LOCAL_ACCOUNTS"] = "default"
	if raw := strings.TrimSpace(os.Getenv("MUMBO_AUTH_ALLOW_LOCAL_ACCOUNTS")); raw != "" {
		allowed, err := strconv.ParseBool(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_AUTH_ALLOW_LOCAL_ACCOUNTS %q: %w", raw, err)
		}
		cfg.AuthAllowLocalAccounts = allowed
		sources["MUMBO_AUTH_ALLOW_LOCAL_ACCOUNTS"] = "env"
	}

	sources["MUMBO_GUEST_DIRECT_MESSAGES"] = "default"
	if raw := strings.TrimSpace(os.Getenv("MUMBO_GUEST_DIRECT_MESSAGES")); raw != "" {
		allowed, err := strconv.ParseBool(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_GUEST_DIRECT_MESSAGES %q: %w", raw, err)
		}
		cfg.GuestDirectMessages = allowed
		sources["MUMBO_GUEST_DIRECT_MESSAGES"] = "env"
	}

	sources["MUMBO_AUTH_RATE_LIMIT_PER_MIN"] = "default"
	if raw := strings.TrimSpace(os.Getenv("MUMBO_AUTH_RATE_LIMIT_PER_MIN")); raw != "" {
		limit, err := strconv.Atoi(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_AUTH_RATE_LIMIT_PER_MIN %q: %w", raw, err)
		}
		cfg.AuthRateLimitPerMin = limit
		sources["MUMBO_AUTH_RATE_LIMIT_PER_MIN"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_LIVE_MAX_CONCURRENT_STREAMS")); raw != "" {
		limit, err := strconv.Atoi(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_LIVE_MAX_CONCURRENT_STREAMS %q: %w", raw, err)
		}
		cfg.LiveMaxConcurrentStreams = limit
		sources["MUMBO_LIVE_MAX_CONCURRENT_STREAMS"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_LIVE_WHIP_IDLE_TTL")); raw != "" {
		ttl, err := time.ParseDuration(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_LIVE_WHIP_IDLE_TTL %q: %w", raw, err)
		}
		cfg.LiveWHIPIdleTTL = ttl
		sources["MUMBO_LIVE_WHIP_IDLE_TTL"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_MIXER_ENABLED")); raw != "" {
		enabled, err := strconv.ParseBool(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_MIXER_ENABLED %q: %w", raw, err)
		}
		cfg.MixerEnabled = enabled
		sources["MUMBO_MIXER_ENABLED"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_MIXER_HEARTBEAT_TTL")); raw != "" {
		ttl, err := time.ParseDuration(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_MIXER_HEARTBEAT_TTL %q: %w", raw, err)
		}
		if ttl < MinMixerHeartbeatTTL || ttl > MaxMixerHeartbeatTTL {
			return Config{}, fmt.Errorf("invalid MUMBO_MIXER_HEARTBEAT_TTL %q: must be between %s and %s", raw, MinMixerHeartbeatTTL, MaxMixerHeartbeatTTL)
		}
		cfg.MixerHeartbeatTTL = ttl
		sources["MUMBO_MIXER_HEARTBEAT_TTL"] = "env"
	}

	if raw := strings.TrimSpace(os.Getenv("MUMBO_MIXER_TOKEN_TTL")); raw != "" {
		ttl, err := time.ParseDuration(raw)
		if err != nil {
			return Config{}, fmt.Errorf("invalid MUMBO_MIXER_TOKEN_TTL %q: %w", raw, err)
		}
		if ttl <= 0 {
			return Config{}, fmt.Errorf("invalid MUMBO_MIXER_TOKEN_TTL %q: must be positive", raw)
		}
		cfg.MixerTokenTTL = ttl
		sources["MUMBO_MIXER_TOKEN_TTL"] = "env"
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
	if c.LiveKitTokenRevocationTTL < 0 {
		return errors.New("LIVEKIT_TOKEN_REVOCATION_TTL must be non-negative")
	}
	if c.MCPEnabled {
		path := strings.TrimSpace(c.MCPPath)
		if path == "" || !strings.HasPrefix(path, "/") {
			return errors.New("MUMBO_MCP_PATH must be non-empty and start with /")
		}
	}
	if c.AdminEnabled && strings.TrimSpace(c.AdminBootstrapToken) == "" {
		return errors.New("MUMBO_ADMIN_BOOTSTRAP_TOKEN or MUMBO_ADMIN_BOOTSTRAP_TOKEN_FILE must be set when MUMBO_ADMIN_ENABLED=true")
	}
	if err := validateAdminMountPath(c.AdminMountPath, c.MCPEnabled, c.MCPPath); err != nil {
		return err
	}
	for _, p := range c.TrustedProxies {
		if !p.IsValid() {
			return errors.New("MUMBO_TRUSTED_PROXIES contains an invalid CIDR prefix")
		}
	}
	if c.TokenRateLimitPerMin < 0 {
		return errors.New("MUMBO_TOKEN_RATE_LIMIT_PER_MIN must be non-negative")
	}
	if c.ChannelCreateRateLimitPerMin < 0 {
		return errors.New("MUMBO_CHANNEL_CREATE_RATE_LIMIT_PER_MIN must be non-negative")
	}
	if c.MessageRateLimitPerMin < 0 {
		return errors.New("MUMBO_MESSAGE_RATE_LIMIT_PER_MIN must be non-negative")
	}
	if c.TreeBroadcastRateLimitPerMin < 0 {
		return errors.New("MUMBO_TREE_BROADCAST_RATE_LIMIT_PER_MIN must be non-negative")
	}
	if err := c.AttachmentS3Config().Validate(); err != nil {
		return err
	}
	if c.AttachmentMaxBytes < 0 {
		return errors.New("MUMBO_ATTACHMENT_MAX_BYTES must be non-negative")
	}
	if c.AttachmentLiveVideoMaxBytes < 0 {
		return errors.New("MUMBO_ATTACHMENT_LIVE_VIDEO_MAX_BYTES must be non-negative")
	}
	if c.AttachmentMaxTotalBytes < 0 {
		return errors.New("MUMBO_ATTACHMENT_MAX_TOTAL_BYTES must be non-negative")
	}
	if c.AttachmentMaxUploaderBytes < 0 {
		return errors.New("MUMBO_ATTACHMENT_MAX_UPLOADER_BYTES must be non-negative")
	}
	if c.AttachmentOrphanTTL < 0 {
		return errors.New("MUMBO_ATTACHMENT_ORPHAN_TTL must be non-negative")
	}
	if c.RetentionMaxTTL < MinRetentionTTL {
		return fmt.Errorf("MUMBO_RETENTION_MAX_TTL must be >= %s", MinRetentionTTL)
	}
	if c.MessageRetentionTTL < MinRetentionTTL || c.MessageRetentionTTL > c.RetentionMaxTTL {
		return fmt.Errorf("MUMBO_MESSAGE_RETENTION_TTL must be between %s and %s (0/unlimited is not allowed)", MinRetentionTTL, c.RetentionMaxTTL)
	}
	if c.AttachmentRetentionTTL < MinRetentionTTL || c.AttachmentRetentionTTL > c.RetentionMaxTTL {
		return fmt.Errorf("MUMBO_ATTACHMENT_RETENTION_TTL must be between %s and %s (0/unlimited is not allowed)", MinRetentionTTL, c.RetentionMaxTTL)
	}
	if c.MessageCleanupInterval < 0 {
		return errors.New("MUMBO_MESSAGE_CLEANUP_INTERVAL must be non-negative")
	}
	if c.AttachmentCleanupInterval < 0 {
		return errors.New("MUMBO_ATTACHMENT_CLEANUP_INTERVAL must be non-negative")
	}
	if c.AttachmentUploadRateLimitPerMin < 0 {
		return errors.New("MUMBO_ATTACHMENT_UPLOAD_RATE_LIMIT_PER_MIN must be non-negative")
	}
	if c.AttachmentThumbMaxDim != 0 && (c.AttachmentThumbMaxDim < attachments.MinThumbMaxDimension || c.AttachmentThumbMaxDim > attachments.MaxThumbMaxDimension) {
		return fmt.Errorf(
			"MUMBO_ATTACHMENT_THUMB_MAX_DIM must be 0 (default %d) or between %d and %d",
			attachments.DefaultThumbMaxDimension,
			attachments.MinThumbMaxDimension,
			attachments.MaxThumbMaxDimension,
		)
	}
	if c.StatusRateLimitPerMin < 0 {
		return errors.New("MUMBO_STATUS_RATE_LIMIT_PER_MIN must be non-negative")
	}
	if c.PresenceReconcileInterval < 0 {
		return errors.New("MUMBO_PRESENCE_RECONCILE_INTERVAL must be non-negative")
	}
	if c.TempChannelGracePeriod < 0 {
		return errors.New("MUMBO_TEMP_CHANNEL_GRACE_PERIOD must be non-negative")
	}
	if c.AvatarMaxBytes < 0 || c.AvatarMaxBytes > MaxAllowedAvatarMaxBytes {
		return fmt.Errorf("MUMBO_AVATAR_MAX_BYTES must be between 0 and %d", MaxAllowedAvatarMaxBytes)
	}
	if strings.TrimSpace(c.DBDriver) != "" && !IsValidDBDriver(c.DBDriver) {
		return fmt.Errorf(
			"invalid MUMBO_DB_DRIVER %q: must be one of %q, %q, %q",
			c.DBDriver,
			DBDriverJSON,
			DBDriverSQLite,
			DBDriverPostgres,
		)
	}
	if driver := c.EffectiveDBDriver(); (driver == DBDriverSQLite || driver == DBDriverPostgres) && strings.TrimSpace(c.DBDSN) == "" {
		return fmt.Errorf("MUMBO_DB_DSN must be set when MUMBO_DB_DRIVER=%s", driver)
	}
	if strings.TrimSpace(c.IdentityConflictPolicy) != "" && !IsValidIdentityConflictPolicy(c.IdentityConflictPolicy) {
		return fmt.Errorf(
			"invalid MUMBO_IDENTITY_CONFLICT_POLICY %q: must be one of %q, %q, %q",
			c.IdentityConflictPolicy,
			IdentityConflictPolicyAllowSFUDefault,
			IdentityConflictPolicyReject,
			IdentityConflictPolicyTakeover,
		)
	}
	authMode := c.EffectiveAuthMode()
	if !authMode.Valid() {
		return fmt.Errorf("invalid MUMBO_AUTH_MODE %q: must be one of optional, required, passphrase, invite_only", c.AuthMode)
	}
	if strings.TrimSpace(c.InstancePassphraseHash) != "" {
		if err := auth.ValidatePasswordHash(c.InstancePassphraseHash); err != nil {
			return fmt.Errorf("invalid MUMBO_INSTANCE_PASSPHRASE_HASH: %w", err)
		}
	}
	if authMode == auth.AuthModePassphrase && strings.TrimSpace(c.InstancePassphraseHash) == "" {
		return errors.New("MUMBO_INSTANCE_PASSPHRASE_HASH must be set when MUMBO_AUTH_MODE=passphrase")
	}
	if c.AuthAccessTokenTTL < 0 {
		return errors.New("MUMBO_AUTH_ACCESS_TOKEN_TTL must be non-negative")
	}
	if c.AuthRefreshTokenTTL < 0 {
		return errors.New("MUMBO_AUTH_REFRESH_TOKEN_TTL must be non-negative")
	}
	if c.AuthAccessTokenTTL > 0 && c.AuthRefreshTokenTTL > 0 && c.AuthRefreshTokenTTL < c.AuthAccessTokenTTL {
		return errors.New("MUMBO_AUTH_REFRESH_TOKEN_TTL must be >= MUMBO_AUTH_ACCESS_TOKEN_TTL")
	}
	if c.AuthRateLimitPerMin < 0 {
		return errors.New("MUMBO_AUTH_RATE_LIMIT_PER_MIN must be non-negative")
	}
	if rawWHIPURL := strings.TrimSpace(c.IngressPublicWHIPURL); rawWHIPURL != "" {
		u, err := url.Parse(rawWHIPURL)
		if err != nil {
			return errors.New("MUMBO_INGRESS_PUBLIC_WHIP_URL must be a valid URL")
		}
		if u.User != nil {
			return errors.New("MUMBO_INGRESS_PUBLIC_WHIP_URL must not contain embedded userinfo credentials")
		}
		if (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" {
			return errors.New("MUMBO_INGRESS_PUBLIC_WHIP_URL must use http or https scheme with a non-empty host")
		}
	}
	if c.LiveMaxConcurrentStreams < 1 {
		return errors.New("MUMBO_LIVE_MAX_CONCURRENT_STREAMS must be >= 1")
	}
	if c.LiveWHIPIdleTTL < 0 {
		return errors.New("MUMBO_LIVE_WHIP_IDLE_TTL must be non-negative")
	}
	if c.MixerHeartbeatTTL != 0 && (c.MixerHeartbeatTTL < MinMixerHeartbeatTTL || c.MixerHeartbeatTTL > MaxMixerHeartbeatTTL) {
		return fmt.Errorf("MUMBO_MIXER_HEARTBEAT_TTL must be between %s and %s", MinMixerHeartbeatTTL, MaxMixerHeartbeatTTL)
	}
	if c.MixerTokenTTL < 0 {
		return errors.New("MUMBO_MIXER_TOKEN_TTL must be positive")
	}
	return nil
}

func parseTrustedProxies(raw string) ([]netip.Prefix, error) {
	parts := strings.Split(raw, ",")
	proxies := make([]netip.Prefix, 0, len(parts))
	for _, part := range parts {
		candidate := strings.TrimSpace(part)
		if candidate == "" {
			return nil, fmt.Errorf("invalid MUMBO_TRUSTED_PROXIES entry %q: empty CIDR", raw)
		}
		prefix, err := netip.ParsePrefix(candidate)
		if err != nil {
			return nil, fmt.Errorf("invalid MUMBO_TRUSTED_PROXIES CIDR %q: %w", candidate, err)
		}
		proxies = append(proxies, prefix.Masked())
	}
	return proxies, nil
}

func normalizeMountPath(raw string) string {
	p := strings.TrimSpace(raw)
	if p == "" || p == "/" {
		return p
	}
	return strings.TrimRight(p, "/")
}

func validateAdminMountPath(mountPath string, mcpEnabled bool, mcpPath string) error {
	if mountPath == "" {
		return nil
	}
	if !strings.HasPrefix(mountPath, "/") || mountPath == "/" {
		return errors.New("MUMBO_ADMIN_MOUNT_PATH must start with / and must not be /")
	}
	if strings.ContainsAny(mountPath, " \t\r\n?#\\%") || strings.Contains(mountPath, "..") || strings.Contains(mountPath, "//") {
		return errors.New("MUMBO_ADMIN_MOUNT_PATH contains invalid characters")
	}
	for _, reserved := range []string{"/api", "/mcp", "/healthz", "/readyz", "/metrics"} {
		if mountPath == reserved || strings.HasPrefix(mountPath, reserved+"/") {
			return fmt.Errorf("MUMBO_ADMIN_MOUNT_PATH %q conflicts with reserved prefix %q", mountPath, reserved)
		}
	}
	if mcpEnabled {
		mcp := strings.TrimRight(strings.TrimSpace(mcpPath), "/")
		if mcp != "" && (mountPath == mcp || strings.HasPrefix(mountPath, mcp+"/") || strings.HasPrefix(mcp, mountPath+"/")) {
			return fmt.Errorf("MUMBO_ADMIN_MOUNT_PATH %q conflicts with MUMBO_MCP_PATH %q", mountPath, mcpPath)
		}
	}
	return nil
}
