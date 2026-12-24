import assert from "node:assert/strict";
import { test } from "node:test";

import {
  CSRF_HEADER_NAME,
  HttpOpsAPIClient,
  OpsAPIError,
  hasRole,
} from "../src/api/client.ts";
import {
  MOCK_CSRF_TOKEN,
  MOCK_DEMO_TOKEN,
  MOCK_REFERENCE_MS,
  MockOpsAPIClient,
  getMockSparklines,
} from "../src/api/mock.ts";
import { canAccessRoute, parseRoute, routeHref } from "../src/app/routeUtils.ts";
import { buildSparklinePath } from "../src/features/dashboard/sparklinePath.ts";
import { deriveSecurityWarnings } from "../src/features/dashboard/warnings.ts";
import { MESSAGES, t } from "../src/i18n/messages.ts";

interface RecordedRequest {
  url: string;
  method: string;
  credentials: RequestCredentials | undefined;
  headers: Headers;
  body: string | undefined;
}

function makeJsonResponse(body: unknown, status = 200, headers?: Record<string, string>): Response {
  return new Response(body === undefined ? null : JSON.stringify(body), {
    status,
    headers: {
      "Content-Type": "application/json",
      ...headers,
    },
  });
}

test("HttpOpsAPIClient uses cookie credentials + X-CSRF-Token on mutating requests", async () => {
  const requests: RecordedRequest[] = [];
  const fetchImpl: typeof fetch = async (input, init) => {
    const url = typeof input === "string" ? input : input.toString();
    const headers = new Headers(init?.headers);
    requests.push({
      url,
      method: init?.method ?? "GET",
      credentials: init?.credentials,
      headers,
      body: typeof init?.body === "string" ? init.body : undefined,
    });
    if (url.endsWith("/api/v1/admin/auth/login")) {
      return makeJsonResponse({
        subject: "bootstrap-admin",
        role: "admin",
        auth_method: "session",
        csrf_token: "csrf-abc-123",
      });
    }
    if (url.endsWith("/api/v1/admin/auth/logout")) {
      return new Response(null, { status: 204 });
    }
    return makeJsonResponse({ status: "ok", ready: true, checked_at: "2026-12-24T12:00:00Z", components: {} });
  };

  const client = new HttpOpsAPIClient({ fetchImpl });
  const session = await client.login("bootstrap-secret-value");
  assert.equal(session.auth_method, "session");
  assert.equal(client.getAuthState().hasCsrfToken, true);
  assert.equal(client.getAuthState().hasBearerToken, false);

  assert.equal(requests[0].credentials, "same-origin");
  assert.equal(requests[0].headers.get(CSRF_HEADER_NAME), null);

  await client.getReadiness();
  assert.equal(requests[1].method, "GET");
  assert.equal(requests[1].headers.get(CSRF_HEADER_NAME), null);

  await client.logout();
  assert.equal(requests[2].method, "POST");
  assert.equal(requests[2].credentials, "same-origin");
  assert.equal(requests[2].headers.get(CSRF_HEADER_NAME), "csrf-abc-123");
  assert.equal(client.getAuthState().hasCsrfToken, false);
});

test("HttpOpsAPIClient uses in-memory bearer token and omits X-CSRF-Token", async () => {
  const requests: RecordedRequest[] = [];
  const fetchImpl: typeof fetch = async (input, init) => {
    requests.push({
      url: String(input),
      method: init?.method ?? "GET",
      credentials: init?.credentials,
      headers: new Headers(init?.headers),
      body: typeof init?.body === "string" ? init.body : undefined,
    });
    return new Response(null, { status: 204 });
  };

  const client = new HttpOpsAPIClient({ fetchImpl, csrfToken: "stale-csrf" });
  client.setBearerToken("ephemeral-bearer-token");
  assert.equal(client.getAuthState().hasBearerToken, true);
  assert.equal(client.getAuthState().hasCsrfToken, false);

  await client.logout();
  assert.equal(requests[0].headers.get("Authorization"), "Bearer ephemeral-bearer-token");
  assert.equal(requests[0].headers.get(CSRF_HEADER_NAME), null);
  assert.equal(client.getAuthState().hasBearerToken, false);
});

test("HttpOpsAPIClient rejects unsafe baseUrl and handles 401/403/429 errors", async () => {
  assert.throws(() => new HttpOpsAPIClient({ baseUrl: "http://127.0.0.1:8080?token=leak" }));
  assert.throws(() => new HttpOpsAPIClient({ baseUrl: "http://user:pass@127.0.0.1:8080" }));

  let unauthorizedCount = 0;
  let statusToReturn = 401;
  const fetchImpl: typeof fetch = async () => {
    if (statusToReturn === 429) {
      return makeJsonResponse(
        { error: { code: "rate_limited", message: "too many attempts" } },
        429,
        { "Retry-After": "12" },
      );
    }
    return makeJsonResponse(
      { error: { code: `err_${statusToReturn}`, message: `status ${statusToReturn}` } },
      statusToReturn,
    );
  };

  const client = new HttpOpsAPIClient({
    fetchImpl,
    csrfToken: "csrf-1",
    onUnauthorized: () => {
      unauthorizedCount += 1;
    },
  });

  await assert.rejects(
    () => client.getOverview(),
    (err: unknown) => err instanceof OpsAPIError && err.status === 401 && err.code === "err_401",
  );
  assert.equal(unauthorizedCount, 1);
  assert.equal(client.getAuthState().hasCsrfToken, false);

  statusToReturn = 403;
  await assert.rejects(
    () => client.getConfig(),
    (err: unknown) => err instanceof OpsAPIError && err.status === 403 && err.code === "err_403",
  );
  assert.equal(unauthorizedCount, 1);

  statusToReturn = 429;
  await assert.rejects(
    () => client.login("some-token"),
    (err: unknown) =>
      err instanceof OpsAPIError && err.status === 429 && err.retryAfterSeconds === 12,
  );
});

test("HttpOpsAPIClient accepts 503 readiness payload for degraded/not_ready state", async () => {
  const fetchImpl: typeof fetch = async () =>
    makeJsonResponse(
      {
        status: "not_ready",
        ready: false,
        checked_at: "2026-12-24T12:00:00Z",
        components: {
          livekit: { status: "not_ready", ready: false, latency_ms: 2001 },
        },
      },
      503,
    );

  const client = new HttpOpsAPIClient({ fetchImpl });
  const readiness = await client.getReadiness();
  assert.equal(readiness.status, "not_ready");
  assert.equal(readiness.ready, false);
  assert.equal(readiness.components.livekit.latency_ms, 2001);
});

test("MockOpsAPIClient covers healthy, degraded, unconfigured-redis, warnings, 401, and 403", async () => {
  const healthy = new MockOpsAPIClient({ scenario: "healthy" });
  const session = await healthy.login(MOCK_DEMO_TOKEN);
  assert.equal(session.csrf_token, MOCK_CSRF_TOKEN);
  assert.equal(session.role, "admin");
  const healthyOverview = await healthy.getOverview();
  assert.equal(healthyOverview.health.status, "ok");
  assert.equal(healthyOverview.health.components.redis.status, "ok");

  const degraded = new MockOpsAPIClient({ scenario: "degraded-livekit" });
  const degradedOverview = await degraded.getOverview();
  assert.equal(degradedOverview.health.status, "not_ready");
  assert.equal(degradedOverview.health.components.livekit.ready, false);

  const noRedis = new MockOpsAPIClient({ scenario: "unconfigured-redis" });
  const noRedisOverview = await noRedis.getOverview();
  assert.equal(noRedisOverview.health.status, "ok");
  assert.equal(noRedisOverview.health.components.redis.status, "not_configured");
  assert.equal(noRedisOverview.health.components.redis.ready, true);

  let kicked = false;
  const unauth = new MockOpsAPIClient({
    scenario: "unauthorized",
    onUnauthorized: () => {
      kicked = true;
    },
  });
  await assert.rejects(
    () => unauth.getOverview(),
    (err: unknown) => err instanceof OpsAPIError && err.status === 401,
  );
  assert.equal(kicked, true);

  const forbidden = new MockOpsAPIClient({ scenario: "forbidden" });
  await assert.rejects(
    () => forbidden.getConfig(),
    (err: unknown) => err instanceof OpsAPIError && err.status === 403,
  );

  assert.equal(getMockSparklines("healthy").participants.length, 10);
});

test("deriveSecurityWarnings produces accurate warnings for each scenario", async () => {
  const healthyClient = new MockOpsAPIClient({ scenario: "healthy" });
  const healthyWarnings = deriveSecurityWarnings({
    overview: await healthyClient.getOverview(),
    config: await healthyClient.getConfig(),
    webhooks: await healthyClient.getWebhookDiagnostics(),
    nowMs: MOCK_REFERENCE_MS,
  });
  assert.deepEqual(healthyWarnings, []);

  const degradedClient = new MockOpsAPIClient({ scenario: "degraded-livekit" });
  const degradedWarnings = deriveSecurityWarnings({
    overview: await degradedClient.getOverview(),
    config: await degradedClient.getConfig(),
    webhooks: await degradedClient.getWebhookDiagnostics(),
    nowMs: MOCK_REFERENCE_MS,
  });
  assert.deepEqual(
    degradedWarnings.map((w) => w.id),
    ["livekit_not_ready"],
  );
  assert.equal(degradedWarnings[0].severity, "critical");

  const warnClient = new MockOpsAPIClient({ scenario: "security-warnings" });
  const secWarnings = deriveSecurityWarnings({
    overview: await warnClient.getOverview(),
    config: await warnClient.getConfig(),
    webhooks: await warnClient.getWebhookDiagnostics(),
    nowMs: MOCK_REFERENCE_MS,
  });
  const ids = secWarnings.map((w) => w.id);
  assert.ok(ids.includes("mcp_debug_tools_enabled"));
  assert.ok(ids.includes("dev_livekit_key"));
  assert.ok(ids.includes("mcp_auth_disabled"));
  assert.ok(ids.includes("insecure_admin_cookie"));
  assert.ok(ids.includes("webhook_stale"));
  assert.ok(ids.includes("webhook_rejections"));
});

test("buildSparklinePath handles empty, single, flat, and trending series", () => {
  assert.deepEqual(buildSparklinePath([]), { linePath: "", areaPath: "" });

  const single = buildSparklinePath([5], 100, 30, 2);
  assert.ok(single.linePath.startsWith("M2,"));
  assert.ok(single.areaPath.endsWith("Z"));

  const flat = buildSparklinePath([10, 10, 10], 96, 30, 2);
  assert.ok(flat.linePath.includes("15"));

  const rising = buildSparklinePath([0, 50, 100], 96, 30, 2);
  assert.ok(rising.linePath.startsWith("M2,28"));
  assert.ok(rising.linePath.includes("L94,2"));
});

test("RBAC helpers, hash routes, and EN/ZH i18n parity", () => {
  assert.equal(hasRole("viewer", "viewer"), true);
  assert.equal(hasRole("viewer", "moderator"), false);
  assert.equal(hasRole("moderator", "viewer"), true);
  assert.equal(hasRole("admin", "admin"), true);

  assert.equal(parseRoute(""), "dashboard");
  assert.equal(parseRoute("#/config"), "config");
  assert.equal(parseRoute("#/audit?tab=latest"), "audit");
  assert.equal(parseRoute("#/unknown"), "dashboard");
  assert.equal(routeHref("dashboard"), "#/dashboard");

  assert.equal(canAccessRoute("viewer", "dashboard"), true);
  assert.equal(canAccessRoute("viewer", "channels"), true);
  assert.equal(canAccessRoute("viewer", "rooms"), true);
  assert.equal(canAccessRoute("moderator", "channels"), true);
  assert.equal(canAccessRoute("moderator", "rooms"), true);
  assert.equal(canAccessRoute("moderator", "config"), false);
  assert.equal(canAccessRoute("admin", "config"), true);

  const enKeys = Object.keys(MESSAGES.en) as Array<keyof typeof MESSAGES.en>;
  const zhKeys = Object.keys(MESSAGES.zh);
  assert.deepEqual(zhKeys.sort(), [...enKeys].sort());
  for (const key of enKeys) {
    assert.ok(MESSAGES.zh[key].trim().length > 0, `Missing ZH text for ${key}`);
  }
  assert.equal(t("en", "dashboard.warnings.count", { count: 3 }), "3 active");
  assert.equal(t("zh", "dashboard.warnings.count", { count: 3 }), "3 项生效");
});
