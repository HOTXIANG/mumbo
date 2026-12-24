export type AdminRole = "viewer" | "moderator" | "admin";

export type AdminAuthMethod = "session" | "bearer";

export type AdminConfigSource = "default" | "env" | "file";

export type HealthStatus = "ok" | "degraded" | "not_ready" | "not_configured";

export interface AdminLoginRequest {
  token: string;
}

export interface AdminSessionResponse {
  subject: string;
  role: AdminRole;
  auth_method: AdminAuthMethod;
  csrf_token?: string;
  expires_at?: string;
}

export interface AdminConfigField<T> {
  value: T;
  source: AdminConfigSource;
}

export interface AdminSecretField {
  configured: boolean;
  redacted: true;
  source: AdminConfigSource;
  masked?: string;
}

export interface AdminConfigResponse {
  server_name: AdminConfigField<string>;
  server_version: AdminConfigField<string>;
  protocol_version: AdminConfigField<string>;
  listen_addr: AdminConfigField<string>;
  data_path: AdminConfigField<string>;
  token_ttl_seconds: AdminConfigField<number>;
  shutdown_timeout_seconds: AdminConfigField<number>;
  livekit_url: AdminConfigField<string>;
  livekit_api_key: AdminSecretField;
  livekit_api_secret: AdminSecretField;
  livekit_rpc_timeout_seconds: AdminConfigField<number>;
  livekit_rpc_max_attempts: AdminConfigField<number>;
  livekit_rpc_retry_base_ms: AdminConfigField<number>;
  livekit_rpc_retry_max_ms: AdminConfigField<number>;
  mcp_enabled: AdminConfigField<boolean>;
  mcp_path: AdminConfigField<string>;
  mcp_allow_debug_tools: AdminConfigField<boolean>;
  mcp_auth_token: AdminSecretField;
  admin_enabled: AdminConfigField<boolean>;
  admin_listen_addr: AdminConfigField<string>;
  admin_cookie_secure: AdminConfigField<boolean>;
  admin_bootstrap_token: AdminSecretField;
  trusted_proxies: AdminConfigField<string[]>;
}

export interface ComponentHealth {
  status: HealthStatus;
  ready: boolean;
  latency_ms: number;
}

export interface ReadinessResponse {
  status: HealthStatus;
  ready: boolean;
  checked_at: string;
  components: Record<string, ComponentHealth>;
}

export interface AdminOverviewServer {
  name: string;
  version: string;
  protocol_version: string;
}

export interface AdminRuntimeStats {
  go_version: string;
  goroutines: number;
  mem_alloc_bytes: number;
  mem_sys_bytes: number;
  gc_count: number;
}

export interface AdminCounts {
  channels: number;
  active_rooms: number;
  active_participants: number;
  events_recorded: number;
  events_buffered: number;
}

export interface AdminMCPSummary {
  enabled: boolean;
  endpoint: string;
  debug_tools: boolean;
  auth_required: boolean;
  tool_calls: number;
  tool_errors: number;
}

export interface AdminOverviewResponse {
  server: AdminOverviewServer;
  uptime_seconds: number;
  runtime: AdminRuntimeStats;
  counts: AdminCounts;
  health: ReadinessResponse;
  mcp: AdminMCPSummary;
}

export interface WebhookFailureSummary {
  timestamp: string;
  reason: "invalid_signature" | "invalid_body";
  summary: string;
}

export interface WebhookDiagnosticsResponse {
  received: number;
  verified: number;
  rejected_signature: number;
  rejected_body: number;
  events_by_type: Record<string, number>;
  last_received_at?: string;
  last_verified_at?: string;
  last_rejected_at?: string;
  recent_failures: WebhookFailureSummary[];
}

export interface ErrorDetail {
  code: string;
  message: string;
}

export interface ErrorResponse {
  error: ErrorDetail;
}

export interface DashboardSparklines {
  participants: number[];
  rooms: number[];
  events: number[];
  mcpCalls: number[];
  goroutines: number[];
  memoryMB: number[];
}

export interface AuthState {
  hasBearerToken: boolean;
  hasCsrfToken: boolean;
}

export type MockScenario =
  | "healthy"
  | "degraded-livekit"
  | "unconfigured-redis"
  | "security-warnings"
  | "unauthorized"
  | "forbidden";
