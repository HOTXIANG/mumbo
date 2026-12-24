import { OpsAPIError, hasRole } from "./client.ts";
import type { OpsAPIClient } from "./client.ts";
import type {
  AdminAuthMethod,
  AdminConfigResponse,
  AdminDeafenRequest,
  AdminKickRequest,
  AdminModerationResponse,
  AdminMoveRequest,
  AdminMuteRequest,
  AdminOverviewResponse,
  AdminParticipantSummary,
  AdminRole,
  AdminRoomParticipantsResponse,
  AdminRoomSummary,
  AdminRoomsResponse,
  AdminSessionResponse,
  AuthState,
  Channel,
  ChannelListResponse,
  DashboardSparklines,
  MockScenario,
  PresenceFreshnessSource,
  ReadinessResponse,
  UpdateChannelRequest,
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
    token_ttl_seconds: { value: 3600, source: "default" },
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
    mcp_auth_token: {
      configured: !securityWarning,
      redacted: true,
      source: securityWarning ? "default" : "env",
    },
    admin_enabled: { value: true, source: "env" },
    admin_listen_addr: { value: "127.0.0.1:8090", source: "env" },
    admin_cookie_secure: { value: !securityWarning, source: securityWarning ? "env" : "default" },
    admin_bootstrap_token: { configured: true, redacted: true, source: "env" },
    trusted_proxies: { value: ["127.0.0.1/32"], source: "env" },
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
      room_name: "mumbo-root",
      created_at: "2026-12-01T00:00:00Z",
    },
    {
      id: "ch-lobby",
      parent_id: "root",
      name: "Lobby",
      description: "Open community voice hangout",
      position: 1,
      max_users: 20,
      room_name: "mumbo-ch-lobby",
      created_at: "2026-12-01T00:05:00Z",
    },
    {
      id: "ch-ops",
      parent_id: "root",
      name: "Operations",
      description: "Incident response and engineering coordination",
      position: 2,
      max_users: 10,
      room_name: "mumbo-ch-ops",
      created_at: "2026-12-01T00:10:00Z",
    },
    {
      id: "ch-ops-warroom",
      parent_id: "ch-ops",
      name: "War Room",
      description: "High-priority incident bridge (capacity capped)",
      position: 0,
      max_users: 2,
      room_name: "mumbo-ch-ops-warroom",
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

export class MockOpsAPIClient implements OpsAPIClient {
  #scenario: MockScenario;
  #role: AdminRole;
  #authMethod: AdminAuthMethod;
  #bearerToken: string | null = null;
  #csrfToken: string | null = null;
  #unauthorizedListener: (() => void) | null;
  #channels: Channel[];
  #participantsByRoom: Record<string, AdminParticipantSummary[]>;

  constructor(options: MockOpsAPIClientOptions = {}) {
    this.#scenario = options.scenario ?? "healthy";
    this.#role = options.role ?? "admin";
    this.#authMethod = options.authMethod ?? "session";
    this.#unauthorizedListener = options.onUnauthorized ?? null;
    this.#channels = buildInitialChannels();
    this.#participantsByRoom = buildInitialParticipants();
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
    return clone(buildConfig(this.#scenario));
  }

  async getReadiness(): Promise<ReadinessResponse> {
    return clone(buildReadiness(this.#scenario));
  }

  async getWebhookDiagnostics(): Promise<WebhookDiagnosticsResponse> {
    this.#assertAuthorized();
    return clone(buildWebhookDiagnostics(this.#scenario));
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
