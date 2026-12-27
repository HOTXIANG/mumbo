import {
  buildEventsStreamPath,
  runFetchEventStream,
} from "../features/events/sse.ts";
import type {
  EventStreamCallbacks,
  EventStreamSubscription,
} from "../features/events/sse.ts";
import type {
  AdminAgentDispatchListResponse,
  AdminAllowlistEntryResponse,
  AdminAllowlistState,
  AdminAttachmentStatsResponse,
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
  AdminResetUserBioRequest,
  AdminResetUserBioResponse,
  AdminRetentionPolicyResponse,
  AdminRetentionSweepStats,
  AdminRole,
  AdminRoomMetadataResponse,
  AdminRoomParticipantsResponse,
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
  DeleteMediaNodeOptions,
  DeleteMediaNodeResponse,
  DeleteRBACRoleResponse,
  DeleteRegisteredUserResponse,
  ErrorResponse,
  IngressSnapshot,
  MCPDiagnosticsResponse,
  MediaNode,
  MediaNodeListResponse,
  MediaNodeProbeResponse,
  ParticipantStatsSnapshot,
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

export const CSRF_HEADER_NAME = "X-CSRF-Token";
export const SESSION_COOKIE_NAME = "mumbo_admin_session";

const ROLE_RANK: Record<AdminRole, number> = {
  viewer: 1,
  moderator: 2,
  admin: 3,
};

export function hasRole(role: AdminRole, required: AdminRole): boolean {
  return ROLE_RANK[role] >= ROLE_RANK[required];
}

export class OpsAPIError extends Error {
  readonly status: number;
  readonly code: string;
  readonly retryAfterSeconds?: number;

  constructor(status: number, code: string, message: string, retryAfterSeconds?: number) {
    super(message);
    this.name = "OpsAPIError";
    this.status = status;
    this.code = code;
    this.retryAfterSeconds = retryAfterSeconds;
  }
}

export interface OpsAPIClient {
  login(token: string): Promise<AdminSessionResponse>;
  logout(): Promise<void>;
  getSession(): Promise<AdminSessionResponse>;
  getOverview(): Promise<AdminOverviewResponse>;
  getConfig(): Promise<AdminConfigResponse>;
  getReadiness(): Promise<ReadinessResponse>;
  getWebhookDiagnostics(): Promise<WebhookDiagnosticsResponse>;
  getMCPDiagnostics(): Promise<MCPDiagnosticsResponse>;
  listAudit(query?: AuditQueryParams): Promise<AuditPageResponse>;
  subscribeEvents(options: EventStreamCallbacks): EventStreamSubscription;
  listBans(options?: { includeExpired?: boolean }): Promise<AdminBanListResponse>;
  getBan(id: string): Promise<AdminBan>;
  createBan(req: AdminCreateBanRequest): Promise<AdminBan>;
  updateBan(id: string, req: AdminUpdateBanRequest, expectedVersion?: number): Promise<AdminBan>;
  deleteBan(id: string, expectedVersion?: number): Promise<void>;
  getAllowlist(): Promise<AdminAllowlistState>;
  setAllowlistMode(req: AdminSetAllowlistModeRequest, expectedVersion?: number): Promise<AdminAllowlistState>;
  upsertAllowlistEntry(
    identity: string,
    req: AdminUpsertAllowlistEntryRequest,
    expectedVersion?: number,
  ): Promise<AdminAllowlistEntryResponse>;
  deleteAllowlistEntry(identity: string, expectedVersion?: number): Promise<void>;
  listChannels(): Promise<ChannelListResponse>;
  updateChannel(channelId: string, req: UpdateChannelRequest): Promise<Channel>;
  listMediaNodes(): Promise<MediaNodeListResponse>;
  getMediaNode(id: string): Promise<MediaNode>;
  createMediaNode(req: CreateMediaNodeRequest): Promise<MediaNode>;
  updateMediaNode(
    id: string,
    req: UpdateMediaNodeRequest,
    opts?: { force?: boolean },
  ): Promise<MediaNode>;
  deleteMediaNode(
    id: string,
    opts?: DeleteMediaNodeOptions,
  ): Promise<DeleteMediaNodeResponse>;
  probeMediaNode(id: string): Promise<MediaNodeProbeResponse>;
  listRooms(): Promise<AdminRoomsResponse>;
  listRoomParticipants(roomName: string): Promise<AdminRoomParticipantsResponse>;
  kickParticipant(
    roomName: string,
    identity: string,
    req?: AdminKickRequest,
  ): Promise<AdminModerationResponse>;
  muteParticipant(
    roomName: string,
    identity: string,
    req: AdminMuteRequest,
  ): Promise<AdminModerationResponse>;
  deafenParticipant(
    roomName: string,
    identity: string,
    req: AdminDeafenRequest,
  ): Promise<AdminModerationResponse>;
  moveParticipant(
    roomName: string,
    identity: string,
    req: AdminMoveRequest,
  ): Promise<AdminModerationResponse>;
  listEgress(options?: { roomName?: string; active?: boolean }): Promise<AdminEgressListResponse>;
  startEgress(roomName: string, req: AdminStartEgressRequest): Promise<AdminEgressActionResponse>;
  stopEgress(egressId: string): Promise<AdminEgressActionResponse>;
  listIngress(options?: { roomName?: string }): Promise<AdminIngressListResponse>;
  createIngress(req: AdminCreateIngressRequest): Promise<IngressSnapshot>;
  deleteIngress(ingressId: string): Promise<IngressSnapshot>;
  listLiveStreams(options?: { channelId?: string; roomName?: string }): Promise<AdminLiveListResponse>;
  listAgentDispatches(channelId: string): Promise<AdminAgentDispatchListResponse>;
  createAgentDispatch(
    channelId: string,
    req: AdminCreateAgentDispatchRequest,
  ): Promise<AgentDispatchSnapshot>;
  deleteAgentDispatch(
    channelId: string,
    dispatchId: string,
  ): Promise<AdminDeleteAgentDispatchResponse>;
  listRoles(): Promise<RBACRoleListResponse>;
  createRole(req: CreateRBACRoleRequest): Promise<RBACRole>;
  updateRole(
    roleId: string,
    req: UpdateRBACRoleRequest,
    expectedVersion?: number,
  ): Promise<RBACRoleMutationResponse>;
  deleteRole(roleId: string, expectedVersion?: number): Promise<DeleteRBACRoleResponse>;
  getChannelRoleOverrides(channelId: string): Promise<ChannelRoleOverridesResponse>;
  putChannelRoleOverrides(
    channelId: string,
    req: PutChannelRoleOverridesRequest,
    expectedVersion?: number,
  ): Promise<PutChannelRoleOverridesResponse>;
  listUsers(query?: RegisteredUserListQuery): Promise<RegisteredUserListResponse>;
  createUser(req: CreateRegisteredUserRequest): Promise<RegisteredUser>;
  updateUser(
    userId: string,
    req: UpdateRegisteredUserRequest,
    expectedVersion?: number,
  ): Promise<RegisteredUserMutationResponse>;
  deleteUser(
    userId: string,
    expectedVersion?: number,
    reason?: string,
  ): Promise<DeleteRegisteredUserResponse>;
  resetUserBio(
    userId: string,
    req?: AdminResetUserBioRequest,
  ): Promise<AdminResetUserBioResponse>;
  getAttachmentStats(): Promise<AdminAttachmentStatsResponse>;
  deleteAttachment(id: string, reason?: string): Promise<AdminDeleteAttachmentResponse>;
  getRetentionPolicy(): Promise<AdminRetentionPolicyResponse>;
  updateRetentionPolicy(req: AdminUpdateRetentionPolicyRequest): Promise<AdminRetentionPolicyResponse>;
  triggerRetentionSweep(): Promise<AdminRetentionSweepStats>;
  listInvites(includeRevoked?: boolean): Promise<AdminInviteListResponse>;
  createInvite(req: AdminCreateInviteRequest): Promise<AdminCreateInviteResponse>;
  updateInvite(
    id: string,
    req: AdminUpdateInviteRequest,
    expectedVersion?: number,
  ): Promise<AdminInvite>;
  revokeInvite(id: string, expectedVersion?: number): Promise<AdminInvite>;
  deleteInvite(id: string, expectedVersion?: number): Promise<void>;
  getChannelACL(
    channelId: string,
    opts?: { identity?: string; role?: string },
  ): Promise<ChannelACLResponse>;
  putChannelACL(
    channelId: string,
    req: PutChannelACLRequest,
    expectedVersion?: number,
  ): Promise<PutChannelACLResponse>;
  getParticipantStats(roomName: string, identity: string): Promise<ParticipantStatsSnapshot>;
  updateRoomMetadata(
    roomName: string,
    req: AdminUpdateRoomMetadataRequest,
  ): Promise<AdminRoomMetadataResponse>;
  updateParticipantSubscriptions(
    roomName: string,
    identity: string,
    req: AdminUpdateSubscriptionsRequest,
  ): Promise<AdminUpdateSubscriptionsResponse>;
  mintAdminChannelToken(
    channelId: string,
    req: AdminCreateTokenRequest,
  ): Promise<AdminJoinTokenResponse>;
  setBearerToken(token: string | null): void;
  setCsrfToken(token: string | null): void;
  getAuthState(): AuthState;
  onUnauthorized(listener: (() => void) | null): void;
}

export interface HttpOpsAPIClientOptions {
  baseUrl?: string;
  fetchImpl?: typeof fetch;
  bearerToken?: string | null;
  csrfToken?: string | null;
  onUnauthorized?: () => void;
}

const MUTATING_METHODS = new Set(["POST", "PUT", "PATCH", "DELETE"]);

function normalizeBaseUrl(raw?: string): string {
  const trimmed = (raw ?? "").trim();
  if (!trimmed) return "";
  if (trimmed.includes("?") || trimmed.includes("#")) {
    throw new Error("baseUrl must not contain query strings or fragments");
  }
  if (/^https?:\/\/[^/]*@/.test(trimmed)) {
    throw new Error("baseUrl must not embed credentials");
  }
  return trimmed.replace(/\/+$/, "");
}

function parseRetryAfter(value: string | null): number | undefined {
  if (!value) return undefined;
  const trimmed = value.trim();
  if (!/^\d+$/.test(trimmed)) return undefined;
  const parsed = Number.parseInt(trimmed, 10);
  return Number.isFinite(parsed) && parsed > 0 ? parsed : undefined;
}

function isErrorEnvelope(value: unknown): value is ErrorResponse {
  if (!value || typeof value !== "object") return false;
  const record = value as Record<string, unknown>;
  if (!record.error || typeof record.error !== "object") return false;
  const detail = record.error as Record<string, unknown>;
  return typeof detail.code === "string" && typeof detail.message === "string";
}

export class HttpOpsAPIClient implements OpsAPIClient {
  #baseUrl: string;
  #fetchImpl: typeof fetch;
  #bearerToken: string | null;
  #csrfToken: string | null;
  #unauthorizedListener: (() => void) | null;

  constructor(options: HttpOpsAPIClientOptions = {}) {
    this.#baseUrl = normalizeBaseUrl(options.baseUrl);
    this.#fetchImpl = options.fetchImpl ?? globalThis.fetch.bind(globalThis);
    this.#bearerToken = normalizeToken(options.bearerToken);
    this.#csrfToken = normalizeToken(options.csrfToken);
    this.#unauthorizedListener = options.onUnauthorized ?? null;
  }

  setBearerToken(token: string | null): void {
    this.#bearerToken = normalizeToken(token);
    if (this.#bearerToken) {
      this.#csrfToken = null;
    }
  }

  setCsrfToken(token: string | null): void {
    this.#csrfToken = normalizeToken(token);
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
    const trimmed = token.trim();
    if (!trimmed) {
      throw new OpsAPIError(400, "invalid_request", "Token is required");
    }
    this.#bearerToken = null;
    const session = await this.#request<AdminSessionResponse>("POST", "/api/v1/admin/auth/login", {
      body: { token: trimmed },
      notifyOnUnauthorized: false,
      skipCsrf: true,
    });
    if (session.auth_method === "session" && session.csrf_token) {
      this.#csrfToken = session.csrf_token;
    }
    return session;
  }

  async logout(): Promise<void> {
    try {
      await this.#request<void>("POST", "/api/v1/admin/auth/logout", {
        allowNoContent: true,
        notifyOnUnauthorized: false,
      });
    } finally {
      this.#csrfToken = null;
      this.#bearerToken = null;
    }
  }

  async getSession(): Promise<AdminSessionResponse> {
    const session = await this.#request<AdminSessionResponse>("GET", "/api/v1/admin/auth/me");
    if (session.auth_method === "session" && session.csrf_token) {
      this.#csrfToken = session.csrf_token;
    }
    return session;
  }

  getOverview(): Promise<AdminOverviewResponse> {
    return this.#request<AdminOverviewResponse>("GET", "/api/v1/admin/overview");
  }

  getConfig(): Promise<AdminConfigResponse> {
    return this.#request<AdminConfigResponse>("GET", "/api/v1/admin/config");
  }

  getReadiness(): Promise<ReadinessResponse> {
    return this.#request<ReadinessResponse>("GET", "/readyz", {
      allowStatuses: [503],
    });
  }

  getWebhookDiagnostics(): Promise<WebhookDiagnosticsResponse> {
    return this.#request<WebhookDiagnosticsResponse>("GET", "/api/v1/admin/webhooks/diagnostics");
  }

  getMCPDiagnostics(): Promise<MCPDiagnosticsResponse> {
    return this.#request<MCPDiagnosticsResponse>("GET", "/api/v1/admin/mcp/diagnostics");
  }

  listAudit(query: AuditQueryParams = {}): Promise<AuditPageResponse> {
    const params = new URLSearchParams();
    if (query.actor?.trim()) params.set("actor", query.actor.trim());
    if (query.action?.trim()) params.set("action", query.action.trim());
    if (query.target?.trim()) params.set("target", query.target.trim());
    if (query.since?.trim()) params.set("since", query.since.trim());
    if (query.until?.trim()) params.set("until", query.until.trim());
    if (query.cursor?.trim()) params.set("cursor", query.cursor.trim());
    if (query.limit !== undefined && Number.isFinite(query.limit) && query.limit > 0) {
      params.set("limit", String(Math.min(200, Math.floor(query.limit))));
    }
    return this.#request<AuditPageResponse>("GET", "/api/v1/admin/audit", { query: params });
  }

  subscribeEvents(options: EventStreamCallbacks): EventStreamSubscription {
    const streamPath = buildEventsStreamPath(options.types);
    return runFetchEventStream({
      ...options,
      url: `${this.#baseUrl}${streamPath}`,
      fetchImpl: this.#fetchImpl,
      bearerToken: this.#bearerToken,
      onUnauthorized: () => {
        this.#csrfToken = null;
        this.#bearerToken = null;
        this.#unauthorizedListener?.();
      },
    });
  }

  listBans(options: { includeExpired?: boolean } = {}): Promise<AdminBanListResponse> {
    const params = new URLSearchParams();
    if (options.includeExpired) params.set("include_expired", "true");
    return this.#request<AdminBanListResponse>("GET", "/api/v1/admin/bans", { query: params });
  }

  getBan(id: string): Promise<AdminBan> {
    return this.#request<AdminBan>("GET", `/api/v1/admin/bans/${encodeURIComponent(id)}`);
  }

  createBan(req: AdminCreateBanRequest): Promise<AdminBan> {
    return this.#request<AdminBan>("POST", "/api/v1/admin/bans", { body: req });
  }

  updateBan(id: string, req: AdminUpdateBanRequest, expectedVersion?: number): Promise<AdminBan> {
    return this.#request<AdminBan>("PATCH", `/api/v1/admin/bans/${encodeURIComponent(id)}`, {
      body: req,
      ifMatchVersion: expectedVersion ?? req.version,
    });
  }

  deleteBan(id: string, expectedVersion?: number): Promise<void> {
    const params = new URLSearchParams();
    if (expectedVersion !== undefined && expectedVersion > 0) {
      params.set("version", String(expectedVersion));
    }
    return this.#request<void>("DELETE", `/api/v1/admin/bans/${encodeURIComponent(id)}`, {
      allowNoContent: true,
      ifMatchVersion: expectedVersion,
      query: params,
    });
  }

  getAllowlist(): Promise<AdminAllowlistState> {
    return this.#request<AdminAllowlistState>("GET", "/api/v1/admin/allowlist");
  }

  setAllowlistMode(
    req: AdminSetAllowlistModeRequest,
    expectedVersion?: number,
  ): Promise<AdminAllowlistState> {
    return this.#request<AdminAllowlistState>("PUT", "/api/v1/admin/allowlist", {
      body: req,
      ifMatchVersion: expectedVersion ?? req.version,
    });
  }

  upsertAllowlistEntry(
    identity: string,
    req: AdminUpsertAllowlistEntryRequest,
    expectedVersion?: number,
  ): Promise<AdminAllowlistEntryResponse> {
    return this.#request<AdminAllowlistEntryResponse>(
      "POST",
      `/api/v1/admin/allowlist/${encodeURIComponent(identity)}`,
      {
        body: req,
        ifMatchVersion: expectedVersion ?? req.version,
      },
    );
  }

  deleteAllowlistEntry(identity: string, expectedVersion?: number): Promise<void> {
    const params = new URLSearchParams();
    if (expectedVersion !== undefined && expectedVersion > 0) {
      params.set("version", String(expectedVersion));
    }
    return this.#request<void>(
      "DELETE",
      `/api/v1/admin/allowlist/${encodeURIComponent(identity)}`,
      {
        allowNoContent: true,
        ifMatchVersion: expectedVersion,
        query: params,
      },
    );
  }

  listChannels(): Promise<ChannelListResponse> {
    return this.#request<ChannelListResponse>("GET", "/api/v1/channels");
  }

  updateChannel(channelId: string, req: UpdateChannelRequest): Promise<Channel> {
    const id = encodeSegment(channelId, "channelId");
    return this.#request<Channel>("PATCH", `/api/v1/admin/channels/${id}`, { body: req });
  }

  listMediaNodes(): Promise<MediaNodeListResponse> {
    return this.#request<MediaNodeListResponse>("GET", "/api/v1/admin/nodes");
  }

  getMediaNode(id: string): Promise<MediaNode> {
    const nodeId = encodeSegment(id, "nodeId");
    return this.#request<MediaNode>("GET", `/api/v1/admin/nodes/${nodeId}`);
  }

  createMediaNode(req: CreateMediaNodeRequest): Promise<MediaNode> {
    return this.#request<MediaNode>("POST", "/api/v1/admin/nodes", { body: req });
  }

  updateMediaNode(
    id: string,
    req: UpdateMediaNodeRequest,
    opts: { force?: boolean } = {},
  ): Promise<MediaNode> {
    const nodeId = encodeSegment(id, "nodeId");
    const query = new URLSearchParams();
    if (opts.force) {
      query.set("force", "true");
    }
    return this.#request<MediaNode>("PATCH", `/api/v1/admin/nodes/${nodeId}`, {
      body: req,
      query,
    });
  }

  deleteMediaNode(
    id: string,
    opts: DeleteMediaNodeOptions = {},
  ): Promise<DeleteMediaNodeResponse> {
    const nodeId = encodeSegment(id, "nodeId");
    const query = new URLSearchParams();
    if (opts.reassign_to?.trim()) {
      query.set("reassign_to", opts.reassign_to.trim());
    }
    if (opts.force) {
      query.set("force", "true");
    }
    return this.#request<DeleteMediaNodeResponse>("DELETE", `/api/v1/admin/nodes/${nodeId}`, {
      query,
    });
  }

  probeMediaNode(id: string): Promise<MediaNodeProbeResponse> {
    const nodeId = encodeSegment(id, "nodeId");
    return this.#request<MediaNodeProbeResponse>("POST", `/api/v1/admin/nodes/${nodeId}/probe`);
  }

  listRooms(): Promise<AdminRoomsResponse> {
    return this.#request<AdminRoomsResponse>("GET", "/api/v1/admin/rooms");
  }

  listRoomParticipants(roomName: string): Promise<AdminRoomParticipantsResponse> {
    const room = encodeSegment(roomName, "roomName");
    return this.#request<AdminRoomParticipantsResponse>(
      "GET",
      `/api/v1/admin/rooms/${room}/participants`,
    );
  }

  kickParticipant(
    roomName: string,
    identity: string,
    req: AdminKickRequest = {},
  ): Promise<AdminModerationResponse> {
    const room = encodeSegment(roomName, "roomName");
    const user = encodeSegment(identity, "identity");
    return this.#request<AdminModerationResponse>(
      "POST",
      `/api/v1/admin/rooms/${room}/participants/${user}/kick`,
      { body: req },
    );
  }

  muteParticipant(
    roomName: string,
    identity: string,
    req: AdminMuteRequest,
  ): Promise<AdminModerationResponse> {
    const room = encodeSegment(roomName, "roomName");
    const user = encodeSegment(identity, "identity");
    return this.#request<AdminModerationResponse>(
      "POST",
      `/api/v1/admin/rooms/${room}/participants/${user}/mute`,
      { body: req },
    );
  }

  deafenParticipant(
    roomName: string,
    identity: string,
    req: AdminDeafenRequest,
  ): Promise<AdminModerationResponse> {
    const room = encodeSegment(roomName, "roomName");
    const user = encodeSegment(identity, "identity");
    return this.#request<AdminModerationResponse>(
      "POST",
      `/api/v1/admin/rooms/${room}/participants/${user}/deafen`,
      { body: req },
    );
  }

  moveParticipant(
    roomName: string,
    identity: string,
    req: AdminMoveRequest,
  ): Promise<AdminModerationResponse> {
    const room = encodeSegment(roomName, "roomName");
    const user = encodeSegment(identity, "identity");
    return this.#request<AdminModerationResponse>(
      "POST",
      `/api/v1/admin/rooms/${room}/participants/${user}/move`,
      { body: req },
    );
  }

  listEgress(options: { roomName?: string; active?: boolean } = {}): Promise<AdminEgressListResponse> {
    const query = new URLSearchParams();
    if (options.roomName?.trim()) {
      query.set("room_name", options.roomName.trim());
    }
    if (options.active !== undefined) {
      query.set("active", options.active ? "true" : "false");
    }
    return this.#request<AdminEgressListResponse>("GET", "/api/v1/admin/egress", { query });
  }

  startEgress(roomName: string, req: AdminStartEgressRequest): Promise<AdminEgressActionResponse> {
    const room = encodeSegment(roomName, "roomName");
    return this.#request<AdminEgressActionResponse>(
      "POST",
      `/api/v1/admin/rooms/${room}/egress/start`,
      { body: req },
    );
  }

  stopEgress(egressId: string): Promise<AdminEgressActionResponse> {
    const id = encodeSegment(egressId, "egressId");
    return this.#request<AdminEgressActionResponse>("POST", `/api/v1/admin/egress/${id}/stop`);
  }

  listIngress(options: { roomName?: string } = {}): Promise<AdminIngressListResponse> {
    const query = new URLSearchParams();
    if (options.roomName?.trim()) {
      query.set("room_name", options.roomName.trim());
    }
    return this.#request<AdminIngressListResponse>("GET", "/api/v1/admin/ingress", { query });
  }

  createIngress(req: AdminCreateIngressRequest): Promise<IngressSnapshot> {
    return this.#request<IngressSnapshot>("POST", "/api/v1/admin/ingress", { body: req });
  }

  deleteIngress(ingressId: string): Promise<IngressSnapshot> {
    const id = encodeSegment(ingressId, "ingressId");
    return this.#request<IngressSnapshot>("DELETE", `/api/v1/admin/ingress/${id}`);
  }

  listLiveStreams(
    options: { channelId?: string; roomName?: string } = {},
  ): Promise<AdminLiveListResponse> {
    const query = new URLSearchParams();
    if (options.channelId?.trim()) {
      query.set("channel_id", options.channelId.trim());
    }
    if (options.roomName?.trim()) {
      query.set("room_name", options.roomName.trim());
    }
    return this.#request<AdminLiveListResponse>("GET", "/api/v1/admin/live", { query });
  }

  listAgentDispatches(channelId: string): Promise<AdminAgentDispatchListResponse> {
    const id = encodeSegment(channelId, "channelId");
    return this.#request<AdminAgentDispatchListResponse>(
      "GET",
      `/api/v1/admin/channels/${id}/agents`,
    );
  }

  createAgentDispatch(
    channelId: string,
    req: AdminCreateAgentDispatchRequest,
  ): Promise<AgentDispatchSnapshot> {
    const id = encodeSegment(channelId, "channelId");
    return this.#request<AgentDispatchSnapshot>(
      "POST",
      `/api/v1/admin/channels/${id}/agents`,
      { body: req },
    );
  }

  deleteAgentDispatch(
    channelId: string,
    dispatchId: string,
  ): Promise<AdminDeleteAgentDispatchResponse> {
    const id = encodeSegment(channelId, "channelId");
    const disp = encodeSegment(dispatchId, "dispatchId");
    return this.#request<AdminDeleteAgentDispatchResponse>(
      "DELETE",
      `/api/v1/admin/channels/${id}/agents/${disp}`,
    );
  }

  listRoles(): Promise<RBACRoleListResponse> {
    return this.#request<RBACRoleListResponse>("GET", "/api/v1/admin/roles");
  }

  createRole(req: CreateRBACRoleRequest): Promise<RBACRole> {
    return this.#request<RBACRole>("POST", "/api/v1/admin/roles", { body: req });
  }

  updateRole(
    roleId: string,
    req: UpdateRBACRoleRequest,
    expectedVersion?: number,
  ): Promise<RBACRoleMutationResponse> {
    const id = encodeSegment(roleId, "roleId");
    return this.#request<RBACRoleMutationResponse>("PATCH", `/api/v1/admin/roles/${id}`, {
      body: req,
      ifMatchVersion: expectedVersion ?? req.version,
    });
  }

  deleteRole(roleId: string, expectedVersion?: number): Promise<DeleteRBACRoleResponse> {
    const id = encodeSegment(roleId, "roleId");
    const query = new URLSearchParams();
    if (expectedVersion && expectedVersion > 0) {
      query.set("version", String(Math.floor(expectedVersion)));
    }
    return this.#request<DeleteRBACRoleResponse>("DELETE", `/api/v1/admin/roles/${id}`, {
      query: query.size > 0 ? query : undefined,
      ifMatchVersion: expectedVersion,
    });
  }

  getChannelRoleOverrides(channelId: string): Promise<ChannelRoleOverridesResponse> {
    const id = encodeSegment(channelId, "channelId");
    return this.#request<ChannelRoleOverridesResponse>(
      "GET",
      `/api/v1/admin/channels/${id}/role-overrides`,
    );
  }

  putChannelRoleOverrides(
    channelId: string,
    req: PutChannelRoleOverridesRequest,
    expectedVersion?: number,
  ): Promise<PutChannelRoleOverridesResponse> {
    const id = encodeSegment(channelId, "channelId");
    return this.#request<PutChannelRoleOverridesResponse>(
      "PUT",
      `/api/v1/admin/channels/${id}/role-overrides`,
      {
        body: req,
        ifMatchVersion: expectedVersion ?? req.version,
      },
    );
  }

  listUsers(query?: RegisteredUserListQuery): Promise<RegisteredUserListResponse> {
    const params = new URLSearchParams();
    if (query?.q?.trim()) params.set("q", query.q.trim());
    if (query?.role?.trim()) params.set("role", query.role.trim());
    if (query?.status) params.set("status", query.status);
    if (query?.limit && query.limit > 0) params.set("limit", String(Math.floor(query.limit)));
    if (query?.offset && query.offset > 0) params.set("offset", String(Math.floor(query.offset)));
    return this.#request<RegisteredUserListResponse>("GET", "/api/v1/admin/users", {
      query: params.size > 0 ? params : undefined,
    });
  }

  createUser(req: CreateRegisteredUserRequest): Promise<RegisteredUser> {
    return this.#request<RegisteredUser>("POST", "/api/v1/admin/users", { body: req });
  }

  updateUser(
    userId: string,
    req: UpdateRegisteredUserRequest,
    expectedVersion?: number,
  ): Promise<RegisteredUserMutationResponse> {
    const id = encodeSegment(userId, "userId");
    return this.#request<RegisteredUserMutationResponse>("PATCH", `/api/v1/admin/users/${id}`, {
      body: req,
      ifMatchVersion: expectedVersion ?? req.version,
    });
  }

  deleteUser(
    userId: string,
    expectedVersion?: number,
    reason?: string,
  ): Promise<DeleteRegisteredUserResponse> {
    const id = encodeSegment(userId, "userId");
    const query = new URLSearchParams();
    if (expectedVersion && expectedVersion > 0) {
      query.set("version", String(Math.floor(expectedVersion)));
    }
    const body = reason?.trim() ? { reason: reason.trim() } : undefined;
    return this.#request<DeleteRegisteredUserResponse>("DELETE", `/api/v1/admin/users/${id}`, {
      body,
      query: query.size > 0 ? query : undefined,
      ifMatchVersion: expectedVersion,
    });
  }

  resetUserBio(
    userId: string,
    req?: AdminResetUserBioRequest,
  ): Promise<AdminResetUserBioResponse> {
    const id = encodeSegment(userId, "userId");
    const body = req?.reason?.trim() ? { reason: req.reason.trim() } : undefined;
    return this.#request<AdminResetUserBioResponse>("DELETE", `/api/v1/admin/users/${id}/bio`, {
      body,
    });
  }

  getAttachmentStats(): Promise<AdminAttachmentStatsResponse> {
    return this.#request<AdminAttachmentStatsResponse>("GET", "/api/v1/admin/attachments/stats");
  }

  deleteAttachment(id: string, reason?: string): Promise<AdminDeleteAttachmentResponse> {
    const encodedId = encodeSegment(id, "attachmentId");
    const body = reason?.trim() ? { reason: reason.trim() } : undefined;
    return this.#request<AdminDeleteAttachmentResponse>(
      "DELETE",
      `/api/v1/admin/attachments/${encodedId}`,
      { body },
    );
  }

  getRetentionPolicy(): Promise<AdminRetentionPolicyResponse> {
    return this.#request<AdminRetentionPolicyResponse>("GET", "/api/v1/admin/retention");
  }

  updateRetentionPolicy(req: AdminUpdateRetentionPolicyRequest): Promise<AdminRetentionPolicyResponse> {
    return this.#request<AdminRetentionPolicyResponse>("PATCH", "/api/v1/admin/retention", {
      body: req,
    });
  }

  triggerRetentionSweep(): Promise<AdminRetentionSweepStats> {
    return this.#request<AdminRetentionSweepStats>("POST", "/api/v1/admin/retention/sweep");
  }

  listInvites(includeRevoked = true): Promise<AdminInviteListResponse> {
    const query = new URLSearchParams();
    query.set("include_revoked", includeRevoked ? "true" : "false");
    return this.#request<AdminInviteListResponse>("GET", "/api/v1/admin/invites", { query });
  }

  createInvite(req: AdminCreateInviteRequest): Promise<AdminCreateInviteResponse> {
    return this.#request<AdminCreateInviteResponse>("POST", "/api/v1/admin/invites", {
      body: req,
    });
  }

  updateInvite(
    id: string,
    req: AdminUpdateInviteRequest,
    expectedVersion?: number,
  ): Promise<AdminInvite> {
    const invId = encodeSegment(id, "inviteId");
    return this.#request<AdminInvite>("PATCH", `/api/v1/admin/invites/${invId}`, {
      body: req,
      ifMatchVersion: expectedVersion ?? req.version,
    });
  }

  revokeInvite(id: string, expectedVersion?: number): Promise<AdminInvite> {
    const invId = encodeSegment(id, "inviteId");
    const query = new URLSearchParams();
    if (expectedVersion && expectedVersion > 0) {
      query.set("version", String(Math.floor(expectedVersion)));
    }
    return this.#request<AdminInvite>("POST", `/api/v1/admin/invites/${invId}/revoke`, {
      query: query.size > 0 ? query : undefined,
      ifMatchVersion: expectedVersion,
    });
  }

  deleteInvite(id: string, expectedVersion?: number): Promise<void> {
    const invId = encodeSegment(id, "inviteId");
    const query = new URLSearchParams();
    if (expectedVersion && expectedVersion > 0) {
      query.set("version", String(Math.floor(expectedVersion)));
    }
    return this.#request<void>("DELETE", `/api/v1/admin/invites/${invId}`, {
      allowNoContent: true,
      query: query.size > 0 ? query : undefined,
      ifMatchVersion: expectedVersion,
    });
  }

  getChannelACL(
    channelId: string,
    opts?: { identity?: string; role?: string },
  ): Promise<ChannelACLResponse> {
    const id = encodeSegment(channelId, "channelId");
    const query = new URLSearchParams();
    if (opts?.identity?.trim()) query.set("identity", opts.identity.trim());
    if (opts?.role?.trim()) query.set("role", opts.role.trim());
    return this.#request<ChannelACLResponse>("GET", `/api/v1/admin/channels/${id}/acl`, {
      query: query.size > 0 ? query : undefined,
    });
  }

  putChannelACL(
    channelId: string,
    req: PutChannelACLRequest,
    expectedVersion?: number,
  ): Promise<PutChannelACLResponse> {
    const id = encodeSegment(channelId, "channelId");
    return this.#request<PutChannelACLResponse>("PUT", `/api/v1/admin/channels/${id}/acl`, {
      body: req,
      ifMatchVersion: expectedVersion ?? req.version,
    });
  }

  getParticipantStats(roomName: string, identity: string): Promise<ParticipantStatsSnapshot> {
    const room = encodeSegment(roomName, "roomName");
    const user = encodeSegment(identity, "identity");
    return this.#request<ParticipantStatsSnapshot>(
      "GET",
      `/api/v1/admin/rooms/${room}/participants/${user}/stats`,
    );
  }

  updateRoomMetadata(
    roomName: string,
    req: AdminUpdateRoomMetadataRequest,
  ): Promise<AdminRoomMetadataResponse> {
    const room = encodeSegment(roomName, "roomName");
    return this.#request<AdminRoomMetadataResponse>(
      "PUT",
      `/api/v1/admin/rooms/${room}/metadata`,
      { body: req },
    );
  }

  updateParticipantSubscriptions(
    roomName: string,
    identity: string,
    req: AdminUpdateSubscriptionsRequest,
  ): Promise<AdminUpdateSubscriptionsResponse> {
    const room = encodeSegment(roomName, "roomName");
    const user = encodeSegment(identity, "identity");
    return this.#request<AdminUpdateSubscriptionsResponse>(
      "POST",
      `/api/v1/admin/rooms/${room}/participants/${user}/subscriptions`,
      { body: req },
    );
  }

  mintAdminChannelToken(
    channelId: string,
    req: AdminCreateTokenRequest,
  ): Promise<AdminJoinTokenResponse> {
    const id = encodeSegment(channelId, "channelId");
    return this.#request<AdminJoinTokenResponse>(
      "POST",
      `/api/v1/admin/channels/${id}/token`,
      { body: req },
    );
  }

  async #request<T>(
    method: string,
    path: string,
    options: {
      body?: unknown;
      allowNoContent?: boolean;
      allowStatuses?: number[];
      notifyOnUnauthorized?: boolean;
      skipCsrf?: boolean;
      query?: URLSearchParams;
      ifMatchVersion?: number;
    } = {},
  ): Promise<T> {
    if (path.includes("?") || path.includes("#")) {
      throw new Error("request path must not contain query strings or fragments");
    }

    const headers = new Headers();
    headers.set("Accept", "application/json");

    if (options.ifMatchVersion !== undefined && options.ifMatchVersion > 0) {
      headers.set("If-Match", `"${Math.floor(options.ifMatchVersion)}"`);
    }

    if (this.#bearerToken) {
      headers.set("Authorization", `Bearer ${this.#bearerToken}`);
    } else if (!options.skipCsrf && MUTATING_METHODS.has(method) && this.#csrfToken) {
      headers.set(CSRF_HEADER_NAME, this.#csrfToken);
    }

    const init: RequestInit = {
      method,
      headers,
      credentials: "same-origin",
      cache: "no-store",
    };

    if (options.body !== undefined) {
      headers.set("Content-Type", "application/json");
      init.body = JSON.stringify(options.body);
    }

    let requestUrl = `${this.#baseUrl}${path}`;
    if (options.query) {
      for (const key of options.query.keys()) {
        if (/^(token|auth|authorization|jwt|secret|csrf)$/i.test(key)) {
          throw new Error(`forbidden query parameter: ${key}`);
        }
      }
      const qs = options.query.toString();
      if (qs) requestUrl += `?${qs}`;
    }

    const response = await this.#fetchImpl(requestUrl, init);

    const isAllowedStatus =
      response.ok || (options.allowStatuses?.includes(response.status) ?? false);

    if (!isAllowedStatus) {
      let code = `http_${response.status}`;
      let message = response.statusText || `Request failed with status ${response.status}`;
      try {
        const text = await response.text();
        if (text) {
          const parsed: unknown = JSON.parse(text);
          if (isErrorEnvelope(parsed)) {
            code = parsed.error.code;
            message = parsed.error.message;
          }
        }
      } catch {
        // Keep HTTP fallback message when response body is not JSON.
      }

      if (response.status === 401 && options.notifyOnUnauthorized !== false) {
        this.#csrfToken = null;
        this.#bearerToken = null;
        this.#unauthorizedListener?.();
      }

      throw new OpsAPIError(
        response.status,
        code,
        message,
        parseRetryAfter(response.headers.get("Retry-After")),
      );
    }

    if (options.allowNoContent && response.status === 204) {
      return undefined as T;
    }

    const text = await response.text();
    if (!text) {
      return undefined as T;
    }
    return JSON.parse(text) as T;
  }
}

function normalizeToken(token: string | null | undefined): string | null {
  if (!token) return null;
  const trimmed = token.trim();
  return trimmed.length > 0 ? trimmed : null;
}

function encodeSegment(value: string, label: string): string {
  const trimmed = value.trim();
  if (!trimmed) {
    throw new OpsAPIError(400, "invalid_request", `${label} is required`);
  }
  return encodeURIComponent(trimmed);
}
