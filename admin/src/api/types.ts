export type AdminRole = "viewer" | "moderator" | "admin";

export type AdminAuthMethod = "session" | "bearer";

export type AdminConfigSource = "default" | "env" | "file" | "persisted" | "admin" | "runtime";

export type RetentionPolicySource = "default" | "env" | "persisted" | "admin" | "runtime";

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
  db_driver?: AdminConfigField<string>;
  db_dsn?: AdminSecretField;
  token_ttl_seconds: AdminConfigField<number>;
  identity_conflict_policy?: AdminConfigField<string>;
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
  mcp_allow_admin_tools?: AdminConfigField<boolean>;
  mcp_auth_token: AdminSecretField;
  admin_enabled: AdminConfigField<boolean>;
  admin_listen_addr: AdminConfigField<string>;
  admin_mount_path?: AdminConfigField<string>;
  admin_cookie_secure: AdminConfigField<boolean>;
  admin_bootstrap_token: AdminSecretField;
  metrics_addr?: AdminConfigField<string>;
  redis_addr?: AdminConfigField<string>;
  server_loopback_enabled?: AdminConfigField<boolean>;
  public_stats_enabled?: AdminConfigField<boolean>;
  auth_mode?: AdminConfigField<string>;
  instance_passphrase_hash?: AdminSecretField;
  auth_access_token_ttl_seconds?: AdminConfigField<number>;
  auth_refresh_token_ttl_seconds?: AdminConfigField<number>;
  auth_allow_local_accounts?: AdminConfigField<boolean>;
  trusted_proxies: AdminConfigField<string[]>;
  attachment_backend?: AdminConfigField<string>;
  attachment_s3_bucket?: AdminConfigField<string>;
  attachment_s3_region?: AdminConfigField<string>;
  attachment_s3_prefix?: AdminConfigField<string>;
  attachment_s3_endpoint?: AdminConfigField<string>;
  attachment_s3_path_style?: AdminConfigField<boolean>;
  attachment_s3_access_key_id?: AdminSecretField;
  attachment_s3_secret_access_key?: AdminSecretField;
  message_retention_ttl_seconds?: AdminConfigField<number>;
  attachment_retention_ttl_seconds?: AdminConfigField<number>;
  retention_max_ttl_seconds?: AdminConfigField<number>;
  message_cleanup_interval_seconds?: AdminConfigField<number>;
  attachment_cleanup_interval_seconds?: AdminConfigField<number>;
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

export type AudioProfile = "voice" | "low_bandwidth" | "music_hifi";

export type E2EEMode = "none" | "sframe_shared_key" | "sframe_ratchet";

export type MediaNodeCapability = "voice" | "stream";

export type MediaNodeHealthStatus = "unknown" | "healthy" | "degraded" | "unhealthy";

export interface MediaNode {
  id: string;
  name: string;
  region?: string;
  ws_url: string;
  api_url?: string;
  public_whip_url?: string;
  has_api_key: boolean;
  api_key_hint?: string;
  has_api_secret: boolean;
  capabilities: MediaNodeCapability[];
  enabled: boolean;
  is_default: boolean;
  priority: number;
  max_rooms: number;
  health_status: MediaNodeHealthStatus;
  health_latency_ms: number;
  last_probe_at?: string;
  voice_channel_count?: number;
  stream_channel_count?: number;
  created_at: string;
  updated_at: string;
}

export interface MediaNodeListResponse {
  items: MediaNode[];
}

export interface CreateMediaNodeRequest {
  id: string;
  name: string;
  region?: string;
  ws_url: string;
  api_url?: string;
  public_whip_url?: string;
  api_key: string;
  api_secret: string;
  capabilities: MediaNodeCapability[];
  enabled?: boolean;
  priority?: number;
  max_rooms?: number;
}

export interface UpdateMediaNodeRequest {
  name?: string;
  region?: string;
  ws_url?: string;
  api_url?: string;
  public_whip_url?: string;
  api_key?: string;
  api_secret?: string;
  capabilities?: MediaNodeCapability[];
  enabled?: boolean;
  priority?: number;
  max_rooms?: number;
}

export interface DeleteMediaNodeOptions {
  reassign_to?: string;
  force?: boolean;
}

export interface DeleteMediaNodeResponse {
  deleted: boolean;
  node_id: string;
  reassigned_channels: number;
  reassigned_to?: string;
}

export interface MediaNodeProbeResponse {
  node_id: string;
  status: MediaNodeHealthStatus;
  latency_ms: number;
  room_count: number;
  error_message?: string;
  probed_at: string;
}

export interface Channel {
  id: string;
  parent_id: string | null;
  name: string;
  description: string;
  position: number;
  max_users: number;
  temporary?: boolean;
  has_password?: boolean;
  audio_profile?: AudioProfile;
  allow_screen_share?: boolean;
  allow_video?: boolean;
  room_name: string;
  voice_node_id?: string | null;
  stream_node_id?: string | null;
  e2ee_enabled?: boolean;
  e2ee_mode?: E2EEMode;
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
  temporary?: boolean;
  password?: string;
  clear_password?: boolean;
  audio_profile?: AudioProfile;
  e2ee_enabled?: boolean;
  allow_screen_share?: boolean;
  allow_video?: boolean;
  voice_node_id?: string | null;
  stream_node_id?: string | null;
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

export interface LiveStream {
  stream_id: string;
  channel_id: string;
  room_name: string;
  source: "screen_share" | "whip" | string;
  ingress_id?: string;
  participant_identity: string;
  owner_identity?: string;
  title?: string;
  preset?: string;
  enable_transcoding?: boolean;
  status: string;
  has_stream_key?: boolean;
  track_sid?: string;
  has_audio: boolean;
  has_video: boolean;
  started_at?: string;
  updated_at?: string;
}

export interface AdminLiveListResponse {
  items: LiveStream[];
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
  | "write_acl"
  | "manage_messages"
  | "create_invite";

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

export interface AdminInvite {
  id: string;
  label?: string;
  note?: string;
  max_uses: number;
  uses: number;
  created_by?: string;
  /** Set only on invites that members create for a channel. */
  channel_id?: string;
  created_at: string;
  expires_at: string | null;
  revoked_at?: string | null;
  revoked_by?: string;
  updated_at: string;
  version: number;
  active: boolean;
}

export interface AdminInviteListResponse {
  invites: AdminInvite[];
}

export interface AdminCreateInviteRequest {
  label?: string;
  note?: string;
  max_uses?: number;
  expires_at?: string | null;
}

export interface AdminCreateInviteResponse {
  invite: AdminInvite;
  code: string;
}

export interface AdminUpdateInviteRequest {
  label?: string;
  note?: string;
  max_uses?: number;
  expires_at?: string | null;
  version?: number;
}

export type ACLTargetType = "everyone" | "role" | "identity";

export interface ACLRule {
  id: string;
  target_type: ACLTargetType;
  target?: string;
  inherit_to_children: boolean;
  allow?: ACLPermission[];
  deny?: ACLPermission[];
}

export interface InheritedACLRule {
  source_channel_id: string;
  rule: ACLRule;
}

export interface EffectivePermissions {
  traverse: boolean;
  enter: boolean;
  speak: boolean;
  text_message: boolean;
  screen_share: boolean;
  screen_share_audio: boolean;
  camera: boolean;
  write_acl: boolean;
  manage_messages?: boolean;
  create_invite?: boolean;
}

export interface ChannelACLResponse {
  channel_id: string;
  inherit_parent_acl: boolean;
  rules: ACLRule[];
  inherited_rules: InheritedACLRule[];
  version: number;
  updated_at: string;
  effective_summary: EffectivePermissions;
}

export interface PutChannelACLRequest {
  inherit_parent_acl?: boolean;
  rules: ACLRule[];
  version?: number;
}

export interface PutChannelACLResponse extends ChannelACLResponse {
  affected_channel_ids: string[];
  synced_participants: number;
  sync_errors: ACLSyncError[];
}

export interface TrackStatsSnapshot {
  sid: string;
  name?: string;
  type: string;
  source: string;
  mime_type?: string;
  codecs?: string[];
  muted: boolean;
  simulcast: boolean;
  width?: number;
  height?: number;
}

export interface ParticipantStatsPermission {
  can_publish: boolean;
  can_subscribe: boolean;
  can_publish_data: boolean;
}

export interface ParticipantStatsSnapshot {
  identity: string;
  name: string;
  sid: string;
  room_name: string;
  state: string;
  joined_at: string;
  is_publisher: boolean;
  region?: string;
  permission: ParticipantStatsPermission;
  tracks: TrackStatsSnapshot[];
}

export interface AdminUpdateRoomMetadataRequest {
  metadata: string;
  reason?: string;
}

export interface AdminRoomMetadataResponse {
  room_name: string;
  metadata: string;
  ok: boolean;
}

export interface AdminUpdateSubscriptionsRequest {
  track_sids: string[];
  subscribe: boolean;
  reason?: string;
}

export interface AdminUpdateSubscriptionsResponse {
  room_name: string;
  identity: string;
  track_sids: string[];
  subscribe: boolean;
  ok: boolean;
}

export interface AdminCreateTokenRequest {
  identity: string;
  display_name?: string;
  metadata?: string;
  attributes?: Record<string, string>;
  can_publish?: boolean;
  can_subscribe?: boolean;
  can_publish_data?: boolean;
  can_publish_sources?: string[];
  can_update_own_metadata?: boolean;
  can_subscribe_metrics?: boolean;
  hidden?: boolean;
  agent?: boolean;
  recorder?: boolean;
}

export interface AdminJoinTokenResponse {
  url: string;
  token: string;
  channel_id: string;
  room_name: string;
  identity: string;
  display_name: string;
  audio_profile?: AudioProfile;
  e2ee_enabled: boolean;
  e2ee_mode: E2EEMode;
  expires_at: string;
  token_ttl_seconds: number;
  server_time: string;
}

export interface AdminResetUserBioRequest {
  reason?: string;
}

export interface UserProfile {
  user_id: string;
  display_name?: string;
  bio: string;
  has_avatar: boolean;
  avatar_etag?: string;
  avatar_mime_type?: string;
  avatar_size_bytes?: number;
  updated_at?: string;
}

export interface AdminResetUserBioResponse {
  user_id: string;
  had_bio: boolean;
  profile: UserProfile;
}

export interface AdminAttachmentStatsResponse {
  backend: string;
  total_count: number;
  referenced_count: number;
  orphan_count: number;
  total_bytes: number;
  original_bytes: number;
  thumb_bytes: number;
  max_total_bytes: number;
  max_uploader_bytes: number;
  by_mime_type: Record<string, number>;
  bytes_by_mime_type: Record<string, number>;
  by_scope: Record<string, number>;
}

export interface AdminDeleteAttachmentRequest {
  reason?: string;
}

export interface AdminDeleteAttachmentResponse {
  id: string;
  deleted: boolean;
}

export interface AdminRetentionSweepStats {
  purged_messages: number;
  purged_attachments: number;
  freed_bytes: number;
  swept_at: string;
}

export interface AdminRetentionPolicyResponse {
  message_retention_seconds: number;
  attachment_retention_seconds: number;
  min_retention_seconds: number;
  max_retention_seconds: number;
  message_cleanup_interval_seconds: number;
  attachment_cleanup_interval_seconds: number;
  source: RetentionPolicySource;
  updated_at?: string;
  updated_by?: string;
  last_sweep: AdminRetentionSweepStats | null;
}

export interface AdminUpdateRetentionPolicyRequest {
  message_retention_seconds?: number;
  attachment_retention_seconds?: number;
}
