import { OpsAPIError, hasRole } from "./client.ts";
import type { OpsAPIClient } from "./client.ts";
import { isBanExpired, maskIPCIDR, validateIPCIDR } from "../features/bans/validation.ts";
import {
  NODE_ID_PATTERN,
  validateNodeHttpUrl,
  validateNodeWSUrl,
} from "../features/nodes/nodeModel.ts";
import type {
  EventStreamCallbacks,
  EventStreamSubscription,
} from "../features/events/sse.ts";
import type {
  AdminAgentDispatchListResponse,
  AdminAllowlistEntry,
  AdminAllowlistEntryResponse,
  AdminAllowlistState,
  AdminAttachmentStatsResponse,
  AdminAuthMethod,
  AdminBan,
  AdminBanListResponse,
  AdminConfigResponse,
  AdminCreateAgentDispatchRequest,
  AdminCreateBanRequest,
  AdminCreateIngressRequest,
  AdminCreateInviteRequest,
  AdminCreateInviteResponse,
  AdminCreateTokenRequest,
  AdminDeafenRequest,
  AdminDeleteAgentDispatchResponse,
  AdminDeleteAttachmentResponse,
  AdminEgressActionResponse,
  AdminEgressListResponse,
  AdminIngressListResponse,
  AdminInvite,
  AdminInviteListResponse,
  AdminJoinTokenResponse,
  AdminKickRequest,
  AdminLiveListResponse,
  AdminModerationResponse,
  AdminMoveRequest,
  AdminMuteRequest,
  AdminOverviewResponse,
  AdminParticipantSummary,
  AdminResetUserBioRequest,
  AdminResetUserBioResponse,
  AdminRetentionPolicyResponse,
  AdminRetentionSweepStats,
  AdminRole,
  AdminRoomMetadataResponse,
  AdminRoomParticipantsResponse,
  AdminRoomSummary,
  AdminRoomsResponse,
  AdminSessionResponse,
  AdminSetAllowlistModeRequest,
  AdminStartEgressRequest,
  AdminUpdateBanRequest,
  AdminUpdateInviteRequest,
  AdminUpdateRetentionPolicyRequest,
  AdminUpdateRoomMetadataRequest,
  AdminUpdateSubscriptionsRequest,
  AdminUpdateSubscriptionsResponse,
  AdminUpsertAllowlistEntryRequest,
  AgentDispatchSnapshot,
  AuditEntry,
  AuditPageResponse,
  AuditQueryParams,
  AuthState,
  Channel,
  ChannelACLResponse,
  ChannelListResponse,
  ChannelRoleOverridesResponse,
  CreateMediaNodeRequest,
  CreateRBACRoleRequest,
  CreateRegisteredUserRequest,
  DashboardSparklines,
  DeleteMediaNodeOptions,
  DeleteMediaNodeResponse,
  DeleteRBACRoleResponse,
  DeleteRegisteredUserResponse,
  DiagnosticEvent,
  EffectivePermissions,
  EgressSnapshot,
  IngressSnapshot,
  LiveStream,
  MCPDiagnosticsResponse,
  MediaNode,
  MediaNodeCapability,
  MediaNodeHealthStatus,
  MediaNodeListResponse,
  MediaNodeProbeResponse,
  MockScenario,
  ParticipantStatsSnapshot,
  PresenceFreshnessSource,
  PutChannelACLRequest,
  PutChannelACLResponse,
  PutChannelRoleOverridesRequest,
  PutChannelRoleOverridesResponse,
  RBACRole,
  RBACRoleListResponse,
  RBACRoleMutationResponse,
  ReadinessResponse,
  RegisteredUser,
  RegisteredUserListQuery,
  RegisteredUserListResponse,
  RegisteredUserMutationResponse,
  UpdateChannelRequest,
  UpdateMediaNodeRequest,
  UpdateRBACRoleRequest,
  UpdateRegisteredUserRequest,
  WebhookDiagnosticsResponse,
} from "./types.ts";

export const MOCK_REFERENCE_TIME = "2026-12-24T12:00:00Z";
export const MOCK_REFERENCE_MS = Date.parse(MOCK_REFERENCE_TIME);
export const MOCK_DEMO_TOKEN = "mock-admin-token";
export const MOCK_CSRF_TOKEN = "mock-csrf-token-9f3c";

export const MOCK_SCENARIOS: ReadonlyArray<MockScenario> = [
  "healthy",
  "degraded-livekit",
  "unconfigured-redis",
  "security-warnings",
  "unauthorized",
  "forbidden",
];

function clone<T>(value: T): T {
  return JSON.parse(JSON.stringify(value)) as T;
}

function buildConfig(scenario: MockScenario): AdminConfigResponse {
  const securityWarning = scenario === "security-warnings";
  return {
    server_name: { value: "Mumbo Production East", source: "env" },
    server_version: { value: "0.4.2", source: "default" },
    protocol_version: { value: "1", source: "default" },
    listen_addr: { value: "0.0.0.0:8080", source: "env" },
    data_path: { value: "/var/lib/mumbo/state.json", source: "env" },
    db_driver: { value: "sqlite", source: "env" },
    db_dsn: { configured: true, redacted: true, source: "env" },
    token_ttl_seconds: { value: 3600, source: "default" },
    identity_conflict_policy: { value: "reject", source: "default" },
    shutdown_timeout_seconds: { value: 10, source: "default" },
    livekit_url: { value: "wss://sfu.example.invalid", source: "env" },
    livekit_api_key: {
      configured: true,
      redacted: true,
      source: "env",
      masked: securityWarning ? "dev***" : "prod***",
    },
    livekit_api_secret: { configured: true, redacted: true, source: "env" },
    livekit_rpc_timeout_seconds: { value: 5, source: "default" },
    livekit_rpc_max_attempts: { value: 3, source: "default" },
    livekit_rpc_retry_base_ms: { value: 150, source: "default" },
    livekit_rpc_retry_max_ms: { value: 1500, source: "default" },
    mcp_enabled: { value: true, source: "env" },
    mcp_path: { value: "/mcp", source: "default" },
    mcp_allow_debug_tools: { value: securityWarning, source: securityWarning ? "env" : "default" },
    mcp_allow_admin_tools: { value: securityWarning, source: securityWarning ? "env" : "default" },
    mcp_auth_token: {
      configured: !securityWarning,
      redacted: true,
      source: securityWarning ? "default" : "env",
    },
    admin_enabled: { value: true, source: "env" },
    admin_listen_addr: { value: "127.0.0.1:8090", source: "env" },
    admin_mount_path: { value: "/admin", source: "env" },
    admin_cookie_secure: { value: !securityWarning, source: securityWarning ? "env" : "default" },
    admin_bootstrap_token: { configured: true, redacted: true, source: "env" },
    metrics_addr: { value: "127.0.0.1:9090", source: "env" },
    redis_addr: {
      value: scenario === "unconfigured-redis" ? "" : "127.0.0.1:6379",
      source: scenario === "unconfigured-redis" ? "default" : "env",
    },
    server_loopback_enabled: { value: true, source: "default" },
    public_stats_enabled: { value: true, source: "default" },
    auth_mode: {
      value: securityWarning ? "passphrase" : "hybrid",
      source: securityWarning ? "env" : "default",
    },
    instance_passphrase_hash: {
      configured: !securityWarning,
      redacted: true,
      source: securityWarning ? "default" : "env",
    },
    auth_access_token_ttl_seconds: { value: 900, source: "default" },
    auth_refresh_token_ttl_seconds: { value: 2_592_000, source: "default" },
    auth_allow_local_accounts: { value: true, source: "default" },
    trusted_proxies: { value: ["127.0.0.1/32"], source: "env" },
    attachment_backend: { value: "s3", source: "env" },
    attachment_s3_bucket: { value: "mumbo-attachments-dev", source: "env" },
    attachment_s3_region: { value: "us-east-1", source: "env" },
    attachment_s3_prefix: { value: "mumbo/attachments", source: "env" },
    attachment_s3_endpoint: { value: "http://127.0.0.1:9000", source: "env" },
    attachment_s3_path_style: { value: true, source: "env" },
    attachment_s3_access_key_id: {
      configured: true,
      redacted: true,
      source: "env",
      masked: "min***",
    },
    attachment_s3_secret_access_key: { configured: true, redacted: true, source: "env" },
    message_retention_ttl_seconds: { value: 2_592_000, source: "default" },
    attachment_retention_ttl_seconds: { value: 2_592_000, source: "default" },
    retention_max_ttl_seconds: { value: 31_536_000, source: "default" },
    message_cleanup_interval_seconds: { value: 900, source: "default" },
    attachment_cleanup_interval_seconds: { value: 900, source: "default" },
  };
}

function buildReadiness(scenario: MockScenario): ReadinessResponse {
  if (scenario === "degraded-livekit") {
    return {
      status: "not_ready",
      ready: false,
      checked_at: MOCK_REFERENCE_TIME,
      components: {
        persistence: { status: "ok", ready: true, latency_ms: 4 },
        livekit: { status: "not_ready", ready: false, latency_ms: 2004 },
        redis: { status: "ok", ready: true, latency_ms: 2 },
      },
    };
  }

  if (scenario === "unconfigured-redis") {
    return {
      status: "ok",
      ready: true,
      checked_at: MOCK_REFERENCE_TIME,
      components: {
        persistence: { status: "ok", ready: true, latency_ms: 3 },
        livekit: { status: "ok", ready: true, latency_ms: 14 },
        redis: { status: "not_configured", ready: true, latency_ms: 0 },
      },
    };
  }

  return {
    status: "ok",
    ready: true,
    checked_at: MOCK_REFERENCE_TIME,
    components: {
      persistence: { status: "ok", ready: true, latency_ms: 3 },
      livekit: { status: "ok", ready: true, latency_ms: 11 },
      redis: { status: "ok", ready: true, latency_ms: 2 },
    },
  };
}

function buildOverview(scenario: MockScenario): AdminOverviewResponse {
  const securityWarning = scenario === "security-warnings";
  const degraded = scenario === "degraded-livekit";
  return {
    server: {
      name: "Mumbo Production East",
      version: "0.4.2",
      protocol_version: "1",
    },
    uptime_seconds: 174_320,
    runtime: {
      go_version: "go1.24.2",
      goroutines: degraded ? 84 : 42,
      mem_alloc_bytes: degraded ? 54_525_952 : 28_835_840,
      mem_sys_bytes: 96_468_992,
      gc_count: 189,
    },
    counts: {
      channels: 14,
      active_rooms: degraded ? 2 : 6,
      active_participants: degraded ? 7 : 38,
      events_recorded: 12_480,
      events_buffered: 256,
    },
    health: buildReadiness(scenario),
    mcp: {
      enabled: true,
      endpoint: "/mcp",
      debug_tools: securityWarning,
      auth_required: !securityWarning,
      tool_calls: 642,
      tool_errors: degraded ? 9 : 2,
    },
  };
}

function buildWebhookDiagnostics(scenario: MockScenario): WebhookDiagnosticsResponse {
  if (scenario === "security-warnings") {
    return {
      received: 421,
      verified: 412,
      rejected_signature: 7,
      rejected_body: 2,
      events_by_type: {
        participant_joined: 182,
        participant_left: 171,
        room_started: 31,
        room_finished: 28,
      },
      last_received_at: "2026-12-24T11:58:00Z",
      last_verified_at: "2026-12-24T11:12:00Z",
      last_rejected_at: "2026-12-24T11:58:00Z",
      recent_failures: [
        {
          timestamp: "2026-12-24T11:58:00Z",
          reason: "invalid_signature",
          summary: "webhook signature verification failed",
        },
        {
          timestamp: "2026-12-24T11:46:10Z",
          reason: "invalid_body",
          summary: "malformed webhook JSON payload rejected",
        },
      ],
    };
  }

  return {
    received: 1_248,
    verified: 1_248,
    rejected_signature: 0,
    rejected_body: 0,
    events_by_type: {
      participant_joined: 540,
      participant_left: 526,
      room_started: 92,
      room_finished: 90,
    },
    last_received_at: "2026-12-24T11:59:20Z",
    last_verified_at: "2026-12-24T11:59:20Z",
    recent_failures: [],
  };
}

function buildMCPDiagnostics(scenario: MockScenario): MCPDiagnosticsResponse {
  const securityWarning = scenario === "security-warnings";
  const degraded = scenario === "degraded-livekit";
  const tools = [
    "server_info",
    "list_channels",
    "list_presence",
    "get_room_state",
    ...(securityWarning ? ["debug_dump_state"] : []),
  ];
  const toolStats = [
    { name: "server_info", calls: 214, errors: 0, last_call_at: "2026-12-24T11:59:10Z" },
    { name: "list_channels", calls: 268, errors: 0, last_call_at: "2026-12-24T11:58:42Z" },
    { name: "list_presence", calls: 118, errors: degraded ? 7 : 1, last_call_at: "2026-12-24T11:59:05Z" },
    { name: "get_room_state", calls: 42, errors: degraded ? 2 : 1, last_call_at: "2026-12-24T11:55:21Z" },
  ];
  return {
    enabled: true,
    endpoint: "/mcp",
    debug_tools: securityWarning,
    auth_required: !securityWarning,
    registered_tools: tools,
    registered_resources: ["mumbo://server/info", "mumbo://channels/tree", "mumbo://presence/active"],
    registered_prompts: ["diagnose_voice_room", "summarize_channel_layout"],
    total_calls: toolStats.reduce((sum, item) => sum + item.calls, 0),
    total_errors: toolStats.reduce((sum, item) => sum + item.errors, 0),
    last_call_at: "2026-12-24T11:59:10Z",
    tool_stats: toolStats,
  };
}

function buildInitialBans(): AdminBan[] {
  return [
    {
      id: "ban-001",
      identity: "spam-bot-01",
      reason: "Automated flooding in lobby",
      expires_at: "2027-01-10T00:00:00Z",
      version: 2,
      created_by: "bootstrap-admin",
      created_at: "2026-12-20T09:15:00Z",
      updated_at: "2026-12-22T14:30:00Z",
    },
    {
      id: "ban-002",
      ip_cidr: "203.0.113.0/24",
      reason: "Repeated unauthorized token requests",
      expires_at: null,
      version: 1,
      created_by: "bootstrap-admin",
      created_at: "2026-12-18T11:00:00Z",
      updated_at: "2026-12-18T11:00:00Z",
    },
    {
      id: "ban-003",
      identity: "abusive-relay",
      ip_cidr: "2001:db8:abcd::/48",
      reason: "Disruptive audio injection",
      expires_at: "2027-02-01T12:00:00Z",
      version: 1,
      created_by: "bootstrap-admin",
      created_at: "2026-12-23T16:40:00Z",
      updated_at: "2026-12-23T16:40:00Z",
    },
    {
      id: "ban-004",
      identity: "expired-guest",
      reason: "Temporary cooldown (expired)",
      expires_at: "2026-12-01T00:00:00Z",
      version: 1,
      created_by: "bootstrap-admin",
      created_at: "2026-11-28T08:00:00Z",
      updated_at: "2026-11-28T08:00:00Z",
    },
  ];
}

function buildInitialAllowlist(): AdminAllowlistState {
  return {
    mode: "off",
    version: 3,
    updated_at: "2026-12-24T10:20:00Z",
    entries: [
      {
        identity: "alice",
        note: "On-call voice engineer",
        version: 1,
        created_by: "bootstrap-admin",
        created_at: "2026-12-10T09:00:00Z",
        updated_at: "2026-12-10T09:00:00Z",
      },
      {
        identity: "bob",
        note: "Release coordinator",
        version: 2,
        created_by: "bootstrap-admin",
        created_at: "2026-12-12T15:30:00Z",
        updated_at: "2026-12-21T11:10:00Z",
      },
    ],
  };
}

function buildMockAuditEntries(): AuditEntry[] {
  return [
    {
      id: "aud-012",
      timestamp: "2026-12-24T11:58:05Z",
      actor: "webhook-verifier",
      role: "system",
      action: "webhook.rejected",
      target: "livekit",
      reason: "invalid_signature",
      client_ip: "198.51.*.*",
      outcome: "denied",
      metadata: { reason: "invalid_signature", auth_header: "[REDACTED]" },
    },
    {
      id: "aud-011",
      timestamp: "2026-12-24T11:50:12Z",
      actor: "bootstrap-admin",
      role: "admin",
      action: "ban.create",
      target: "ban-003",
      reason: "Disruptive audio injection",
      client_ip: "127.0.0.1",
      outcome: "ok",
      metadata: { identity: "abusive-relay", ip_cidr_masked: "2001:db8::*/48", disconnect_active: true },
    },
    {
      id: "aud-010",
      timestamp: "2026-12-24T11:42:00Z",
      actor: "mod-carol",
      role: "moderator",
      action: "participant.mute",
      target: "mumbo-general/charlie",
      reason: "Open mic feedback",
      client_ip: "192.0.*.*",
      outcome: "ok",
      metadata: { muted: true },
    },
    {
      id: "aud-009",
      timestamp: "2026-12-24T11:30:44Z",
      actor: "bootstrap-admin",
      role: "admin",
      action: "allowlist.upsert",
      target: "bob",
      reason: "Release coordinator access",
      client_ip: "127.0.0.1",
      outcome: "ok",
      metadata: { version: 2 },
    },
    {
      id: "aud-008",
      timestamp: "2026-12-24T11:15:09Z",
      actor: "mod-carol",
      role: "moderator",
      action: "participant.kick",
      target: "mumbo-lobby/spam-bot-01",
      reason: "Flooding lobby",
      client_ip: "192.0.*.*",
      outcome: "ok",
      metadata: { room_name: "mumbo-lobby" },
    },
    {
      id: "aud-007",
      timestamp: "2026-12-24T10:55:00Z",
      actor: "bootstrap-admin",
      role: "admin",
      action: "channel.update",
      target: "general",
      reason: "Adjust max_users capacity",
      client_ip: "127.0.0.1",
      outcome: "ok",
      metadata: { max_users: 50 },
    },
    {
      id: "aud-006",
      timestamp: "2026-12-24T10:20:00Z",
      actor: "bootstrap-admin",
      role: "admin",
      action: "allowlist.mode",
      target: "allowlist",
      reason: "Reset mode to off after maintenance",
      client_ip: "127.0.0.1",
      outcome: "ok",
      metadata: { mode: "off", version: 3 },
    },
    {
      id: "aud-005",
      timestamp: "2026-12-24T09:50:18Z",
      actor: "viewer-dan",
      role: "viewer",
      action: "auth.login",
      target: "admin-session",
      client_ip: "192.0.*.*",
      outcome: "ok",
      metadata: { auth_method: "session", token: "[REDACTED]" },
    },
    {
      id: "aud-004",
      timestamp: "2026-12-24T09:30:00Z",
      actor: "bootstrap-admin",
      role: "admin",
      action: "ban.update",
      target: "ban-001",
      reason: "Extended ban duration",
      client_ip: "127.0.0.1",
      outcome: "ok",
      metadata: { version: 2 },
    },
    {
      id: "aud-003",
      timestamp: "2026-12-24T09:12:41Z",
      actor: "unknown",
      role: "none",
      action: "auth.login",
      target: "admin-session",
      reason: "invalid credentials",
      client_ip: "203.0.*.*",
      outcome: "denied",
      metadata: { bootstrap_token: "[REDACTED]" },
    },
    {
      id: "aud-002",
      timestamp: "2026-12-24T08:45:00Z",
      actor: "bootstrap-admin",
      role: "admin",
      action: "ban.create",
      target: "ban-002",
      reason: "Repeated unauthorized token requests",
      client_ip: "127.0.0.1",
      outcome: "ok",
      metadata: { ip_cidr_masked: "203.0.*.*/24" },
    },
    {
      id: "aud-001",
      timestamp: "2026-12-24T08:00:00Z",
      actor: "system",
      role: "system",
      action: "server.start",
      target: "mumbo-server",
      client_ip: "127.0.0.1",
      outcome: "ok",
      metadata: { version: "0.4.2" },
    },
  ];
}

function buildMockEvents(scenario: MockScenario): DiagnosticEvent[] {
  const base: DiagnosticEvent[] = [
    {
      id: 101,
      timestamp: "2026-12-24T11:55:00Z",
      type: "room_started",
      summary: "Room mumbo-general started",
      data: { room_name: "mumbo-general", channel_id: "general" },
    },
    {
      id: 102,
      timestamp: "2026-12-24T11:56:12Z",
      type: "participant_joined",
      summary: "alice joined mumbo-general",
      data: { identity: "alice", channel_id: "general" },
    },
    {
      id: 103,
      timestamp: "2026-12-24T11:57:05Z",
      type: "ban_created",
      summary: "Ban rule ban-003 created for abusive-relay",
      data: { ban_id: "ban-003", ip_cidr_masked: "2001:db8::*/48" },
    },
    {
      id: 104,
      timestamp: "2026-12-24T11:58:00Z",
      type: scenario === "security-warnings" ? "webhook_rejected" : "participant_muted",
      summary:
        scenario === "security-warnings"
          ? "Webhook rejected: invalid_signature"
          : "mod-carol muted charlie in mumbo-general",
      data:
        scenario === "security-warnings"
          ? { reason: "invalid_signature", authorization: "[REDACTED]" }
          : { identity: "charlie", muted: true },
    },
    {
      id: 105,
      timestamp: "2026-12-24T11:59:10Z",
      type: scenario === "degraded-livekit" ? "health_not_ready" : "mcp_tool_call",
      summary:
        scenario === "degraded-livekit"
          ? "LiveKit readiness probe returned not_ready (2004 ms)"
          : "MCP tool server_info completed",
      data:
        scenario === "degraded-livekit"
          ? { component: "livekit", latency_ms: 2004 }
          : { tool: "server_info", duration_ms: 4 },
    },
  ];
  return base;
}

export function getMockSparklines(scenario: MockScenario): DashboardSparklines {
  if (scenario === "degraded-livekit") {
    return {
      participants: [34, 36, 35, 31, 22, 16, 12, 9, 8, 7],
      rooms: [6, 6, 5, 5, 4, 3, 3, 2, 2, 2],
      events: [18, 22, 29, 44, 58, 41, 33, 24, 19, 17],
      mcpCalls: [42, 48, 53, 61, 49, 44, 38, 30, 27, 24],
      goroutines: [42, 44, 49, 58, 67, 73, 79, 82, 85, 84],
      memoryMB: [26, 27, 30, 35, 41, 46, 49, 51, 53, 52],
    };
  }

  if (scenario === "security-warnings") {
    return {
      participants: [20, 24, 29, 28, 31, 34, 36, 35, 37, 38],
      rooms: [4, 4, 5, 5, 5, 6, 6, 6, 6, 6],
      events: [28, 33, 31, 42, 46, 40, 38, 45, 51, 49],
      mcpCalls: [18, 29, 37, 45, 52, 64, 59, 68, 74, 81],
      goroutines: [39, 40, 41, 42, 40, 43, 42, 41, 42, 42],
      memoryMB: [25, 25, 26, 26, 27, 27, 28, 27, 28, 28],
    };
  }

  return {
    participants: [22, 25, 27, 29, 32, 31, 35, 36, 37, 38],
    rooms: [4, 4, 5, 5, 5, 5, 6, 6, 6, 6],
    events: [19, 21, 24, 20, 28, 32, 29, 34, 31, 36],
    mcpCalls: [38, 42, 40, 46, 51, 49, 56, 60, 58, 64],
    goroutines: [38, 40, 39, 41, 42, 41, 43, 42, 41, 42],
    memoryMB: [24, 25, 25, 26, 26, 27, 27, 28, 27, 28],
  };
}

export interface MockOpsAPIClientOptions {
  scenario?: MockScenario;
  role?: AdminRole;
  authMethod?: AdminAuthMethod;
  onUnauthorized?: () => void;
  sseEmitIntervalMs?: number;
}

interface MockMediaNodeRecord {
  id: string;
  name: string;
  region?: string;
  ws_url: string;
  api_url?: string;
  public_whip_url?: string;
  api_key: string;
  api_secret: string;
  capabilities: MediaNodeCapability[];
  enabled: boolean;
  is_default: boolean;
  priority: number;
  max_rooms: number;
  health_status: MediaNodeHealthStatus;
  health_latency_ms: number;
  last_probe_at?: string;
  created_at: string;
  updated_at: string;
}

function maskMockAPIKey(raw: string): string {
  const key = raw.trim();
  if (!key) return "";
  if (key.length < 8) return "****";
  return `****${key.slice(-4)}`;
}

function normalizeMockCapabilities(caps: ReadonlyArray<string>): MediaNodeCapability[] {
  if (caps.length === 0) {
    throw new OpsAPIError(400, "invalid_node", 'capabilities must contain at least one of "voice" or "stream"');
  }
  const set = new Set<MediaNodeCapability>();
  for (const raw of caps) {
    const c = raw.trim().toLowerCase();
    if (c !== "voice" && c !== "stream") {
      throw new OpsAPIError(400, "invalid_node", `unsupported capability "${raw}"`);
    }
    set.add(c);
  }
  const out: MediaNodeCapability[] = [];
  if (set.has("voice")) out.push("voice");
  if (set.has("stream")) out.push("stream");
  return out;
}

function buildInitialMediaNodes(): MockMediaNodeRecord[] {
  return [
    {
      id: "default",
      name: "Default Media Node",
      region: "us-east-1",
      ws_url: "wss://default.media.example.invalid",
      api_url: "https://default.media.example.invalid",
      public_whip_url: "https://whip.default.media.example.invalid/w",
      api_key: "mock_key_default_0001",
      api_secret: "mock-secret-placeholder-default",
      capabilities: ["voice", "stream"],
      enabled: true,
      is_default: true,
      priority: 100,
      max_rooms: 0,
      health_status: "healthy",
      health_latency_ms: 14,
      last_probe_at: "2026-12-24T11:50:00Z",
      created_at: "2026-12-01T00:00:00Z",
      updated_at: "2026-12-24T11:50:00Z",
    },
    {
      id: "edge-voice-eu",
      name: "EU Edge Voice",
      region: "eu-central-1",
      ws_url: "wss://eu-voice.media.example.invalid",
      api_key: "mock_key_eu_voice_0002",
      api_secret: "mock-secret-placeholder-eu",
      capabilities: ["voice"],
      enabled: true,
      is_default: false,
      priority: 80,
      max_rooms: 50,
      health_status: "healthy",
      health_latency_ms: 28,
      last_probe_at: "2026-12-24T11:49:00Z",
      created_at: "2026-12-05T08:00:00Z",
      updated_at: "2026-12-24T11:49:00Z",
    },
    {
      id: "stream-gpu-us",
      name: "US Stream GPU",
      region: "us-west-2",
      ws_url: "wss://us-stream.media.example.invalid",
      api_url: "https://us-stream.media.example.invalid",
      public_whip_url: "https://whip.us-stream.media.example.invalid/w",
      api_key: "mock_key_us_stream_0003",
      api_secret: "mock-secret-placeholder-stream",
      capabilities: ["stream"],
      enabled: true,
      is_default: false,
      priority: 90,
      max_rooms: 20,
      health_status: "degraded",
      health_latency_ms: 142,
      last_probe_at: "2026-12-24T11:48:00Z",
      created_at: "2026-12-10T10:30:00Z",
      updated_at: "2026-12-24T11:48:00Z",
    },
  ];
}

function buildInitialChannels(): Channel[] {
  return [
    {
      id: "root",
      parent_id: null,
      name: "Root",
      description: "Default server lobby",
      position: 0,
      max_users: 0,
      temporary: false,
      has_password: false,
      audio_profile: "voice",
      allow_screen_share: true,
      allow_video: true,
      room_name: "mumbo-root",
      e2ee_enabled: false,
      e2ee_mode: "none",
      created_at: "2026-12-01T00:00:00Z",
    },
    {
      id: "ch-lobby",
      parent_id: "root",
      name: "Lobby",
      description: "Open community voice hangout",
      position: 1,
      max_users: 20,
      temporary: false,
      has_password: false,
      audio_profile: "music_hifi",
      allow_screen_share: true,
      allow_video: true,
      room_name: "mumbo-ch-lobby",
      voice_node_id: "default",
      stream_node_id: "stream-gpu-us",
      e2ee_enabled: false,
      e2ee_mode: "none",
      created_at: "2026-12-01T00:05:00Z",
    },
    {
      id: "ch-ops",
      parent_id: "root",
      name: "Operations",
      description: "Incident response and engineering coordination",
      position: 2,
      max_users: 10,
      temporary: false,
      has_password: true,
      audio_profile: "voice",
      allow_screen_share: true,
      allow_video: false,
      room_name: "mumbo-ch-ops",
      e2ee_enabled: false,
      e2ee_mode: "none",
      created_at: "2026-12-01T00:10:00Z",
    },
    {
      id: "ch-ops-warroom",
      parent_id: "ch-ops",
      name: "War Room",
      description: "High-priority incident bridge (capacity capped, E2EE enabled)",
      position: 0,
      max_users: 2,
      temporary: true,
      has_password: true,
      audio_profile: "low_bandwidth",
      allow_screen_share: false,
      allow_video: false,
      room_name: "mumbo-ch-ops-warroom",
      e2ee_enabled: true,
      e2ee_mode: "sframe_shared_key",
      created_at: "2026-12-02T08:00:00Z",
    },
    {
      id: "ch-ops-standup",
      parent_id: "ch-ops",
      name: "Daily Standup",
      description: "Short morning sync room",
      position: 1,
      max_users: 8,
      room_name: "mumbo-ch-ops-standup",
      created_at: "2026-12-02T08:15:00Z",
    },
    {
      id: "ch-gaming",
      parent_id: "root",
      name: "Gaming",
      description: "Casual squad channels",
      position: 3,
      max_users: 12,
      room_name: "mumbo-ch-gaming",
      voice_node_id: "edge-voice-eu",
      created_at: "2026-12-03T10:00:00Z",
    },
    {
      id: "ch-gaming-alpha",
      parent_id: "ch-gaming",
      name: "Squad Alpha",
      description: "Competitive 5-stack room",
      position: 0,
      max_users: 5,
      room_name: "mumbo-ch-gaming-alpha",
      created_at: "2026-12-03T10:15:00Z",
    },
  ];
}

function buildInitialParticipants(): Record<string, AdminParticipantSummary[]> {
  return {
    "mumbo-root": [
      {
        identity: "alice",
        display_name: "Alice Chen",
        channel_id: "root",
        room_name: "mumbo-root",
        is_muted: false,
        is_deafened: false,
        was_muted_before_deafen: false,
        can_subscribe: true,
        can_publish: true,
        joined_at: "2026-12-24T11:42:00Z",
      },
      {
        identity: "bob",
        display_name: "Bob Rivera",
        channel_id: "root",
        room_name: "mumbo-root",
        is_muted: true,
        is_deafened: false,
        was_muted_before_deafen: false,
        can_subscribe: true,
        can_publish: true,
        joined_at: "2026-12-24T11:45:00Z",
      },
    ],
    "mumbo-ch-lobby": [
      {
        identity: "carol",
        display_name: "Carol Lin",
        channel_id: "ch-lobby",
        room_name: "mumbo-ch-lobby",
        is_muted: true,
        is_deafened: true,
        was_muted_before_deafen: false,
        can_subscribe: false,
        can_publish: true,
        joined_at: "2026-12-24T11:20:00Z",
      },
      {
        identity: "dave",
        display_name: "Dave Patel",
        channel_id: "ch-lobby",
        room_name: "mumbo-ch-lobby",
        is_muted: true,
        is_deafened: true,
        was_muted_before_deafen: true,
        can_subscribe: false,
        can_publish: true,
        joined_at: "2026-12-24T11:25:00Z",
      },
    ],
    "mumbo-ch-ops-warroom": [
      {
        identity: "oncall-1",
        display_name: "Eve Morgan",
        channel_id: "ch-ops-warroom",
        room_name: "mumbo-ch-ops-warroom",
        is_muted: false,
        is_deafened: false,
        was_muted_before_deafen: false,
        can_subscribe: true,
        can_publish: true,
        joined_at: "2026-12-24T11:10:00Z",
      },
      {
        identity: "oncall-2",
        display_name: "Frank Wu",
        channel_id: "ch-ops-warroom",
        room_name: "mumbo-ch-ops-warroom",
        is_muted: false,
        is_deafened: false,
        was_muted_before_deafen: false,
        can_subscribe: true,
        can_publish: true,
        joined_at: "2026-12-24T11:12:00Z",
      },
    ],
  };
}

const MAX_MOCK_REASON_LENGTH = 256;

function validateMockReason(reason?: string): string {
  const trimmed = (reason ?? "").trim();
  if (trimmed.length > MAX_MOCK_REASON_LENGTH) {
    throw new OpsAPIError(400, "invalid_request", "reason must be at most 256 characters");
  }
  return trimmed;
}

function buildInitialEgress(): EgressSnapshot[] {
  return [
    {
      egress_id: "eg-mock-001",
      room_name: "mumbo-ch-ops",
      status: "EGRESS_ACTIVE",
      started_at: "2026-12-24T11:40:00Z",
      updated_at: MOCK_REFERENCE_TIME,
    },
    {
      egress_id: "eg-mock-002",
      room_name: "mumbo-ch-lobby",
      status: "EGRESS_COMPLETE",
      started_at: "2026-12-24T10:00:00Z",
      ended_at: "2026-12-24T10:45:00Z",
      updated_at: "2026-12-24T10:45:00Z",
    },
  ];
}

function buildInitialIngress(): IngressSnapshot[] {
  return [
    {
      ingress_id: "in-mock-001",
      name: "Studio RTMP Feed",
      input_type: "RTMP_INPUT",
      url: "rtmp://ingest.example.invalid/live",
      room_name: "mumbo-ch-lobby",
      participant_identity: "ingress-studio",
      participant_name: "Studio Feed",
      reusable: true,
      enabled: true,
      has_stream_key: true,
      status: "ENDPOINT_INACTIVE",
    },
    {
      ingress_id: "in-mock-002",
      name: "Remote WHIP Relay",
      input_type: "WHIP_INPUT",
      url: "https://whip.example.invalid/ingest",
      room_name: "mumbo-ch-ops",
      participant_identity: "ingress-whip-ops",
      participant_name: "WHIP Relay",
      reusable: false,
      enabled: true,
      has_stream_key: false,
      status: "ENDPOINT_BUFFERING",
    },
  ];
}

function buildInitialLiveStreams(): LiveStream[] {
  return [
    {
      stream_id: "in-mock-002",
      channel_id: "ch-ops",
      room_name: "mumbo-ch-ops",
      source: "whip",
      ingress_id: "in-mock-002",
      participant_identity: "ingress-whip-ops",
      owner_identity: "alice",
      title: "Ops Briefing Feed",
      preset: "720p30",
      enable_transcoding: true,
      status: "buffering",
      has_stream_key: true,
      has_audio: true,
      has_video: true,
      started_at: "2026-12-24T11:30:00Z",
      updated_at: "2026-12-24T11:35:00Z",
    },
    {
      stream_id: "screen:bob",
      channel_id: "ch-lobby",
      room_name: "mumbo-ch-lobby",
      source: "screen_share",
      participant_identity: "bob",
      status: "live",
      track_sid: "TR_screen_bob_01",
      has_audio: true,
      has_video: true,
      started_at: "2026-12-24T11:40:00Z",
      updated_at: "2026-12-24T11:40:00Z",
    },
  ];
}

function buildInitialAgentDispatches(): AgentDispatchSnapshot[] {
  return [
    {
      id: "ad-mock-001",
      agent_name: "note-taker",
      room_name: "mumbo-ch-ops",
      metadata: "{\"lang\":\"en\"}",
      attributes: { mode: "summary", tier: "standard" },
      created_at: "2026-12-24T11:35:00Z",
    },
  ];
}

function buildInitialRoles(): RBACRole[] {
  return [
    {
      id: "owner",
      name: "Owner",
      description: "Full server ownership and administrative authority.",
      rank: 100,
      is_system: true,
      allow: ["traverse", "enter", "speak", "text_message", "screen_share", "screen_share_audio", "camera", "write_acl", "manage_messages", "create_invite"],
      deny: [],
      version: 1,
      created_at: MOCK_REFERENCE_TIME,
      updated_at: MOCK_REFERENCE_TIME,
    },
    {
      id: "admin",
      name: "Admin",
      description: "Server administration, channel ACLs, and user management.",
      rank: 80,
      is_system: true,
      allow: ["traverse", "enter", "speak", "text_message", "screen_share", "screen_share_audio", "camera", "write_acl", "manage_messages", "create_invite"],
      deny: [],
      version: 1,
      created_at: MOCK_REFERENCE_TIME,
      updated_at: MOCK_REFERENCE_TIME,
    },
    {
      id: "moderator",
      name: "Moderator",
      description: "Room moderation and full participation permissions.",
      rank: 60,
      is_system: true,
      allow: ["traverse", "enter", "speak", "text_message", "screen_share", "screen_share_audio", "camera", "manage_messages", "create_invite"],
      deny: [],
      version: 1,
      created_at: MOCK_REFERENCE_TIME,
      updated_at: MOCK_REFERENCE_TIME,
    },
    {
      id: "member",
      name: "Member",
      description: "Standard registered server member.",
      rank: 40,
      is_system: true,
      allow: ["traverse", "enter", "speak", "text_message", "create_invite"],
      deny: [],
      version: 1,
      created_at: MOCK_REFERENCE_TIME,
      updated_at: MOCK_REFERENCE_TIME,
    },
    {
      id: "guest",
      name: "Guest",
      description: "Default low-privilege guest role.",
      rank: 10,
      is_system: true,
      allow: ["traverse", "enter", "speak", "text_message"],
      deny: [],
      version: 1,
      created_at: MOCK_REFERENCE_TIME,
      updated_at: MOCK_REFERENCE_TIME,
    },
  ];
}

function buildInitialUsers(): RegisteredUser[] {
  return [
    {
      id: "usr_001",
      identity: "alice",
      display_name: "Alice Chen",
      roles: ["owner"],
      status: "active",
      version: 1,
      created_at: "2026-12-20T09:00:00Z",
      updated_at: "2026-12-20T09:00:00Z",
    },
    {
      id: "usr_002",
      identity: "bob",
      display_name: "Bob Vance",
      roles: ["moderator"],
      status: "active",
      version: 1,
      created_at: "2026-12-21T14:30:00Z",
      updated_at: "2026-12-21T14:30:00Z",
    },
    {
      id: "usr_003",
      identity: "carol",
      display_name: "Carol Danvers",
      roles: ["member"],
      status: "active",
      version: 1,
      created_at: "2026-12-22T18:15:00Z",
      updated_at: "2026-12-22T18:15:00Z",
    },
  ];
}

const ACTIVE_EGRESS_STATUSES = new Set(["EGRESS_STARTING", "EGRESS_ACTIVE", "EGRESS_ENDING"]);
const VALID_EGRESS_FILE_TYPES = new Set(["", "DEFAULT", "DEFAULT_FILETYPE", "MP4", "OGG", "MP3"]);

export class MockOpsAPIClient implements OpsAPIClient {
  #scenario: MockScenario;
  #role: AdminRole;
  #authMethod: AdminAuthMethod;
  #bearerToken: string | null = null;
  #csrfToken: string | null = null;
  #unauthorizedListener: (() => void) | null;
  #sseEmitIntervalMs: number;
  #bans: AdminBan[] = buildInitialBans();
  #nextBanSeq = 5;
  #allowlist: AdminAllowlistState = buildInitialAllowlist();
  #auditEntries: AuditEntry[] = buildMockAuditEntries();
  #nextEventId = 106;
  #mediaNodes: MockMediaNodeRecord[];
  #channels: Channel[];
  #participantsByRoom: Record<string, AdminParticipantSummary[]>;
  #egress: EgressSnapshot[];
  #ingress: IngressSnapshot[];
  #liveStreams: LiveStream[];
  #agentDispatches: AgentDispatchSnapshot[];
  #nextEgressSeq = 3;
  #nextIngressSeq = 3;
  #nextDispatchSeq = 2;
  #roles: RBACRole[] = buildInitialRoles();
  #channelRoleOverrides: Record<string, ChannelRoleOverridesResponse> = {};
  #users: RegisteredUser[] = buildInitialUsers();
  #nextUserSeq = 4;
  #attachmentItems: Array<{
    id: string;
    mime_type: string;
    size_bytes: number;
    thumb_bytes: number;
    scope: "channel" | "tree" | "direct" | "unbound";
    referenced: boolean;
  }> = [
    {
      id: "att_0123456789abcdef0123456789abcdef",
      mime_type: "image/png",
      size_bytes: 245760,
      thumb_bytes: 18432,
      scope: "channel",
      referenced: true,
    },
    {
      id: "att_fedcba9876543210fedcba9876543210",
      mime_type: "image/webp",
      size_bytes: 131072,
      thumb_bytes: 0,
      scope: "tree",
      referenced: true,
    },
    {
      id: "att_11112222333344445555666677778888",
      mime_type: "application/octet-stream",
      size_bytes: 98304,
      thumb_bytes: 0,
      scope: "direct",
      referenced: true,
    },
    {
      id: "att_aaaabbbbccccddddeeeeffff00001111",
      mime_type: "image/jpeg",
      size_bytes: 65536,
      thumb_bytes: 12288,
      scope: "unbound",
      referenced: false,
    },
  ];
  #invites: AdminInvite[] = [
    {
      id: "inv_001",
      label: "Team Onboarding",
      note: "Engineering team Q1 cohort",
      max_uses: 10,
      uses: 3,
      created_by: "bootstrap-admin",
      created_at: "2026-12-20T08:00:00Z",
      expires_at: "2027-01-31T23:59:59Z",
      updated_at: "2026-12-23T10:00:00Z",
      version: 2,
      active: true,
    },
    {
      id: "inv_002",
      label: "Revoked Guest Pass",
      max_uses: 1,
      uses: 0,
      created_by: "bootstrap-admin",
      created_at: "2026-12-18T10:00:00Z",
      expires_at: null,
      revoked_at: "2026-12-19T12:00:00Z",
      revoked_by: "bootstrap-admin",
      updated_at: "2026-12-19T12:00:00Z",
      version: 2,
      active: false,
    },
  ];
  #nextInviteSeq = 3;
  #channelACLs: Record<string, ChannelACLResponse> = {};
  #roomMetadata: Record<string, string> = {
    "mumbo-root": "{\"topic\":\"Welcome to Mumbo\"}",
    "mumbo-ch-ops": "{\"oncall\":\"team-sre\"}",
  };
  #trackSubs: Record<string, Record<string, boolean>> = {};
  #bios: Record<string, string> = {
    usr_001: "Platform owner & SRE lead",
    usr_002: "Voice moderator",
    usr_003: "Community member",
  };
  #retentionPolicy: AdminRetentionPolicyResponse = {
    message_retention_seconds: 2_592_000,
    attachment_retention_seconds: 2_592_000,
    min_retention_seconds: 3_600,
    max_retention_seconds: 31_536_000,
    message_cleanup_interval_seconds: 900,
    attachment_cleanup_interval_seconds: 900,
    source: "default",
    updated_at: MOCK_REFERENCE_TIME,
    updated_by: "system",
    last_sweep: null,
  };

  constructor(options: MockOpsAPIClientOptions = {}) {
    this.#scenario = options.scenario ?? "healthy";
    this.#role = options.role ?? "admin";
    this.#authMethod = options.authMethod ?? "session";
    this.#unauthorizedListener = options.onUnauthorized ?? null;
    this.#sseEmitIntervalMs = options.sseEmitIntervalMs ?? 3_500;
    this.#mediaNodes = buildInitialMediaNodes();
    this.#channels = buildInitialChannels();
    this.#participantsByRoom = buildInitialParticipants();
    this.#egress = buildInitialEgress();
    this.#ingress = buildInitialIngress();
    this.#liveStreams = buildInitialLiveStreams();
    this.#agentDispatches = buildInitialAgentDispatches();
  }

  get scenario(): MockScenario {
    return this.#scenario;
  }

  setScenario(scenario: MockScenario): void {
    this.#scenario = scenario;
  }

  get role(): AdminRole {
    return this.#role;
  }

  setRole(role: AdminRole): void {
    this.#role = role;
  }

  setBearerToken(token: string | null): void {
    this.#bearerToken = token && token.trim() ? token.trim() : null;
    if (this.#bearerToken) {
      this.#authMethod = "bearer";
      this.#csrfToken = null;
    } else {
      this.#authMethod = "session";
    }
  }

  setCsrfToken(token: string | null): void {
    this.#csrfToken = token && token.trim() ? token.trim() : null;
  }

  getAuthState(): AuthState {
    return {
      hasBearerToken: this.#bearerToken !== null,
      hasCsrfToken: this.#csrfToken !== null,
    };
  }

  onUnauthorized(listener: (() => void) | null): void {
    this.#unauthorizedListener = listener;
  }

  async login(token: string): Promise<AdminSessionResponse> {
    if (!token.trim()) {
      throw new OpsAPIError(400, "invalid_request", "Token is required");
    }
    if (this.#scenario === "unauthorized") {
      throw new OpsAPIError(401, "invalid_credentials", "invalid admin credentials");
    }
    this.#bearerToken = null;
    this.#authMethod = "session";
    this.#csrfToken = MOCK_CSRF_TOKEN;
    return this.#session();
  }

  async logout(): Promise<void> {
    this.#bearerToken = null;
    this.#csrfToken = null;
  }

  async getSession(): Promise<AdminSessionResponse> {
    this.#assertAuthorized();
    return this.#session();
  }

  async getOverview(): Promise<AdminOverviewResponse> {
    this.#assertAuthorized();
    return clone(buildOverview(this.#scenario));
  }

  async getConfig(): Promise<AdminConfigResponse> {
    this.#assertAuthorized();
    const cfg = clone(buildConfig(this.#scenario));
    cfg.message_retention_ttl_seconds = {
      value: this.#retentionPolicy.message_retention_seconds,
      source: this.#retentionPolicy.source,
    };
    cfg.attachment_retention_ttl_seconds = {
      value: this.#retentionPolicy.attachment_retention_seconds,
      source: this.#retentionPolicy.source,
    };
    cfg.retention_max_ttl_seconds = {
      value: this.#retentionPolicy.max_retention_seconds,
      source: "default",
    };
    cfg.message_cleanup_interval_seconds = {
      value: this.#retentionPolicy.message_cleanup_interval_seconds,
      source: "default",
    };
    cfg.attachment_cleanup_interval_seconds = {
      value: this.#retentionPolicy.attachment_cleanup_interval_seconds,
      source: "default",
    };
    return cfg;
  }

  async getReadiness(): Promise<ReadinessResponse> {
    return clone(buildReadiness(this.#scenario));
  }

  async getWebhookDiagnostics(): Promise<WebhookDiagnosticsResponse> {
    this.#assertAuthorized();
    return clone(buildWebhookDiagnostics(this.#scenario));
  }

  async getMCPDiagnostics(): Promise<MCPDiagnosticsResponse> {
    this.#assertAuthorized();
    return clone(buildMCPDiagnostics(this.#scenario));
  }

  async listAudit(query: AuditQueryParams = {}): Promise<AuditPageResponse> {
    this.#assertAuthorized();
    const limit = Math.min(200, Math.max(1, Math.floor(query.limit ?? 5)));
    const actorFilter = query.actor?.trim().toLowerCase() ?? "";
    const actionFilter = query.action?.trim().toLowerCase() ?? "";
    const targetFilter = query.target?.trim().toLowerCase() ?? "";
    const sinceMs = query.since ? Date.parse(query.since) : NaN;
    const untilMs = query.until ? Date.parse(query.until) : NaN;

    if (query.since && !Number.isFinite(sinceMs)) {
      throw new OpsAPIError(400, "invalid_since", "since must be a valid RFC3339 timestamp");
    }
    if (query.until && !Number.isFinite(untilMs)) {
      throw new OpsAPIError(400, "invalid_until", "until must be a valid RFC3339 timestamp");
    }
    if (Number.isFinite(sinceMs) && Number.isFinite(untilMs) && sinceMs > untilMs) {
      throw new OpsAPIError(400, "invalid_time_range", "since must not be after until");
    }

    const filtered = this.#auditEntries.filter((entry) => {
      if (actorFilter && !entry.actor.toLowerCase().includes(actorFilter)) return false;
      if (actionFilter && !entry.action.toLowerCase().includes(actionFilter)) return false;
      if (targetFilter && !entry.target.toLowerCase().includes(targetFilter)) return false;
      const entryMs = Date.parse(entry.timestamp);
      if (Number.isFinite(sinceMs) && entryMs < sinceMs) return false;
      if (Number.isFinite(untilMs) && entryMs > untilMs) return false;
      return true;
    });

    let startIndex = 0;
    if (query.cursor) {
      if (!/^idx:\d+$/.test(query.cursor)) {
        throw new OpsAPIError(400, "invalid_cursor", "invalid audit cursor");
      }
      startIndex = Number.parseInt(query.cursor.slice(4), 10);
    }
    const page = filtered.slice(startIndex, startIndex + limit);
    const nextIndex = startIndex + page.length;
    return {
      entries: clone(page),
      next_cursor: nextIndex < filtered.length ? `idx:${nextIndex}` : undefined,
    };
  }

  subscribeEvents(options: EventStreamCallbacks): EventStreamSubscription {
    let closed = false;
    let timer: ReturnType<typeof setInterval> | null = null;
    const typeFilter = (options.types ?? [])
      .map((item) => item.trim().toLowerCase())
      .filter(Boolean);
    const afterId =
      options.lastEventId && /^\d+$/.test(options.lastEventId)
        ? Number.parseInt(options.lastEventId, 10)
        : 0;

    const matches = (ev: DiagnosticEvent) =>
      typeFilter.length === 0 ||
      typeFilter.some((f) => ev.type.toLowerCase() === f || ev.type.toLowerCase().includes(f));

    options.onStatus?.("connecting");
    const initTimer = setTimeout(() => {
      if (closed) return;
      if (this.#scenario === "unauthorized") {
        this.#unauthorizedListener?.();
        options.onStatus?.("error", { message: "Unauthorized (401)" });
        return;
      }
      if (this.#scenario === "forbidden") {
        options.onStatus?.("error", { message: "Forbidden (403)" });
        return;
      }
      options.onStatus?.("connected");

      if ((this.#scenario === "degraded-livekit" || this.#scenario === "security-warnings") && afterId > 0) {
        options.onLag?.({ reason: "replay_gap", after_id: afterId });
      }

      for (const ev of buildMockEvents(this.#scenario)) {
        if (ev.id > afterId && matches(ev)) {
          options.onEvent(clone(ev));
        }
      }

      if (this.#sseEmitIntervalMs > 0) {
        timer = setInterval(() => {
          if (closed) return;
          const id = this.#nextEventId++;
          const sampleTypes = ["participant_joined", "participant_left", "mcp_tool_call"];
          const chosen = sampleTypes[id % sampleTypes.length];
          const ev: DiagnosticEvent = {
            id,
            timestamp: new Date().toISOString(),
            type: chosen,
            summary:
              chosen === "mcp_tool_call"
                ? "MCP tool list_channels completed"
                : chosen === "participant_joined"
                  ? `guest-${id} joined mumbo-root`
                  : `guest-${id - 1} left mumbo-root`,
            data: { simulated: true, seq: id },
          };
          if (matches(ev)) options.onEvent(ev);
        }, this.#sseEmitIntervalMs);
      }
    }, 10);

    return {
      close() {
        closed = true;
        clearTimeout(initTimer);
        if (timer) clearInterval(timer);
        options.onStatus?.("stopped");
      },
    };
  }

  async listBans(options: { includeExpired?: boolean } = {}): Promise<AdminBanListResponse> {
    this.#assertAuthorized();
    const list = this.#bans
      .filter((ban) => options.includeExpired || !isBanExpired(ban.expires_at, MOCK_REFERENCE_MS))
      .map((ban) => this.#redactBan(ban));
    return { bans: clone(list) };
  }

  async getBan(id: string): Promise<AdminBan> {
    this.#assertAuthorized();
    const found = this.#bans.find((b) => b.id === id);
    if (!found) throw new OpsAPIError(404, "not_found", "ban not found");
    return clone(this.#redactBan(found));
  }

  async createBan(req: AdminCreateBanRequest): Promise<AdminBan> {
    this.#assertAuthorized();
    const hasIP = Boolean(req.ip_cidr?.trim());
    this.#requireRole(hasIP ? "admin" : "moderator");

    const identity = req.identity?.trim() ?? "";
    let ipCIDR = "";
    if (hasIP) {
      const checked = validateIPCIDR(req.ip_cidr!);
      if (!checked.valid || !checked.canonical) {
        throw new OpsAPIError(400, "invalid_ip_cidr", checked.error ?? "invalid ip_cidr");
      }
      ipCIDR = checked.canonical;
    }
    if (!identity && !ipCIDR) {
      throw new OpsAPIError(400, "invalid_request", "identity or ip_cidr is required");
    }

    const now = new Date().toISOString();
    const ban: AdminBan = {
      id: `ban-${String(this.#nextBanSeq++).padStart(3, "0")}`,
      identity: identity || undefined,
      ip_cidr: ipCIDR || undefined,
      reason: (req.reason ?? "").trim() || "No reason provided",
      expires_at: req.expires_at ?? null,
      version: 1,
      created_by: this.#session().subject,
      created_at: now,
      updated_at: now,
      disconnected_count: req.disconnect_active ? 1 : undefined,
    };
    this.#bans = [ban, ...this.#bans];
    this.#appendAudit("ban.create", ban.id, ban.reason, {
      identity: ban.identity,
      ip_cidr_masked: ban.ip_cidr ? maskIPCIDR(ban.ip_cidr) : undefined,
    });
    return clone(this.#redactBan(ban));
  }

  async updateBan(
    id: string,
    req: AdminUpdateBanRequest,
    expectedVersion?: number,
  ): Promise<AdminBan> {
    this.#assertAuthorized();
    const idx = this.#bans.findIndex((b) => b.id === id);
    if (idx === -1) throw new OpsAPIError(404, "not_found", "ban not found");
    const existing = this.#bans[idx];

    const touchesIP = Boolean(existing.ip_cidr) || req.ip_cidr !== undefined;
    this.#requireRole(touchesIP ? "admin" : "moderator");

    const checkVer = expectedVersion ?? req.version;
    if (checkVer !== undefined && checkVer > 0 && checkVer !== existing.version) {
      throw new OpsAPIError(
        409,
        "version_conflict",
        `ban version mismatch: expected ${checkVer}, current ${existing.version}`,
      );
    }

    let nextIP = existing.ip_cidr;
    if (req.ip_cidr !== undefined) {
      const trimmed = req.ip_cidr.trim();
      if (!trimmed) {
        nextIP = undefined;
      } else {
        const checked = validateIPCIDR(trimmed);
        if (!checked.valid || !checked.canonical) {
          throw new OpsAPIError(400, "invalid_ip_cidr", checked.error ?? "invalid ip_cidr");
        }
        nextIP = checked.canonical;
      }
    }
    const nextIdentity = req.identity !== undefined ? req.identity.trim() || undefined : existing.identity;
    if (!nextIdentity && !nextIP) {
      throw new OpsAPIError(400, "invalid_request", "identity or ip_cidr is required");
    }

    const updated: AdminBan = {
      ...existing,
      identity: nextIdentity,
      ip_cidr: nextIP,
      reason: req.reason !== undefined ? req.reason.trim() : existing.reason,
      expires_at: req.expires_at !== undefined ? req.expires_at : existing.expires_at,
      version: existing.version + 1,
      updated_at: new Date().toISOString(),
    };
    this.#bans[idx] = updated;
    this.#appendAudit("ban.update", updated.id, updated.reason, { version: updated.version });
    return clone(this.#redactBan(updated));
  }

  async deleteBan(id: string, expectedVersion?: number): Promise<void> {
    this.#assertAuthorized();
    const idx = this.#bans.findIndex((b) => b.id === id);
    if (idx === -1) throw new OpsAPIError(404, "not_found", "ban not found");
    const existing = this.#bans[idx];
    this.#requireRole(existing.ip_cidr ? "admin" : "moderator");

    if (expectedVersion !== undefined && expectedVersion > 0 && expectedVersion !== existing.version) {
      throw new OpsAPIError(
        409,
        "version_conflict",
        `ban version mismatch: expected ${expectedVersion}, current ${existing.version}`,
      );
    }
    this.#bans.splice(idx, 1);
    this.#appendAudit("ban.delete", id, existing.reason, { version: existing.version });
  }

  async getAllowlist(): Promise<AdminAllowlistState> {
    this.#assertAuthorized();
    return clone(this.#allowlist);
  }

  async setAllowlistMode(
    req: AdminSetAllowlistModeRequest,
    expectedVersion?: number,
  ): Promise<AdminAllowlistState> {
    this.#assertAuthorized();
    this.#requireRole("admin");
    const checkVer = expectedVersion ?? req.version;
    if (checkVer !== undefined && checkVer > 0 && checkVer !== this.#allowlist.version) {
      throw new OpsAPIError(
        409,
        "version_conflict",
        `allowlist version mismatch: expected ${checkVer}, current ${this.#allowlist.version}`,
      );
    }
    this.#allowlist = {
      ...this.#allowlist,
      mode: req.mode,
      version: this.#allowlist.version + 1,
      updated_at: new Date().toISOString(),
    };
    this.#appendAudit("allowlist.mode", "allowlist", `mode set to ${req.mode}`, {
      mode: req.mode,
      version: this.#allowlist.version,
    });
    return clone(this.#allowlist);
  }

  async upsertAllowlistEntry(
    identity: string,
    req: AdminUpsertAllowlistEntryRequest,
    expectedVersion?: number,
  ): Promise<AdminAllowlistEntryResponse> {
    this.#assertAuthorized();
    this.#requireRole("admin");
    const trimmed = identity.trim();
    if (!trimmed) {
      throw new OpsAPIError(400, "invalid_request", "identity is required");
    }
    const idx = this.#allowlist.entries.findIndex(
      (e) => e.identity.toLowerCase() === trimmed.toLowerCase(),
    );
    const now = new Date().toISOString();
    let entry: AdminAllowlistEntry;
    if (idx === -1) {
      entry = {
        identity: trimmed,
        note: req.note?.trim() || undefined,
        version: 1,
        created_by: this.#session().subject,
        created_at: now,
        updated_at: now,
      };
      this.#allowlist.entries.push(entry);
    } else {
      const existing = this.#allowlist.entries[idx];
      const checkVer = expectedVersion ?? req.version;
      if (checkVer !== undefined && checkVer > 0 && checkVer !== existing.version) {
        throw new OpsAPIError(
          409,
          "version_conflict",
          `allowlist entry version mismatch: expected ${checkVer}, current ${existing.version}`,
        );
      }
      entry = {
        ...existing,
        note: req.note !== undefined ? req.note.trim() || undefined : existing.note,
        version: existing.version + 1,
        updated_at: now,
      };
      this.#allowlist.entries[idx] = entry;
    }
    this.#allowlist.version += 1;
    this.#allowlist.updated_at = now;
    this.#appendAudit("allowlist.upsert", entry.identity, entry.note ?? "", {
      version: entry.version,
    });
    return clone({ ...entry, allowlist_version: this.#allowlist.version });
  }

  async deleteAllowlistEntry(identity: string, expectedVersion?: number): Promise<void> {
    this.#assertAuthorized();
    this.#requireRole("admin");
    const idx = this.#allowlist.entries.findIndex(
      (e) => e.identity.toLowerCase() === identity.trim().toLowerCase(),
    );
    if (idx === -1) throw new OpsAPIError(404, "not_found", "allowlist entry not found");
    const existing = this.#allowlist.entries[idx];
    if (expectedVersion !== undefined && expectedVersion > 0 && expectedVersion !== existing.version) {
      throw new OpsAPIError(
        409,
        "version_conflict",
        `allowlist entry version mismatch: expected ${expectedVersion}, current ${existing.version}`,
      );
    }
    this.#allowlist.entries.splice(idx, 1);
    this.#allowlist.version += 1;
    this.#allowlist.updated_at = new Date().toISOString();
    this.#appendAudit("allowlist.delete", existing.identity, "removed from allowlist", {
      version: existing.version,
    });
  }

  #redactBan(ban: AdminBan): AdminBan {
    if (!ban.ip_cidr || hasRole(this.#role, "admin")) {
      return ban;
    }
    return {
      ...ban,
      ip_cidr: maskIPCIDR(ban.ip_cidr),
    };
  }

  #requireRole(required: AdminRole): void {
    if (!hasRole(this.#role, required)) {
      throw new OpsAPIError(403, "forbidden", `requires ${required} role`);
    }
  }

  #appendAudit(action: string, target: string, reason: string, metadata?: Record<string, unknown>): void {
    const nextNum = this.#auditEntries.length + 1;
    this.#auditEntries.unshift({
      id: `aud-${String(nextNum).padStart(3, "0")}`,
      timestamp: new Date().toISOString(),
      actor: this.#session().subject,
      role: this.#role,
      action,
      target,
      reason: reason || undefined,
      client_ip: "127.0.0.1",
      outcome: "ok",
      metadata,
    });
  }

  async listChannels(): Promise<ChannelListResponse> {
    return clone({ channels: this.#channels });
  }

  async updateChannel(channelId: string, req: UpdateChannelRequest): Promise<Channel> {
    this.#assertAuthorized();
    this.#assertRole("moderator");

    const id = channelId.trim();
    const index = this.#channels.findIndex((c) => c.id === id);
    if (index === -1) {
      throw new OpsAPIError(404, "channel_not_found", `channel "${id}" not found`);
    }

    const current = this.#channels[index];
    const next: Channel = { ...current };

    if (req.name !== undefined) {
      const trimmedName = req.name.trim();
      if (!trimmedName || trimmedName.length > 64) {
        throw new OpsAPIError(400, "invalid_channel", "channel name must be 1-64 characters");
      }
      if (current.id === "root" && trimmedName !== current.name) {
        throw new OpsAPIError(400, "root_channel_protected", "root channel cannot be renamed");
      }
      next.name = trimmedName;
    }

    if (req.parent_id !== undefined) {
      const nextParent = req.parent_id.trim();
      if (!nextParent) {
        throw new OpsAPIError(400, "invalid_channel", "parent_id cannot be empty");
      }
      if (current.id === "root") {
        throw new OpsAPIError(400, "root_channel_protected", "root channel cannot be reparented");
      }
      if (nextParent === current.id) {
        throw new OpsAPIError(400, "channel_cycle", "channel cannot be its own parent");
      }
      const parentExists = this.#channels.some((c) => c.id === nextParent);
      if (!parentExists) {
        throw new OpsAPIError(404, "parent_not_found", `parent channel "${nextParent}" not found`);
      }
      if (this.#isDescendant(nextParent, current.id)) {
        throw new OpsAPIError(400, "channel_cycle", "cannot move channel beneath one of its descendants");
      }
      next.parent_id = nextParent;
    }

    if (req.description !== undefined) {
      if (req.description.length > 512) {
        throw new OpsAPIError(400, "invalid_channel", "description must be at most 512 characters");
      }
      next.description = req.description;
    }

    if (req.position !== undefined) {
      if (!Number.isInteger(req.position) || req.position < 0) {
        throw new OpsAPIError(400, "invalid_channel", "position must be a non-negative integer");
      }
      next.position = req.position;
    }

    if (req.max_users !== undefined) {
      if (!Number.isInteger(req.max_users) || req.max_users < 0) {
        throw new OpsAPIError(400, "invalid_channel", "max_users must be a non-negative integer");
      }
      next.max_users = req.max_users;
    }

    if (req.temporary !== undefined) {
      if (current.id === "root" && req.temporary) {
        throw new OpsAPIError(400, "root_channel_protected", "root channel cannot be temporary");
      }
      next.temporary = req.temporary;
    }

    if (req.clear_password && req.password) {
      throw new OpsAPIError(400, "invalid_channel", "password and clear_password cannot both be set");
    }
    if (req.clear_password) {
      next.has_password = false;
    } else if (req.password !== undefined) {
      next.has_password = req.password.trim().length > 0;
    }

    if (req.audio_profile !== undefined) {
      next.audio_profile = req.audio_profile;
    }

    if (req.e2ee_enabled !== undefined) {
      next.e2ee_enabled = req.e2ee_enabled;
      next.e2ee_mode = req.e2ee_enabled ? (current.e2ee_mode && current.e2ee_mode !== "none" ? current.e2ee_mode : "sframe_shared_key") : "none";
    }

    if (req.allow_screen_share !== undefined) {
      next.allow_screen_share = req.allow_screen_share;
    }

    if (req.allow_video !== undefined) {
      next.allow_video = req.allow_video;
    }

    if (req.voice_node_id !== undefined || req.stream_node_id !== undefined) {
      this.#assertRole("admin");
      const nextVoice =
        req.voice_node_id !== undefined ? (req.voice_node_id ?? "").trim() : (next.voice_node_id ?? "").trim();
      const nextStream =
        req.stream_node_id !== undefined ? (req.stream_node_id ?? "").trim() : (next.stream_node_id ?? "").trim();

      if (nextVoice) {
        const vn = this.#mediaNodes.find((n) => n.id === nextVoice);
        if (!vn) {
          throw new OpsAPIError(404, "node_not_found", `media node "${nextVoice}" not found`);
        }
        if (!vn.enabled) {
          throw new OpsAPIError(409, "node_disabled", `media node "${nextVoice}" is disabled`);
        }
        if (!vn.capabilities.includes("voice")) {
          throw new OpsAPIError(400, "node_capability_mismatch", `media node "${nextVoice}" lacks "voice" capability`);
        }
      }
      if (nextStream) {
        const sn = this.#mediaNodes.find((n) => n.id === nextStream);
        if (!sn) {
          throw new OpsAPIError(404, "node_not_found", `media node "${nextStream}" not found`);
        }
        if (!sn.enabled) {
          throw new OpsAPIError(409, "node_disabled", `media node "${nextStream}" is disabled`);
        }
        if (!sn.capabilities.includes("stream")) {
          throw new OpsAPIError(400, "node_capability_mismatch", `media node "${nextStream}" lacks "stream" capability`);
        }
      }

      if (req.voice_node_id !== undefined) {
        next.voice_node_id = nextVoice || undefined;
      }
      if (req.stream_node_id !== undefined) {
        next.stream_node_id = nextStream || undefined;
      }
    }

    const duplicate = this.#channels.some(
      (c) =>
        c.id !== next.id &&
        c.parent_id === next.parent_id &&
        c.name.toLowerCase() === next.name.toLowerCase(),
    );
    if (duplicate) {
      throw new OpsAPIError(
        409,
        "duplicate_channel_name",
        `sibling channel named "${next.name}" already exists`,
      );
    }

    this.#channels[index] = next;
    return clone(next);
  }

  #countNodeBindings(nodeId: string): { voice: number; stream: number } {
    let voice = 0;
    let stream = 0;
    for (const ch of this.#channels) {
      if ((ch.voice_node_id ?? "").trim() === nodeId) voice += 1;
      if ((ch.stream_node_id ?? "").trim() === nodeId) stream += 1;
    }
    return { voice, stream };
  }

  #redactMediaNode(rec: MockMediaNodeRecord): MediaNode {
    const counts = this.#countNodeBindings(rec.id);
    const out: MediaNode = {
      id: rec.id,
      name: rec.name,
      ws_url: rec.ws_url,
      has_api_key: rec.api_key.trim().length > 0,
      has_api_secret: rec.api_secret.trim().length > 0,
      capabilities: [...rec.capabilities],
      enabled: rec.enabled,
      is_default: rec.is_default,
      priority: rec.priority,
      max_rooms: rec.max_rooms,
      health_status: rec.health_status,
      health_latency_ms: rec.health_latency_ms,
      voice_channel_count: counts.voice,
      stream_channel_count: counts.stream,
      created_at: rec.created_at,
      updated_at: rec.updated_at,
    };
    if (rec.region) out.region = rec.region;
    if (rec.api_url) out.api_url = rec.api_url;
    if (rec.public_whip_url) out.public_whip_url = rec.public_whip_url;
    if (rec.api_key.trim()) out.api_key_hint = maskMockAPIKey(rec.api_key);
    if (rec.last_probe_at) out.last_probe_at = rec.last_probe_at;
    return clone(out);
  }

  async listMediaNodes(): Promise<MediaNodeListResponse> {
    this.#assertAuthorized();
    return { items: this.#mediaNodes.map((n) => this.#redactMediaNode(n)) };
  }

  async getMediaNode(id: string): Promise<MediaNode> {
    this.#assertAuthorized();
    const rec = this.#mediaNodes.find((n) => n.id === id.trim());
    if (!rec) {
      throw new OpsAPIError(404, "node_not_found", `media node "${id}" not found`);
    }
    return this.#redactMediaNode(rec);
  }

  async createMediaNode(req: CreateMediaNodeRequest): Promise<MediaNode> {
    this.#assertAuthorized();
    this.#assertRole("admin");

    const id = req.id.trim();
    if (!NODE_ID_PATTERN.test(id)) {
      throw new OpsAPIError(400, "invalid_node", "id must match ^[a-z0-9][a-z0-9_-]{0,62}$");
    }
    if (this.#mediaNodes.some((n) => n.id === id)) {
      throw new OpsAPIError(409, "node_already_exists", `media node "${id}" already exists`);
    }
    const name = req.name.trim();
    if (!name || name.length > 128) {
      throw new OpsAPIError(400, "invalid_node", "name must be 1-128 characters");
    }
    if (!validateNodeWSUrl(req.ws_url)) {
      throw new OpsAPIError(400, "invalid_node", "ws_url must use ws or wss scheme without userinfo");
    }
    if (req.api_url && !validateNodeHttpUrl(req.api_url)) {
      throw new OpsAPIError(400, "invalid_node", "api_url must use http or https scheme without userinfo");
    }
    if (req.public_whip_url && !validateNodeHttpUrl(req.public_whip_url)) {
      throw new OpsAPIError(400, "invalid_node", "public_whip_url must use http or https scheme without userinfo");
    }
    const apiKey = req.api_key.trim();
    if (!apiKey) {
      throw new OpsAPIError(400, "invalid_node", "api_key is required");
    }
    if (this.#mediaNodes.some((n) => n.api_key === apiKey)) {
      throw new OpsAPIError(409, "duplicate_api_key", "api_key is already assigned to another media node");
    }
    if (!req.api_secret.trim()) {
      throw new OpsAPIError(400, "invalid_node", "api_secret is required");
    }
    const capabilities = normalizeMockCapabilities(req.capabilities);
    const now = new Date().toISOString();
    const record: MockMediaNodeRecord = {
      id,
      name,
      region: req.region?.trim() || undefined,
      ws_url: req.ws_url.trim().replace(/\/+$/, ""),
      api_url: req.api_url?.trim().replace(/\/+$/, "") || undefined,
      public_whip_url: req.public_whip_url?.trim().replace(/\/+$/, "") || undefined,
      api_key: apiKey,
      api_secret: req.api_secret,
      capabilities,
      enabled: req.enabled ?? true,
      is_default: false,
      priority: req.priority ?? 0,
      max_rooms: Math.max(0, req.max_rooms ?? 0),
      health_status: "unknown",
      health_latency_ms: 0,
      created_at: now,
      updated_at: now,
    };
    this.#mediaNodes.push(record);
    this.#appendAudit("node_created", id, "success", {
      node_id: id,
      region: record.region,
      capabilities: [...record.capabilities],
      enabled: record.enabled,
    });
    return this.#redactMediaNode(record);
  }

  async updateMediaNode(
    id: string,
    req: UpdateMediaNodeRequest,
    opts: { force?: boolean } = {},
  ): Promise<MediaNode> {
    this.#assertAuthorized();
    this.#assertRole("admin");

    const trimmedId = id.trim();
    const idx = this.#mediaNodes.findIndex((n) => n.id === trimmedId);
    if (idx === -1) {
      throw new OpsAPIError(404, "node_not_found", `media node "${trimmedId}" not found`);
    }
    const current = this.#mediaNodes[idx];
    const next: MockMediaNodeRecord = { ...current, capabilities: [...current.capabilities] };
    const changedFields: string[] = [];
    let secretRotated = false;

    if (req.name !== undefined) {
      const name = req.name.trim();
      if (!name || name.length > 128) {
        throw new OpsAPIError(400, "invalid_node", "name must be 1-128 characters");
      }
      next.name = name;
      changedFields.push("name");
    }
    if (req.region !== undefined) {
      next.region = req.region.trim() || undefined;
      changedFields.push("region");
    }
    if (req.ws_url !== undefined) {
      if (!validateNodeWSUrl(req.ws_url)) {
        throw new OpsAPIError(400, "invalid_node", "ws_url must use ws or wss scheme without userinfo");
      }
      next.ws_url = req.ws_url.trim().replace(/\/+$/, "");
      changedFields.push("ws_url");
    }
    if (req.api_url !== undefined) {
      if (req.api_url.trim() && !validateNodeHttpUrl(req.api_url)) {
        throw new OpsAPIError(400, "invalid_node", "api_url must use http or https scheme without userinfo");
      }
      next.api_url = req.api_url.trim().replace(/\/+$/, "") || undefined;
      changedFields.push("api_url");
    }
    if (req.public_whip_url !== undefined) {
      if (req.public_whip_url.trim() && !validateNodeHttpUrl(req.public_whip_url)) {
        throw new OpsAPIError(400, "invalid_node", "public_whip_url must use http or https scheme without userinfo");
      }
      next.public_whip_url = req.public_whip_url.trim().replace(/\/+$/, "") || undefined;
      changedFields.push("public_whip_url");
    }
    if (req.api_key !== undefined && req.api_key.trim() !== "") {
      const key = req.api_key.trim();
      if (this.#mediaNodes.some((n) => n.id !== current.id && n.api_key === key)) {
        throw new OpsAPIError(409, "duplicate_api_key", "api_key is already assigned to another media node");
      }
      next.api_key = key;
      changedFields.push("api_key");
    }
    if (req.api_secret !== undefined && req.api_secret.length > 0) {
      next.api_secret = req.api_secret;
      changedFields.push("api_secret");
      secretRotated = true;
    }

    const counts = this.#countNodeBindings(current.id);
    if (req.capabilities !== undefined) {
      const nextCaps = normalizeMockCapabilities(req.capabilities);
      if (!opts.force) {
        if ((counts.voice > 0 && !nextCaps.includes("voice")) || (counts.stream > 0 && !nextCaps.includes("stream"))) {
          throw new OpsAPIError(
            409,
            "node_in_use",
            "cannot remove required capability while channels are still bound to this node",
          );
        }
      }
      next.capabilities = nextCaps;
      changedFields.push("capabilities");
    }
    if (req.enabled !== undefined) {
      if (current.is_default && !req.enabled) {
        throw new OpsAPIError(400, "default_node_protected", "default media node is protected");
      }
      if (!opts.force && !req.enabled && (counts.voice > 0 || counts.stream > 0)) {
        throw new OpsAPIError(
          409,
          "node_in_use",
          "cannot disable media node while channels are still bound to it",
        );
      }
      next.enabled = req.enabled;
      changedFields.push("enabled");
    }
    if (req.priority !== undefined) {
      next.priority = req.priority;
      changedFields.push("priority");
    }
    if (req.max_rooms !== undefined) {
      if (!Number.isInteger(req.max_rooms) || req.max_rooms < 0) {
        throw new OpsAPIError(400, "invalid_node", "max_rooms must be a non-negative integer");
      }
      next.max_rooms = req.max_rooms;
      changedFields.push("max_rooms");
    }

    next.updated_at = new Date().toISOString();
    this.#mediaNodes[idx] = next;
    this.#appendAudit("node_updated", next.id, "success", {
      node_id: next.id,
      changed_fields: changedFields,
      secret_rotated: secretRotated,
    });
    return this.#redactMediaNode(next);
  }

  async deleteMediaNode(
    id: string,
    opts: DeleteMediaNodeOptions = {},
  ): Promise<DeleteMediaNodeResponse> {
    this.#assertAuthorized();
    this.#assertRole("admin");

    const trimmedId = id.trim();
    const idx = this.#mediaNodes.findIndex((n) => n.id === trimmedId);
    if (idx === -1) {
      throw new OpsAPIError(404, "node_not_found", `media node "${trimmedId}" not found`);
    }
    const target = this.#mediaNodes[idx];
    if (target.is_default) {
      throw new OpsAPIError(400, "default_node_protected", "default media node is protected");
    }

    const reassignTo = opts.reassign_to?.trim() || "";
    const force = Boolean(opts.force);
    let validatedTarget: MockMediaNodeRecord | null = null;
    if (reassignTo) {
      if (reassignTo === trimmedId) {
        throw new OpsAPIError(400, "invalid_request", "reassign_to must differ from the deleted node");
      }
      const cand = this.#mediaNodes.find((n) => n.id === reassignTo);
      if (!cand) {
        throw new OpsAPIError(404, "node_not_found", `media node "${reassignTo}" not found`);
      }
      if (!cand.enabled) {
        throw new OpsAPIError(409, "node_disabled", "reassign_to media node is disabled");
      }
      validatedTarget = cand;
    }

    const counts = this.#countNodeBindings(trimmedId);
    let reassignedChannels = 0;
    let effectiveTarget = "";

    if (counts.voice > 0 || counts.stream > 0) {
      if (validatedTarget) {
        if (counts.voice > 0 && !validatedTarget.capabilities.includes("voice")) {
          throw new OpsAPIError(400, "node_capability_mismatch", 'reassign_to node lacks required "voice" capability');
        }
        if (counts.stream > 0 && !validatedTarget.capabilities.includes("stream")) {
          throw new OpsAPIError(400, "node_capability_mismatch", 'reassign_to node lacks required "stream" capability');
        }
        for (const ch of this.#channels) {
          let touched = false;
          if ((ch.voice_node_id ?? "").trim() === trimmedId) {
            ch.voice_node_id = validatedTarget.id;
            touched = true;
          }
          if ((ch.stream_node_id ?? "").trim() === trimmedId) {
            ch.stream_node_id = validatedTarget.id;
            touched = true;
          }
          if (touched) reassignedChannels += 1;
        }
        effectiveTarget = validatedTarget.id;
      } else if (force) {
        for (const ch of this.#channels) {
          let touched = false;
          if ((ch.voice_node_id ?? "").trim() === trimmedId) {
            ch.voice_node_id = undefined;
            touched = true;
          }
          if ((ch.stream_node_id ?? "").trim() === trimmedId) {
            ch.stream_node_id = undefined;
            touched = true;
          }
          if (touched) reassignedChannels += 1;
        }
        effectiveTarget = this.#mediaNodes.find((n) => n.is_default)?.id ?? "default";
      } else {
        throw new OpsAPIError(
          409,
          "node_in_use",
          "media node is still referenced by one or more channels; supply reassign_to or force=true",
        );
      }
    }

    this.#mediaNodes.splice(idx, 1);
    this.#appendAudit("node_deleted", trimmedId, "success", {
      node_id: trimmedId,
      reassigned_channels: reassignedChannels,
      force,
      ...(effectiveTarget ? { reassigned_to: effectiveTarget } : {}),
    });

    const resp: DeleteMediaNodeResponse = {
      deleted: true,
      node_id: trimmedId,
      reassigned_channels: reassignedChannels,
    };
    if (effectiveTarget) resp.reassigned_to = effectiveTarget;
    return resp;
  }

  async probeMediaNode(id: string): Promise<MediaNodeProbeResponse> {
    this.#assertAuthorized();
    this.#assertRole("admin");

    const trimmedId = id.trim();
    const rec = this.#mediaNodes.find((n) => n.id === trimmedId);
    if (!rec) {
      throw new OpsAPIError(404, "node_not_found", `media node "${trimmedId}" not found`);
    }

    const probedAt = new Date().toISOString();
    let status: MediaNodeHealthStatus = "healthy";
    let latencyMs = 18;
    let roomCount = 2;
    let errorMessage: string | undefined;

    if (this.#scenario === "degraded-livekit" && rec.is_default) {
      status = "unhealthy";
      latencyMs = 5000;
      roomCount = 0;
      errorMessage = "mock probe timeout after 5000ms";
    } else if (rec.id.includes("stream")) {
      status = "degraded";
      latencyMs = 136;
      roomCount = 1;
    } else if (rec.id.includes("eu")) {
      status = "healthy";
      latencyMs = 29;
      roomCount = 1;
    }

    rec.health_status = status;
    rec.health_latency_ms = latencyMs;
    rec.last_probe_at = probedAt;
    rec.updated_at = probedAt;

    this.#appendAudit("node_probed", trimmedId, "success", {
      node_id: trimmedId,
      status,
      latency_ms: latencyMs,
      room_count: roomCount,
    });

    const res: MediaNodeProbeResponse = {
      node_id: trimmedId,
      status,
      latency_ms: latencyMs,
      room_count: roomCount,
      probed_at: probedAt,
    };
    if (errorMessage) res.error_message = errorMessage;
    return res;
  }

  async listRooms(): Promise<AdminRoomsResponse> {
    this.#assertAuthorized();
    const rooms: AdminRoomSummary[] = this.#channels.map((ch) => {
      const participants = this.#participantsByRoom[ch.room_name] ?? [];
      const active = participants.length > 0;
      const earliestJoin = active
        ? participants.map((p) => p.joined_at).sort()[0]
        : undefined;
      return {
        room_name: ch.room_name,
        channel_id: ch.id,
        channel_name: ch.name,
        num_participants: participants.length,
        max_participants: ch.max_users,
        active,
        started_at: earliestJoin,
      };
    });

    rooms.sort((a, b) => a.room_name.localeCompare(b.room_name));
    const freshness = this.#mockFreshness();
    return clone({
      rooms,
      active_count: rooms.filter((r) => r.active).length,
      total_users: rooms.reduce((sum, r) => sum + r.num_participants, 0),
      ...freshness,
    });
  }

  async listRoomParticipants(roomName: string): Promise<AdminRoomParticipantsResponse> {
    this.#assertAuthorized();
    const room = roomName.trim();
    if (!room) {
      throw new OpsAPIError(400, "invalid_room_name", "room name is required");
    }
    const ch = this.#channels.find((c) => c.room_name === room);
    const participants = [...(this.#participantsByRoom[room] ?? [])].sort((a, b) => {
      const nameCmp = a.display_name.toLowerCase().localeCompare(b.display_name.toLowerCase());
      return nameCmp !== 0 ? nameCmp : a.identity.localeCompare(b.identity);
    });
    const freshness = this.#mockFreshness();
    return clone({
      room_name: room,
      channel_id: ch?.id,
      participants,
      ...freshness,
    });
  }

  async kickParticipant(
    roomName: string,
    identity: string,
    req: AdminKickRequest = {},
  ): Promise<AdminModerationResponse> {
    this.#assertAuthorized();
    this.#assertRole("moderator");
    const reason = validateMockReason(req.reason);
    const list = this.#participantsByRoom[roomName] ?? [];
    const idx = list.findIndex((p) => p.identity === identity);
    if (idx === -1) {
      throw new OpsAPIError(
        404,
        "participant_not_found",
        `participant "${identity}" not found in "${roomName}"`,
      );
    }
    list.splice(idx, 1);
    return clone({
      room_name: roomName,
      identity,
      action: "kick",
      reason: reason || undefined,
      ok: true,
    });
  }

  async muteParticipant(
    roomName: string,
    identity: string,
    req: AdminMuteRequest,
  ): Promise<AdminModerationResponse> {
    this.#assertAuthorized();
    this.#assertRole("moderator");
    const reason = validateMockReason(req.reason);
    const participant = this.#findParticipantOrThrow(roomName, identity);

    if (participant.is_deafened && !req.muted) {
      throw new OpsAPIError(
        409,
        "participant_deafened",
        "cannot unmute a deafened participant; undeafen first",
      );
    }

    if (participant.is_deafened) {
      participant.is_muted = true;
      participant.was_muted_before_deafen = true;
    } else {
      participant.is_muted = req.muted;
    }

    return clone({
      room_name: roomName,
      identity,
      action: "mute",
      reason: reason || undefined,
      ok: true,
      muted: participant.is_muted,
      deafened: participant.is_deafened,
      was_muted_before_deafen: participant.was_muted_before_deafen,
      muted_track_sids: [`TR_audio_${identity}`],
    });
  }

  async deafenParticipant(
    roomName: string,
    identity: string,
    req: AdminDeafenRequest,
  ): Promise<AdminModerationResponse> {
    this.#assertAuthorized();
    this.#assertRole("moderator");
    const reason = validateMockReason(req.reason);
    const participant = this.#findParticipantOrThrow(roomName, identity);

    if (req.deafened) {
      const wasMuted = participant.is_deafened
        ? participant.was_muted_before_deafen
        : participant.is_muted;
      participant.is_deafened = true;
      participant.is_muted = true;
      participant.was_muted_before_deafen = wasMuted;
      participant.can_subscribe = false;
    } else {
      const restoredMuted = participant.is_deafened
        ? participant.was_muted_before_deafen
        : participant.is_muted;
      participant.is_deafened = false;
      participant.is_muted = restoredMuted;
      participant.was_muted_before_deafen = false;
      participant.can_subscribe = true;
    }

    return clone({
      room_name: roomName,
      identity,
      action: "deafen",
      reason: reason || undefined,
      ok: true,
      muted: participant.is_muted,
      deafened: participant.is_deafened,
      was_muted_before_deafen: participant.was_muted_before_deafen,
      can_subscribe: participant.can_subscribe,
      muted_track_sids: [`TR_audio_${identity}`],
    });
  }

  async moveParticipant(
    roomName: string,
    identity: string,
    req: AdminMoveRequest,
  ): Promise<AdminModerationResponse> {
    this.#assertAuthorized();
    this.#assertRole("moderator");
    const reason = validateMockReason(req.reason);
    const targetChannelId = req.target_channel_id.trim();
    if (!targetChannelId) {
      throw new OpsAPIError(400, "invalid_request", "target_channel_id is required");
    }

    const target = this.#channels.find((c) => c.id === targetChannelId);
    if (!target) {
      throw new OpsAPIError(404, "channel_not_found", `channel "${targetChannelId}" not found`);
    }
    if (target.room_name === roomName) {
      throw new OpsAPIError(400, "invalid_request", "participant is already in target channel");
    }

    const sourceList = this.#participantsByRoom[roomName] ?? [];
    const idx = sourceList.findIndex((p) => p.identity === identity);
    if (idx === -1) {
      throw new OpsAPIError(
        404,
        "participant_not_found",
        `participant "${identity}" not found in "${roomName}"`,
      );
    }

    const destList = this.#participantsByRoom[target.room_name] ?? [];
    if (target.max_users > 0 && destList.length >= target.max_users) {
      throw new OpsAPIError(
        409,
        "channel_full",
        `target channel "${target.name}" has reached max_users capacity (${target.max_users})`,
      );
    }

    const [participant] = sourceList.splice(idx, 1);
    participant.room_name = target.room_name;
    participant.channel_id = target.id;
    destList.push(participant);
    this.#participantsByRoom[target.room_name] = destList;

    return clone({
      room_name: roomName,
      identity,
      action: "move",
      reason: reason || undefined,
      ok: true,
      target_channel_id: target.id,
      destination_room: target.room_name,
    });
  }

  async listEgress(
    options: { roomName?: string; active?: boolean } = {},
  ): Promise<AdminEgressListResponse> {
    this.#assertAuthorized();
    const roomFilter = options.roomName?.trim() ?? "";
    const items = this.#egress.filter((item) => {
      if (roomFilter && item.room_name !== roomFilter) return false;
      if (options.active !== undefined) {
        const isActive = ACTIVE_EGRESS_STATUSES.has(item.status.toUpperCase());
        if (options.active !== isActive) return false;
      }
      return true;
    });
    return clone({ items });
  }

  async startEgress(
    roomName: string,
    req: AdminStartEgressRequest,
  ): Promise<AdminEgressActionResponse> {
    this.#assertAuthorized();
    this.#assertRole("admin");
    const room = roomName.trim();
    if (!room) {
      throw new OpsAPIError(400, "invalid_room_name", "room name is required");
    }
    const ch = this.#channels.find((c) => c.room_name === room);
    if (ch?.e2ee_enabled) {
      throw new OpsAPIError(
        409,
        "e2ee_recording_forbidden",
        "cannot start egress recording on an E2EE-enabled channel",
      );
    }
    const fileType = (req.file_type ?? "").trim().toUpperCase();
    if (!VALID_EGRESS_FILE_TYPES.has(fileType)) {
      throw new OpsAPIError(
        400,
        "invalid_egress_request",
        `unsupported file_type "${req.file_type ?? ""}"`,
      );
    }
    const snap: EgressSnapshot = {
      egress_id: `eg-mock-${String(this.#nextEgressSeq++).padStart(3, "0")}`,
      room_name: room,
      status: "EGRESS_ACTIVE",
      started_at: MOCK_REFERENCE_TIME,
      updated_at: MOCK_REFERENCE_TIME,
    };
    this.#egress.unshift(snap);
    return clone({ egress: snap, recording_notice: true });
  }

  async stopEgress(egressId: string): Promise<AdminEgressActionResponse> {
    this.#assertAuthorized();
    this.#assertRole("admin");
    const id = egressId.trim();
    if (!id) {
      throw new OpsAPIError(400, "invalid_egress_id", "egress_id is required");
    }
    const target = this.#egress.find((item) => item.egress_id === id);
    if (!target) {
      throw new OpsAPIError(404, "egress_not_found", "egress session not found");
    }
    target.status = "EGRESS_COMPLETE";
    target.ended_at = MOCK_REFERENCE_TIME;
    target.updated_at = MOCK_REFERENCE_TIME;
    return clone({ egress: target, recording_notice: true });
  }

  async listIngress(options: { roomName?: string } = {}): Promise<AdminIngressListResponse> {
    this.#assertAuthorized();
    const roomFilter = options.roomName?.trim() ?? "";
    const items = roomFilter
      ? this.#ingress.filter((item) => item.room_name === roomFilter)
      : this.#ingress;
    return clone({ items });
  }

  async createIngress(req: AdminCreateIngressRequest): Promise<IngressSnapshot> {
    this.#assertAuthorized();
    this.#assertRole("admin");
    const rawType = (req.input_type ?? "").trim().toUpperCase();
    let inputType: string;
    if (rawType === "" || rawType === "RTMP" || rawType === "RTMP_INPUT") {
      inputType = "RTMP_INPUT";
    } else if (rawType === "WHIP" || rawType === "WHIP_INPUT") {
      inputType = "WHIP_INPUT";
    } else if (rawType === "URL" || rawType === "URL_INPUT") {
      inputType = "URL_INPUT";
    } else {
      throw new OpsAPIError(
        400,
        "invalid_ingress_request",
        `unsupported input_type "${req.input_type ?? ""}"`,
      );
    }

    const roomName = req.room_name.trim();
    if (!roomName) {
      throw new OpsAPIError(400, "invalid_ingress_request", "room name must not be empty");
    }
    const targetChannel = this.#channels.find((ch) => ch.room_name === roomName);
    if (targetChannel?.e2ee_enabled) {
      throw new OpsAPIError(
        409,
        "e2ee_ingress_forbidden",
        "cannot create ingress endpoint on an E2EE-enabled channel",
      );
    }
    const participantIdentity = req.participant_identity.trim();
    if (!participantIdentity) {
      throw new OpsAPIError(
        400,
        "invalid_ingress_request",
        "participant identity must not be empty",
      );
    }
    const sourceUrl = (req.url ?? "").trim();
    if (inputType === "URL_INPUT" && !sourceUrl) {
      throw new OpsAPIError(400, "invalid_ingress_request", "url is required for URL_INPUT");
    }

    const snap: IngressSnapshot = {
      ingress_id: `in-mock-${String(this.#nextIngressSeq++).padStart(3, "0")}`,
      name: (req.name ?? "").trim() || `${inputType} ${participantIdentity}`,
      input_type: inputType,
      url: sourceUrl || (inputType === "RTMP_INPUT" ? "rtmp://ingest.example.invalid/live" : undefined),
      room_name: roomName,
      participant_identity: participantIdentity,
      participant_name: req.participant_name?.trim() || undefined,
      reusable: inputType !== "URL_INPUT",
      enabled: req.enabled ?? true,
      has_stream_key: inputType === "RTMP_INPUT",
      status: "ENDPOINT_INACTIVE",
    };
    this.#ingress.unshift(snap);
    return clone(snap);
  }

  async deleteIngress(ingressId: string): Promise<IngressSnapshot> {
    this.#assertAuthorized();
    this.#assertRole("admin");
    const id = ingressId.trim();
    if (!id) {
      throw new OpsAPIError(400, "invalid_ingress_id", "ingress_id is required");
    }
    const idx = this.#ingress.findIndex((item) => item.ingress_id === id);
    if (idx === -1) {
      throw new OpsAPIError(404, "ingress_not_found", "ingress endpoint not found");
    }
    const [removed] = this.#ingress.splice(idx, 1);
    this.#liveStreams = this.#liveStreams.filter((item) => item.ingress_id !== id);
    return clone(removed);
  }

  async listLiveStreams(
    options: { channelId?: string; roomName?: string } = {},
  ): Promise<AdminLiveListResponse> {
    this.#assertAuthorized();
    const channelFilter = options.channelId?.trim() ?? "";
    const roomFilter = options.roomName?.trim() ?? "";
    const items = this.#liveStreams.filter((item) => {
      if (channelFilter && item.channel_id !== channelFilter) return false;
      if (roomFilter && item.room_name !== roomFilter) return false;
      return true;
    });
    return clone({ items });
  }

  async listAgentDispatches(channelId: string): Promise<AdminAgentDispatchListResponse> {
    this.#assertAuthorized();
    const ch = this.#findChannelOrThrow(channelId);
    const dispatches = this.#agentDispatches.filter((d) => d.room_name === ch.room_name);
    return clone({
      channel_id: ch.id,
      room_name: ch.room_name,
      dispatches,
    });
  }

  async createAgentDispatch(
    channelId: string,
    req: AdminCreateAgentDispatchRequest,
  ): Promise<AgentDispatchSnapshot> {
    this.#assertAuthorized();
    this.#assertRole("admin");
    const ch = this.#findChannelOrThrow(channelId);
    if (ch.e2ee_enabled) {
      throw new OpsAPIError(
        409,
        "e2ee_agent_forbidden",
        "agent dispatch is forbidden on E2EE-enabled channels",
      );
    }
    const agentName = req.agent_name.trim();
    if (!agentName || [...agentName].length > 128) {
      throw new OpsAPIError(
        400,
        "invalid_agent_name",
        "agent_name is required and must not exceed maximum length",
      );
    }
    const metadata = req.metadata ?? "";
    if (new TextEncoder().encode(metadata).byteLength > 2048) {
      throw new OpsAPIError(400, "invalid_metadata", "metadata exceeds maximum byte length");
    }
    const snap: AgentDispatchSnapshot = {
      id: `ad-mock-${String(this.#nextDispatchSeq++).padStart(3, "0")}`,
      agent_name: agentName,
      room_name: ch.room_name,
      metadata: metadata || undefined,
      attributes: req.attributes && Object.keys(req.attributes).length > 0 ? req.attributes : undefined,
      created_at: MOCK_REFERENCE_TIME,
    };
    this.#agentDispatches.unshift(snap);
    return clone(snap);
  }

  async deleteAgentDispatch(
    channelId: string,
    dispatchId: string,
  ): Promise<AdminDeleteAgentDispatchResponse> {
    this.#assertAuthorized();
    this.#assertRole("admin");
    const ch = this.#findChannelOrThrow(channelId);
    const id = dispatchId.trim();
    if (!id || [...id].length > 128) {
      throw new OpsAPIError(
        400,
        "invalid_dispatch_id",
        "dispatchId is required and must not exceed maximum length",
      );
    }
    const idx = this.#agentDispatches.findIndex(
      (item) => item.id === id && item.room_name === ch.room_name,
    );
    if (idx === -1) {
      throw new OpsAPIError(404, "agent_dispatch_not_found", "agent dispatch not found");
    }
    this.#agentDispatches.splice(idx, 1);
    return clone({
      channel_id: ch.id,
      room_name: ch.room_name,
      dispatch_id: id,
      deleted: true,
    });
  }

  #findChannelOrThrow(channelId: string): Channel {
    const id = channelId.trim();
    if (!id) {
      throw new OpsAPIError(400, "invalid_channel_id", "channel id is required");
    }
    const ch = this.#channels.find((c) => c.id === id);
    if (!ch) {
      throw new OpsAPIError(404, "channel_not_found", `channel "${id}" not found`);
    }
    return ch;
  }

  #findParticipantOrThrow(roomName: string, identity: string): AdminParticipantSummary {
    const list = this.#participantsByRoom[roomName] ?? [];
    const found = list.find((p) => p.identity === identity);
    if (!found) {
      throw new OpsAPIError(
        404,
        "participant_not_found",
        `participant "${identity}" not found in "${roomName}"`,
      );
    }
    return found;
  }

  #isDescendant(candidateId: string, ancestorId: string): boolean {
    let current = this.#channels.find((c) => c.id === candidateId);
    const seen = new Set<string>();
    while (current && current.parent_id) {
      if (current.parent_id === ancestorId) return true;
      if (seen.has(current.id)) return false;
      seen.add(current.id);
      current = this.#channels.find((c) => c.id === current!.parent_id);
    }
    return false;
  }

  async listRoles(): Promise<RBACRoleListResponse> {
    this.#assertAuthorized();
    const sorted = [...this.#roles].sort((a, b) => (b.rank - a.rank) || a.id.localeCompare(b.id));
    return { roles: clone(sorted) };
  }

  async createRole(req: CreateRBACRoleRequest): Promise<RBACRole> {
    this.#assertAuthorized();
    this.#assertRole("admin");
    const id = req.id.trim().toLowerCase();
    if (!id || !/^[a-z0-9_-]+$/.test(id)) {
      throw new OpsAPIError(400, "invalid_rbac", "role id must contain only lowercase letters, digits, '-' or '_'");
    }
    if (this.#roles.some((r) => r.id === id)) {
      throw new OpsAPIError(409, "role_already_exists", `role "${id}" already exists`);
    }
    const now = new Date().toISOString();
    const created: RBACRole = {
      id,
      name: req.name.trim(),
      description: req.description?.trim() ?? "",
      rank: req.rank,
      is_system: false,
      allow: [...(req.allow ?? [])],
      deny: [...(req.deny ?? [])],
      version: 1,
      created_at: now,
      updated_at: now,
    };
    this.#roles.push(created);
    return clone(created);
  }

  async updateRole(
    roleId: string,
    req: UpdateRBACRoleRequest,
    expectedVersion?: number,
  ): Promise<RBACRoleMutationResponse> {
    this.#assertAuthorized();
    this.#assertRole("admin");
    const idx = this.#roles.findIndex((r) => r.id === roleId.trim().toLowerCase());
    if (idx < 0) {
      throw new OpsAPIError(404, "not_found", `role "${roleId}" not found`);
    }
    const existing = this.#roles[idx];
    const ver = expectedVersion ?? req.version;
    if (ver && ver !== existing.version) {
      throw new OpsAPIError(409, "version_conflict", `expected version ${ver}, current version ${existing.version}`);
    }
    const updated: RBACRole = {
      ...existing,
      name: req.name !== undefined ? req.name.trim() : existing.name,
      description: req.description !== undefined ? req.description.trim() : existing.description,
      rank: req.rank !== undefined && !existing.is_system ? req.rank : existing.rank,
      allow: req.allow !== undefined ? [...req.allow] : existing.allow,
      deny: req.deny !== undefined ? [...req.deny] : existing.deny,
      version: existing.version + 1,
      updated_at: new Date().toISOString(),
    };
    this.#roles[idx] = updated;
    return clone({ ...updated, synced_participants: 0, sync_errors: [] });
  }

  async deleteRole(roleId: string, expectedVersion?: number): Promise<DeleteRBACRoleResponse> {
    this.#assertAuthorized();
    this.#assertRole("admin");
    const idx = this.#roles.findIndex((r) => r.id === roleId.trim().toLowerCase());
    if (idx < 0) {
      throw new OpsAPIError(404, "not_found", `role "${roleId}" not found`);
    }
    const existing = this.#roles[idx];
    if (existing.is_system) {
      throw new OpsAPIError(400, "system_role_protected", `built-in system role "${existing.id}" cannot be deleted`);
    }
    if (expectedVersion && expectedVersion !== existing.version) {
      throw new OpsAPIError(409, "version_conflict", `expected version ${expectedVersion}, current version ${existing.version}`);
    }
    this.#roles.splice(idx, 1);
    return { deleted: true, role_id: existing.id, synced_participants: 0, sync_errors: [] };
  }

  async getChannelRoleOverrides(channelId: string): Promise<ChannelRoleOverridesResponse> {
    this.#assertAuthorized();
    const existing = this.#channelRoleOverrides[channelId];
    if (existing) {
      return clone(existing);
    }
    return {
      channel_id: channelId,
      inherit_parent: true,
      overrides: [],
      inherited_overrides: [],
      version: 0,
      updated_at: MOCK_REFERENCE_TIME,
    };
  }

  async putChannelRoleOverrides(
    channelId: string,
    req: PutChannelRoleOverridesRequest,
    expectedVersion?: number,
  ): Promise<PutChannelRoleOverridesResponse> {
    this.#assertAuthorized();
    this.#assertRole("admin");
    const existing = this.#channelRoleOverrides[channelId];
    const currentVersion = existing?.version ?? 0;
    const ver = expectedVersion ?? req.version;
    if (ver && ver !== currentVersion) {
      throw new OpsAPIError(409, "version_conflict", `expected version ${ver}, current version ${currentVersion}`);
    }
    const saved: ChannelRoleOverridesResponse = {
      channel_id: channelId,
      inherit_parent: req.inherit_parent ?? true,
      overrides: clone(req.overrides),
      inherited_overrides: [],
      version: currentVersion + 1,
      updated_at: new Date().toISOString(),
    };
    this.#channelRoleOverrides[channelId] = saved;
    return clone({
      ...saved,
      affected_channel_ids: [channelId],
      synced_participants: 0,
      sync_errors: [],
    });
  }

  async listUsers(query?: RegisteredUserListQuery): Promise<RegisteredUserListResponse> {
    this.#assertAuthorized();
    let list = [...this.#users];
    if (query?.status) {
      list = list.filter((u) => u.status === query.status);
    }
    if (query?.role?.trim()) {
      const r = query.role.trim().toLowerCase();
      list = list.filter((u) => u.roles.includes(r));
    }
    if (query?.q?.trim()) {
      const needle = query.q.trim().toLowerCase();
      list = list.filter(
        (u) =>
          u.id.toLowerCase().includes(needle) ||
          u.identity.toLowerCase().includes(needle) ||
          u.display_name.toLowerCase().includes(needle),
      );
    }
    list.sort((a, b) => a.identity.localeCompare(b.identity));
    const total = list.length;
    const offset = query?.offset ?? 0;
    const limit = query?.limit ?? 50;
    return { users: clone(list.slice(offset, offset + limit)), total };
  }

  async createUser(req: CreateRegisteredUserRequest): Promise<RegisteredUser> {
    this.#assertAuthorized();
    this.#assertRole("admin");
    const identity = req.identity.trim();
    if (!identity) {
      throw new OpsAPIError(400, "invalid_user", "identity is required");
    }
    if (this.#users.some((u) => u.identity.toLowerCase() === identity.toLowerCase())) {
      throw new OpsAPIError(409, "user_already_exists", `identity "${identity}" already exists`);
    }
    const now = new Date().toISOString();
    const created: RegisteredUser = {
      id: req.id?.trim() || `usr_${String(this.#nextUserSeq++).padStart(3, "0")}`,
      identity,
      display_name: req.display_name?.trim() || identity,
      roles: req.roles && req.roles.length > 0 ? [...req.roles] : ["member"],
      status: "active",
      version: 1,
      created_at: now,
      updated_at: now,
    };
    this.#users.push(created);
    return clone(created);
  }

  async updateUser(
    userId: string,
    req: UpdateRegisteredUserRequest,
    expectedVersion?: number,
  ): Promise<RegisteredUserMutationResponse> {
    this.#assertAuthorized();
    this.#assertRole("admin");
    const idx = this.#users.findIndex((u) => u.id === userId);
    if (idx < 0) {
      throw new OpsAPIError(404, "not_found", `user "${userId}" not found`);
    }
    const existing = this.#users[idx];
    const ver = expectedVersion ?? req.version;
    if (ver && ver !== existing.version) {
      throw new OpsAPIError(409, "version_conflict", `expected version ${ver}, current version ${existing.version}`);
    }
    const updated: RegisteredUser = {
      ...existing,
      display_name: req.display_name !== undefined ? req.display_name.trim() : existing.display_name,
      roles: req.roles !== undefined ? [...req.roles] : existing.roles,
      status: req.status ?? existing.status,
      version: existing.version + 1,
      updated_at: new Date().toISOString(),
    };
    this.#users[idx] = updated;
    const isDeactivating = updated.status === "deactivated";
    return clone({
      ...updated,
      revoked_sessions: isDeactivating ? 1 : 0,
      disconnected_rooms: [],
      synced_rooms: isDeactivating ? 0 : 1,
      sync_errors: [],
    });
  }

  async deleteUser(
    userId: string,
    expectedVersion?: number,
  ): Promise<DeleteRegisteredUserResponse> {
    this.#assertAuthorized();
    this.#assertRole("admin");
    const idx = this.#users.findIndex((u) => u.id === userId);
    if (idx < 0) {
      throw new OpsAPIError(404, "not_found", `user "${userId}" not found`);
    }
    const existing = this.#users[idx];
    if (expectedVersion && expectedVersion !== existing.version) {
      throw new OpsAPIError(409, "version_conflict", `expected version ${expectedVersion}, current version ${existing.version}`);
    }
    this.#users.splice(idx, 1);
    return {
      deleted: true,
      user_id: existing.id,
      identity: existing.identity,
      revoked_sessions: 1,
      disconnected_rooms: [],
      sync_errors: [],
    };
  }

  async resetUserBio(
    userId: string,
    req?: AdminResetUserBioRequest,
  ): Promise<AdminResetUserBioResponse> {
    this.#assertAuthorized();
    this.#assertRole("moderator");
    const target = this.#users.find((u) => u.id === userId);
    if (!target) {
      throw new OpsAPIError(404, "not_found", `user "${userId}" not found`);
    }
    const prevBio = this.#bios[userId] ?? "";
    const hadBio = prevBio.length > 0;
    this.#bios[userId] = "";
    this.#appendAudit("user.bio_reset", userId, req?.reason?.trim() ?? "", { had_bio: hadBio });
    return clone({
      user_id: userId,
      had_bio: hadBio,
      profile: {
        user_id: userId,
        display_name: target.display_name,
        bio: "",
        has_avatar: false,
        updated_at: new Date().toISOString(),
      },
    });
  }

  async listInvites(includeRevoked = true): Promise<AdminInviteListResponse> {
    this.#assertAuthorized();
    const list = this.#invites.filter((inv) => includeRevoked || !inv.revoked_at);
    return { invites: clone(list) };
  }

  async createInvite(req: AdminCreateInviteRequest): Promise<AdminCreateInviteResponse> {
    this.#assertAuthorized();
    this.#assertRole("admin");
    if (req.max_uses !== undefined && (!Number.isInteger(req.max_uses) || req.max_uses < 0)) {
      throw new OpsAPIError(400, "invalid_request", "max_uses must be a non-negative integer");
    }
    const id = `inv_${String(this.#nextInviteSeq++).padStart(3, "0")}`;
    const now = new Date().toISOString();
    const inv: AdminInvite = {
      id,
      label: req.label?.trim() || undefined,
      note: req.note?.trim() || undefined,
      max_uses: req.max_uses ?? 0,
      uses: 0,
      created_by: this.#session().subject,
      created_at: now,
      expires_at: req.expires_at ?? null,
      updated_at: now,
      version: 1,
      active: true,
    };
    this.#invites.unshift(inv);
    this.#appendAudit("invite.create", id, "", { max_uses: inv.max_uses });
    return clone({
      invite: inv,
      code: `mumbo-inv-mock-${id}`,
    });
  }

  async updateInvite(
    id: string,
    req: AdminUpdateInviteRequest,
    expectedVersion?: number,
  ): Promise<AdminInvite> {
    this.#assertAuthorized();
    this.#assertRole("admin");
    const idx = this.#invites.findIndex((i) => i.id === id);
    if (idx < 0) {
      throw new OpsAPIError(404, "not_found", `invite "${id}" not found`);
    }
    const existing = this.#invites[idx];
    const ver = expectedVersion ?? req.version;
    if (ver && ver !== existing.version) {
      throw new OpsAPIError(409, "version_conflict", `invite version mismatch: expected ${ver}, current ${existing.version}`);
    }
    const nextMax = req.max_uses !== undefined ? req.max_uses : existing.max_uses;
    if (!Number.isInteger(nextMax) || nextMax < 0) {
      throw new OpsAPIError(400, "invalid_request", "max_uses must be a non-negative integer");
    }
    const nextExpires = req.expires_at !== undefined ? req.expires_at : existing.expires_at;
    const isExpired = nextExpires !== null && Date.parse(nextExpires) <= MOCK_REFERENCE_MS;
    const updated: AdminInvite = {
      ...existing,
      label: req.label !== undefined ? req.label.trim() || undefined : existing.label,
      note: req.note !== undefined ? req.note.trim() || undefined : existing.note,
      max_uses: nextMax,
      expires_at: nextExpires,
      version: existing.version + 1,
      updated_at: new Date().toISOString(),
      active: !existing.revoked_at && !isExpired && (nextMax === 0 || existing.uses < nextMax),
    };
    this.#invites[idx] = updated;
    return clone(updated);
  }

  async revokeInvite(id: string, expectedVersion?: number): Promise<AdminInvite> {
    this.#assertAuthorized();
    this.#assertRole("admin");
    const idx = this.#invites.findIndex((i) => i.id === id);
    if (idx < 0) {
      throw new OpsAPIError(404, "not_found", `invite "${id}" not found`);
    }
    const existing = this.#invites[idx];
    if (expectedVersion && expectedVersion !== existing.version) {
      throw new OpsAPIError(409, "version_conflict", `invite version mismatch: expected ${expectedVersion}, current ${existing.version}`);
    }
    const now = new Date().toISOString();
    const updated: AdminInvite = {
      ...existing,
      revoked_at: existing.revoked_at ?? now,
      revoked_by: this.#session().subject,
      updated_at: now,
      version: existing.version + 1,
      active: false,
    };
    this.#invites[idx] = updated;
    return clone(updated);
  }

  async deleteInvite(id: string, expectedVersion?: number): Promise<void> {
    this.#assertAuthorized();
    this.#assertRole("admin");
    const idx = this.#invites.findIndex((i) => i.id === id);
    if (idx < 0) {
      throw new OpsAPIError(404, "not_found", `invite "${id}" not found`);
    }
    const existing = this.#invites[idx];
    if (expectedVersion && expectedVersion !== existing.version) {
      throw new OpsAPIError(409, "version_conflict", `invite version mismatch: expected ${expectedVersion}, current ${existing.version}`);
    }
    this.#invites.splice(idx, 1);
  }

  async getChannelACL(
    channelId: string,
    opts?: { identity?: string; role?: string },
  ): Promise<ChannelACLResponse> {
    this.#assertAuthorized();
    const ch = this.#channels.find((c) => c.id === channelId);
    if (!ch) {
      throw new OpsAPIError(404, "channel_not_found", `channel "${channelId}" not found`);
    }
    const existing = this.#channelACLs[channelId];
    const effective: EffectivePermissions = {
      traverse: true,
      enter: true,
      speak: !opts?.role || opts.role !== "muted",
      text_message: true,
      screen_share: ch.allow_screen_share ?? true,
      screen_share_audio: ch.allow_screen_share ?? true,
      camera: ch.allow_video ?? true,
      write_acl: hasRole(this.#role, "admin") || opts?.role === "admin",
      manage_messages: opts?.role === "admin" || opts?.role === "moderator",
      create_invite: opts?.role !== undefined && opts.role !== "guest",
    };
    if (existing) {
      return clone({ ...existing, effective_summary: effective });
    }
    const parentRule =
      ch.parent_id !== null
        ? [
            {
              source_channel_id: ch.parent_id,
              rule: {
                id: "inh-default-enter",
                target_type: "everyone" as const,
                inherit_to_children: true,
                allow: ["traverse" as const, "enter" as const, "speak" as const],
              },
            },
          ]
        : [];
    return clone({
      channel_id: channelId,
      inherit_parent_acl: true,
      rules: [],
      inherited_rules: parentRule,
      version: 0,
      updated_at: MOCK_REFERENCE_TIME,
      effective_summary: effective,
    });
  }

  async putChannelACL(
    channelId: string,
    req: PutChannelACLRequest,
    expectedVersion?: number,
  ): Promise<PutChannelACLResponse> {
    this.#assertAuthorized();
    this.#assertRole("admin");
    const ch = this.#channels.find((c) => c.id === channelId);
    if (!ch) {
      throw new OpsAPIError(404, "channel_not_found", `channel "${channelId}" not found`);
    }
    const existing = this.#channelACLs[channelId];
    const currentVersion = existing?.version ?? 0;
    const ver = expectedVersion ?? req.version;
    if (ver && ver !== currentVersion) {
      throw new OpsAPIError(409, "version_conflict", `ACL version mismatch: expected ${ver}, current ${currentVersion}`);
    }
    const saved: ChannelACLResponse = {
      channel_id: channelId,
      inherit_parent_acl: req.inherit_parent_acl ?? true,
      rules: clone(req.rules),
      inherited_rules: existing?.inherited_rules ?? [],
      version: currentVersion + 1,
      updated_at: new Date().toISOString(),
      effective_summary: {
        traverse: true,
        enter: true,
        speak: true,
        text_message: true,
        screen_share: ch.allow_screen_share ?? true,
        screen_share_audio: ch.allow_screen_share ?? true,
        camera: ch.allow_video ?? true,
        write_acl: true,
        manage_messages: true,
        create_invite: true,
      },
    };
    this.#channelACLs[channelId] = saved;
    return clone({
      ...saved,
      affected_channel_ids: [channelId],
      synced_participants: (this.#participantsByRoom[ch.room_name] ?? []).length,
      sync_errors: [],
    });
  }

  async getParticipantStats(roomName: string, identity: string): Promise<ParticipantStatsSnapshot> {
    this.#assertAuthorized();
    this.#assertRole("moderator");
    const participants = this.#participantsByRoom[roomName] ?? [];
    const p = participants.find((item) => item.identity === identity);
    if (!p) {
      throw new OpsAPIError(404, "participant_not_found", `participant "${identity}" not found in "${roomName}"`);
    }
    const subKey = `${roomName}::${identity}`;
    const subMap = this.#trackSubs[subKey] ?? {};
    const snap: ParticipantStatsSnapshot = {
      identity: p.identity,
      name: p.display_name,
      sid: `PA_${p.identity}`,
      room_name: roomName,
      state: "ACTIVE",
      joined_at: p.joined_at,
      is_publisher: !p.is_muted,
      region: hasRole(this.#role, "admin") ? "us-east-1" : undefined,
      permission: {
        can_publish: p.can_publish ?? !p.is_muted,
        can_subscribe: p.can_subscribe ?? !p.is_deafened,
        can_publish_data: true,
      },
      tracks: [
        {
          sid: `TR_audio_${p.identity}`,
          name: "mic",
          type: "AUDIO",
          source: "MICROPHONE",
          mime_type: "audio/opus",
          codecs: ["audio/opus"],
          muted: p.is_muted,
          simulcast: false,
        },
        {
          sid: `TR_screen_${p.identity}`,
          name: "screen",
          type: "VIDEO",
          source: "SCREEN_SHARE",
          mime_type: "video/vp8",
          codecs: ["video/vp8"],
          muted: subMap[`TR_screen_${p.identity}`] === false,
          simulcast: true,
          width: 1920,
          height: 1080,
        },
      ],
    };
    return clone(snap);
  }

  async updateRoomMetadata(
    roomName: string,
    req: AdminUpdateRoomMetadataRequest,
  ): Promise<AdminRoomMetadataResponse> {
    this.#assertAuthorized();
    this.#assertRole("moderator");
    const room = roomName.trim();
    if (!room) {
      throw new OpsAPIError(400, "invalid_room_name", "room name is required");
    }
    this.#roomMetadata[room] = req.metadata;
    this.#appendAudit("room_metadata_updated", room, req.reason?.trim() ?? "", {
      metadata_bytes: req.metadata.length,
    });
    return {
      room_name: room,
      metadata: req.metadata,
      ok: true,
    };
  }

  async updateParticipantSubscriptions(
    roomName: string,
    identity: string,
    req: AdminUpdateSubscriptionsRequest,
  ): Promise<AdminUpdateSubscriptionsResponse> {
    this.#assertAuthorized();
    this.#assertRole("moderator");
    if (!req.track_sids || req.track_sids.length === 0) {
      throw new OpsAPIError(400, "invalid_request", "track_sids must not be empty");
    }
    const subKey = `${roomName}::${identity}`;
    const current = this.#trackSubs[subKey] ?? {};
    for (const sid of req.track_sids) {
      current[sid] = req.subscribe;
    }
    this.#trackSubs[subKey] = current;
    return {
      room_name: roomName,
      identity,
      track_sids: [...req.track_sids],
      subscribe: req.subscribe,
      ok: true,
    };
  }

  async mintAdminChannelToken(
    channelId: string,
    req: AdminCreateTokenRequest,
  ): Promise<AdminJoinTokenResponse> {
    this.#assertAuthorized();
    this.#assertRole("admin");
    const ch = this.#channels.find((c) => c.id === channelId);
    if (!ch) {
      throw new OpsAPIError(404, "channel_not_found", `channel "${channelId}" not found`);
    }
    if (ch.e2ee_enabled && (req.agent || req.recorder)) {
      throw new OpsAPIError(
        409,
        "e2ee_incompatible_grant",
        "agent and recorder tokens cannot join E2EE-enabled channels",
      );
    }
    const identity = req.identity.trim();
    if (!identity) {
      throw new OpsAPIError(400, "invalid_identity", "identity is required");
    }
    return {
      url: "wss://sfu.example.invalid",
      token: `mock.jwt.${ch.id}.${identity}`,
      channel_id: ch.id,
      room_name: ch.room_name,
      identity,
      display_name: req.display_name?.trim() || identity,
      audio_profile: ch.audio_profile ?? "voice",
      e2ee_enabled: Boolean(ch.e2ee_enabled),
      e2ee_mode: ch.e2ee_mode ?? "none",
      expires_at: "2026-12-25T12:00:00Z",
      token_ttl_seconds: 3600,
      server_time: MOCK_REFERENCE_TIME,
    };
  }

  async getAttachmentStats(): Promise<AdminAttachmentStatsResponse> {
    this.#assertAuthorized();
    this.#assertRole("viewer");
    const byMime: Record<string, number> = {};
    const bytesByMime: Record<string, number> = {};
    const byScope: Record<string, number> = {
      channel: 0,
      tree: 0,
      direct: 0,
      unbound: 0,
    };
    let referencedCount = 0;
    let orphanCount = 0;
    let originalBytes = 0;
    let thumbBytes = 0;

    for (const item of this.#attachmentItems) {
      if (item.referenced) {
        referencedCount += 1;
      } else {
        orphanCount += 1;
      }
      originalBytes += item.size_bytes;
      thumbBytes += item.thumb_bytes;
      const itemTotal = item.size_bytes + item.thumb_bytes;
      byMime[item.mime_type] = (byMime[item.mime_type] ?? 0) + 1;
      bytesByMime[item.mime_type] = (bytesByMime[item.mime_type] ?? 0) + itemTotal;
      byScope[item.scope] = (byScope[item.scope] ?? 0) + 1;
    }

    return {
      backend: "local_disk",
      total_count: this.#attachmentItems.length,
      referenced_count: referencedCount,
      orphan_count: orphanCount,
      total_bytes: originalBytes + thumbBytes,
      original_bytes: originalBytes,
      thumb_bytes: thumbBytes,
      max_total_bytes: 10 * 1024 * 1024,
      max_uploader_bytes: 2 * 1024 * 1024,
      by_mime_type: byMime,
      bytes_by_mime_type: bytesByMime,
      by_scope: byScope,
    };
  }

  async deleteAttachment(id: string, reason?: string): Promise<AdminDeleteAttachmentResponse> {
    this.#assertAuthorized();
    this.#assertRole("moderator");
    const trimmed = id.trim();
    if (!/^att_[0-9a-f]{32}$/.test(trimmed)) {
      throw new OpsAPIError(400, "invalid_attachment_id", "invalid attachment id");
    }
    const idx = this.#attachmentItems.findIndex((item) => item.id === trimmed);
    if (idx === -1) {
      throw new OpsAPIError(404, "attachment_not_found", "attachment not found");
    }
    const [removed] = this.#attachmentItems.splice(idx, 1);
    this.#auditEntries.unshift({
      id: `aud-att-${this.#auditEntries.length + 1}`,
      timestamp: MOCK_REFERENCE_TIME,
      actor: this.#session().subject,
      role: this.#role,
      action: "admin.attachment.delete",
      target: removed.id,
      reason: reason?.trim() || undefined,
      outcome: "success",
      metadata: {
        mime_type: removed.mime_type,
        size_bytes: removed.size_bytes,
        scope: removed.scope,
        referenced: removed.referenced,
      },
    });
    return {
      id: removed.id,
      deleted: true,
    };
  }

  async getRetentionPolicy(): Promise<AdminRetentionPolicyResponse> {
    this.#assertAuthorized();
    this.#assertRole("viewer");
    return clone(this.#retentionPolicy);
  }

  async updateRetentionPolicy(
    req: AdminUpdateRetentionPolicyRequest,
  ): Promise<AdminRetentionPolicyResponse> {
    this.#assertAuthorized();
    this.#assertRole("admin");

    const hasMsg = req.message_retention_seconds !== undefined;
    const hasAtt = req.attachment_retention_seconds !== undefined;
    if (!hasMsg && !hasAtt) {
      throw new OpsAPIError(
        400,
        "invalid_retention_ttl",
        "at least one of message_retention_seconds or attachment_retention_seconds is required",
      );
    }

    const { min_retention_seconds: minSec, max_retention_seconds: maxSec } = this.#retentionPolicy;
    let nextMsg = this.#retentionPolicy.message_retention_seconds;
    let nextAtt = this.#retentionPolicy.attachment_retention_seconds;

    if (hasMsg) {
      const val = req.message_retention_seconds;
      if (typeof val !== "number" || !Number.isInteger(val) || val < minSec || val > maxSec) {
        throw new OpsAPIError(
          400,
          "invalid_retention_ttl",
          "message_retention_seconds must be within [min_retention_seconds, max_retention_seconds]",
        );
      }
      nextMsg = val;
    }

    if (hasAtt) {
      const val = req.attachment_retention_seconds;
      if (typeof val !== "number" || !Number.isInteger(val) || val < minSec || val > maxSec) {
        throw new OpsAPIError(
          400,
          "invalid_retention_ttl",
          "attachment_retention_seconds must be within [min_retention_seconds, max_retention_seconds]",
        );
      }
      nextAtt = val;
    }

    this.#retentionPolicy = {
      ...this.#retentionPolicy,
      message_retention_seconds: nextMsg,
      attachment_retention_seconds: nextAtt,
      source: "admin",
      updated_at: MOCK_REFERENCE_TIME,
      updated_by: this.#session().subject,
    };

    this.#auditEntries.unshift({
      id: `aud-ret-${this.#auditEntries.length + 1}`,
      timestamp: MOCK_REFERENCE_TIME,
      actor: this.#session().subject,
      role: this.#role,
      action: "admin.retention.update",
      target: "retention_policy",
      outcome: "success",
      metadata: {
        message_retention_seconds: this.#retentionPolicy.message_retention_seconds,
        attachment_retention_seconds: this.#retentionPolicy.attachment_retention_seconds,
        source: this.#retentionPolicy.source,
      },
    });

    return clone(this.#retentionPolicy);
  }

  async triggerRetentionSweep(): Promise<AdminRetentionSweepStats> {
    this.#assertAuthorized();
    this.#assertRole("admin");

    let purgedAttachments = 0;
    let freedBytes = 0;
    this.#attachmentItems = this.#attachmentItems.filter((item) => {
      if (!item.referenced) {
        purgedAttachments += 1;
        freedBytes += item.size_bytes + item.thumb_bytes;
        return false;
      }
      return true;
    });

    const purgedMessages = purgedAttachments > 0 ? 12 : 0;
    const stats: AdminRetentionSweepStats = {
      purged_messages: purgedMessages,
      purged_attachments: purgedAttachments,
      freed_bytes: freedBytes,
      swept_at: MOCK_REFERENCE_TIME,
    };

    this.#retentionPolicy = {
      ...this.#retentionPolicy,
      last_sweep: clone(stats),
    };

    this.#auditEntries.unshift({
      id: `aud-ret-${this.#auditEntries.length + 1}`,
      timestamp: MOCK_REFERENCE_TIME,
      actor: this.#session().subject,
      role: this.#role,
      action: "admin.retention.sweep",
      target: "retention_policy",
      outcome: "success",
      metadata: {
        purged_messages: stats.purged_messages,
        purged_attachments: stats.purged_attachments,
        freed_bytes: stats.freed_bytes,
        swept_at: stats.swept_at,
      },
    });

    return clone(stats);
  }

  #mockFreshness(): {
    source: PresenceFreshnessSource;
    last_updated_at: string;
    stale: boolean;
    warning?: string;
  } {
    if (this.#scenario === "degraded-livekit") {
      return {
        source: "webhook",
        last_updated_at: "2026-12-24T11:48:00Z",
        stale: true,
        warning: "livekit poll failed, serving cached presence",
      };
    }
    if (this.#scenario === "security-warnings") {
      return {
        source: "webhook",
        last_updated_at: "2026-12-24T11:55:00Z",
        stale: true,
        warning: "presence data is older than freshness threshold",
      };
    }
    return {
      source: "livekit_poll",
      last_updated_at: MOCK_REFERENCE_TIME,
      stale: false,
    };
  }

  #assertRole(required: AdminRole): void {
    if (!hasRole(this.#role, required)) {
      throw new OpsAPIError(
        403,
        "forbidden",
        `role "${this.#role}" lacks required permission "${required}"`,
      );
    }
  }
  #session(): AdminSessionResponse {
    return {
      subject: this.#authMethod === "bearer" ? "mock-bearer-operator" : "bootstrap-admin",
      role: this.#role,
      auth_method: this.#authMethod,
      csrf_token: this.#authMethod === "session" ? (this.#csrfToken ?? MOCK_CSRF_TOKEN) : undefined,
      expires_at: "2026-12-25T00:00:00Z",
    };
  }

  #assertAuthorized(): void {
    if (this.#scenario === "unauthorized") {
      this.#csrfToken = null;
      this.#bearerToken = null;
      this.#unauthorizedListener?.();
      throw new OpsAPIError(401, "unauthorized", "authentication required");
    }
    if (this.#scenario === "forbidden") {
      throw new OpsAPIError(403, "forbidden", "insufficient role for this operation");
    }
  }
}
