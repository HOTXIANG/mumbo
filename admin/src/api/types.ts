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

export interface AuditEntry {
  id: string;
  timestamp: string;
  actor: string;
  role: string;
  action: string;
  target: string;
  reason?: string;
  client_ip?: string;
  outcome: string;
  metadata?: Record<string, unknown>;
}

export interface AuditPageResponse {
  entries: AuditEntry[];
  next_cursor?: string;
}

export interface AuditQueryParams {
  actor?: string;
  action?: string;
  target?: string;
  since?: string;
  until?: string;
  cursor?: string;
  limit?: number;
}

export interface DiagnosticEvent {
  id: number;
  timestamp: string;
  type: string;
  summary: string;
  data?: Record<string, unknown>;
}

export interface SSELagPayload {
  reason: "replay_gap" | "slow_consumer";
  after_id?: number;
  dropped?: number;
}

export type EventStreamStatus =
  | "idle"
  | "connecting"
  | "connected"
  | "reconnecting"
  | "paused"
  | "error"
  | "stopped";

export interface MCPToolCallStats {
  name: string;
  calls: number;
  errors: number;
  last_call_at?: string;
}

export interface MCPDiagnosticsResponse {
  enabled: boolean;
  endpoint: string;
  debug_tools: boolean;
  auth_required: boolean;
  registered_tools: string[];
  registered_resources: string[];
  registered_prompts: string[];
  total_calls: number;
  total_errors: number;
  last_call_at?: string;
  tool_stats: MCPToolCallStats[];
}

export interface AdminBan {
  id: string;
  identity?: string;
  ip_cidr?: string;
  reason: string;
  expires_at: string | null;
  version: number;
  created_by?: string;
  created_at: string;
  updated_at: string;
  disconnected_count?: number;
}

export interface AdminBanListResponse {
  bans: AdminBan[];
}

export interface AdminCreateBanRequest {
  identity?: string;
  ip_cidr?: string;
  reason?: string;
  expires_at?: string | null;
  disconnect_active?: boolean;
}

export interface AdminUpdateBanRequest {
  identity?: string;
  ip_cidr?: string;
  reason?: string;
  expires_at?: string | null;
  version?: number;
}

export type AdminAllowlistMode = "off" | "enforce";

export interface AdminAllowlistEntry {
  identity: string;
  note?: string;
  version: number;
  created_by?: string;
  created_at: string;
  updated_at: string;
}

export interface AdminAllowlistEntryResponse extends AdminAllowlistEntry {
  allowlist_version: number;
}

export interface AdminAllowlistState {
  mode: AdminAllowlistMode;
  version: number;
  updated_at: string;
  entries: AdminAllowlistEntry[];
}

export interface AdminSetAllowlistModeRequest {
  mode: AdminAllowlistMode;
  version?: number;
}

export interface AdminUpsertAllowlistEntryRequest {
  note?: string;
  version?: number;
}

export type PresenceFreshnessSource = "none" | "webhook" | "livekit_poll";

export type ModerationAction = "kick" | "mute" | "deafen" | "move";

export interface Channel {
  id: string;
  parent_id: string | null;
  name: string;
  description: string;
  position: number;
  max_users: number;
  room_name: string;
  e2ee_enabled?: boolean;
  created_at: string;
}

export interface ChannelListResponse {
  channels: Channel[];
}

export interface UpdateChannelRequest {
  parent_id?: string;
  name?: string;
  description?: string;
  position?: number;
  max_users?: number;
}

export interface AdminRoomSummary {
  room_name: string;
  channel_id?: string;
  channel_name?: string;
  num_participants: number;
  max_participants: number;
  active: boolean;
  started_at?: string;
}

export interface AdminRoomsResponse {
  rooms: AdminRoomSummary[];
  active_count: number;
  total_users: number;
  source: PresenceFreshnessSource;
  last_updated_at?: string;
  stale: boolean;
  warning?: string;
}

export interface AdminParticipantSummary {
  identity: string;
  display_name: string;
  channel_id?: string;
  room_name: string;
  is_muted: boolean;
  is_deafened: boolean;
  was_muted_before_deafen: boolean;
  can_subscribe?: boolean;
  can_publish?: boolean;
  joined_at: string;
}

export interface AdminRoomParticipantsResponse {
  room_name: string;
  channel_id?: string;
  participants: AdminParticipantSummary[];
  source: PresenceFreshnessSource;
  last_updated_at?: string;
  stale: boolean;
  warning?: string;
}

export interface AdminKickRequest {
  reason?: string;
}

export interface AdminMuteRequest {
  muted: boolean;
  reason?: string;
}

export interface AdminDeafenRequest {
  deafened: boolean;
  reason?: string;
}

export interface AdminMoveRequest {
  target_channel_id: string;
  reason?: string;
}

export interface AdminModerationResponse {
  room_name: string;
  identity: string;
  action: ModerationAction;
  reason?: string;
  ok: boolean;
  muted?: boolean;
  deafened?: boolean;
  was_muted_before_deafen?: boolean;
  can_subscribe?: boolean;
  muted_track_sids?: string[];
  target_channel_id?: string;
  destination_room?: string;
}

export interface EgressSnapshot {
  egress_id: string;
  room_name: string;
  status: string;
  error?: string;
  started_at?: string;
  ended_at?: string;
  updated_at?: string;
}

export interface AdminEgressListResponse {
  items: EgressSnapshot[];
}

export interface AdminStartEgressRequest {
  layout?: string;
  audio_only?: boolean;
  filepath?: string;
  file_type?: string;
  reason?: string;
}

export interface AdminEgressActionResponse {
  egress: EgressSnapshot;
  recording_notice: boolean;
}

export interface IngressSnapshot {
  ingress_id: string;
  name: string;
  input_type: string;
  url?: string;
  room_name: string;
  participant_identity: string;
  participant_name?: string;
  reusable: boolean;
  enabled: boolean;
  has_stream_key: boolean;
  status?: string;
  error?: string;
}

export interface AdminIngressListResponse {
  items: IngressSnapshot[];
}

export interface AdminCreateIngressRequest {
  input_type?: string;
  name?: string;
  room_name: string;
  participant_identity: string;
  participant_name?: string;
  url?: string;
  enable_transcoding?: boolean;
  enabled?: boolean;
  reason?: string;
}

export interface AgentDispatchSnapshot {
  id: string;
  agent_name: string;
  room_name: string;
  metadata?: string;
  attributes?: Record<string, string>;
  created_at?: string;
  deleted_at?: string;
}

export interface AdminAgentDispatchListResponse {
  channel_id: string;
  room_name: string;
  dispatches: AgentDispatchSnapshot[];
}

export interface AdminCreateAgentDispatchRequest {
  agent_name: string;
  metadata?: string;
  attributes?: Record<string, string>;
}

export interface AdminDeleteAgentDispatchResponse {
  channel_id: string;
  room_name: string;
  dispatch_id: string;
  deleted: boolean;
}

export type ACLPermission =
  | "traverse"
  | "enter"
  | "speak"
  | "text_message"
  | "screen_share"
  | "screen_share_audio"
  | "camera"
  | "write_acl";

export interface ACLSyncError {
  channel_id?: string;
  room_name?: string;
  identity?: string;
  action: string;
  error: string;
}

export interface RBACRole {
  id: string;
  name: string;
  description?: string;
  rank: number;
  is_system: boolean;
  allow?: ACLPermission[];
  deny?: ACLPermission[];
  version: number;
  created_at: string;
  updated_at: string;
}

export interface RBACRoleListResponse {
  roles: RBACRole[];
}

export interface CreateRBACRoleRequest {
  id: string;
  name: string;
  description?: string;
  rank: number;
  allow?: ACLPermission[];
  deny?: ACLPermission[];
}

export interface UpdateRBACRoleRequest {
  name?: string;
  description?: string;
  rank?: number;
  allow?: ACLPermission[];
  deny?: ACLPermission[];
  version?: number;
}

export interface RBACRoleMutationResponse extends RBACRole {
  synced_participants: number;
  sync_errors: ACLSyncError[];
}

export interface DeleteRBACRoleResponse {
  deleted: boolean;
  role_id: string;
  synced_participants: number;
  sync_errors: ACLSyncError[];
}

export interface ChannelRoleOverride {
  role_id: string;
  inherit_to_children: boolean;
  allow?: ACLPermission[];
  deny?: ACLPermission[];
}

export interface InheritedChannelRoleOverride {
  source_channel_id: string;
  override: ChannelRoleOverride;
}

export interface ChannelRoleOverridesResponse {
  channel_id: string;
  inherit_parent: boolean;
  overrides: ChannelRoleOverride[];
  inherited_overrides: InheritedChannelRoleOverride[];
  version: number;
  updated_at: string;
}

export interface PutChannelRoleOverridesRequest {
  inherit_parent?: boolean;
  overrides: ChannelRoleOverride[];
  version?: number;
}

export interface PutChannelRoleOverridesResponse extends ChannelRoleOverridesResponse {
  affected_channel_ids: string[];
  synced_participants: number;
  sync_errors: ACLSyncError[];
}

export type RegisteredUserStatus = "active" | "deactivated";

export interface RegisteredUser {
  id: string;
  identity: string;
  display_name: string;
  roles: string[];
  status: RegisteredUserStatus;
  version: number;
  created_at: string;
  updated_at: string;
}

export interface RegisteredUserListResponse {
  users: RegisteredUser[];
  total: number;
}

export interface RegisteredUserListQuery {
  q?: string;
  role?: string;
  status?: RegisteredUserStatus | "";
  limit?: number;
  offset?: number;
}

export interface CreateRegisteredUserRequest {
  id?: string;
  identity: string;
  display_name?: string;
  roles?: string[];
}

export interface UpdateRegisteredUserRequest {
  display_name?: string;
  roles?: string[];
  status?: RegisteredUserStatus;
  reason?: string;
  version?: number;
}

export interface RegisteredUserMutationResponse extends RegisteredUser {
  revoked_sessions: number;
  disconnected_rooms: string[];
  synced_rooms: number;
  sync_errors: ACLSyncError[];
}

export interface DeleteRegisteredUserResponse {
  deleted: boolean;
  user_id: string;
  identity: string;
  revoked_sessions: number;
  disconnected_rooms: string[];
  sync_errors: ACLSyncError[];
}
