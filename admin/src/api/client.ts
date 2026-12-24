import type {
  AdminConfigResponse,
  AdminOverviewResponse,
  AdminRole,
  AdminSessionResponse,
  AuthState,
  ErrorResponse,
  ReadinessResponse,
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

  async #request<T>(
    method: string,
    path: string,
    options: {
      body?: unknown;
      allowNoContent?: boolean;
      allowStatuses?: number[];
      notifyOnUnauthorized?: boolean;
      skipCsrf?: boolean;
    } = {},
  ): Promise<T> {
    if (path.includes("?") || path.includes("#")) {
      throw new Error("request path must not contain query strings or fragments");
    }

    const headers = new Headers();
    headers.set("Accept", "application/json");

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

    const response = await this.#fetchImpl(`${this.#baseUrl}${path}`, init);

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
