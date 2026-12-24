import { OpsAPIError } from "./client.ts";
import type { OpsAPIClient } from "./client.ts";
import type {
  AdminAuthMethod,
  AdminConfigResponse,
  AdminOverviewResponse,
  AdminRole,
  AdminSessionResponse,
  AuthState,
  DashboardSparklines,
  MockScenario,
  ReadinessResponse,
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

export class MockOpsAPIClient implements OpsAPIClient {
  #scenario: MockScenario;
  #role: AdminRole;
  #authMethod: AdminAuthMethod;
  #bearerToken: string | null = null;
  #csrfToken: string | null = null;
  #unauthorizedListener: (() => void) | null;

  constructor(options: MockOpsAPIClientOptions = {}) {
    this.#scenario = options.scenario ?? "healthy";
    this.#role = options.role ?? "admin";
    this.#authMethod = options.authMethod ?? "session";
    this.#unauthorizedListener = options.onUnauthorized ?? null;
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
