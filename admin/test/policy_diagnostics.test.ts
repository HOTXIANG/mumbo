import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { test } from "node:test";

import { CSRF_HEADER_NAME, HttpOpsAPIClient, OpsAPIError } from "../src/api/client.ts";
import { MockOpsAPIClient } from "../src/api/mock.ts";
import type { AuditEntry, DiagnosticEvent } from "../src/api/types.ts";
import { canAccessRoute, parseRoute } from "../src/app/routeUtils.ts";
import { formatAuditCSV, formatAuditJSON, redactAuditEntryForExport } from "../src/features/audit/export.ts";
import { maskIPCIDR, validateIPCIDR } from "../src/features/bans/validation.ts";
import {
  DEFAULT_SSE_BUFFER_LIMIT,
  SSEParser,
  appendBoundedEvents,
  buildEventsStreamPath,
  classifyEventSeverity,
  computeReconnectDelayMs,
  matchesEventTypeFilter,
  runFetchEventStream,
} from "../src/features/events/sse.ts";

const ADMIN_SRC_DIR = path.resolve(import.meta.dirname, "..", "src");

function walkFiles(dir: string): string[] {
  const out: string[] = [];
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) {
      out.push(...walkFiles(full));
    } else {
      out.push(full);
    }
  }
  return out;
}

test("validateIPCIDR and maskIPCIDR strictly match backend policy rules", () => {
  // Valid IPv4 & IPv6
  assert.deepEqual(validateIPCIDR("203.0.113.42"), {
    valid: true,
    canonical: "203.0.113.42/32",
    version: 4,
    bits: 32,
  });
  assert.deepEqual(validateIPCIDR("203.0.113.99/24"), {
    valid: true,
    canonical: "203.0.113.0/24",
    version: 4,
    bits: 24,
  });
  assert.deepEqual(validateIPCIDR("2001:db8:abcd::1/48"), {
    valid: true,
    canonical: "2001:db8:abcd::/48",
    version: 6,
    bits: 48,
  });
  // IPv4-mapped IPv6 >= /96 unmaps to canonical IPv4
  assert.deepEqual(validateIPCIDR("::ffff:203.0.113.5/120"), {
    valid: true,
    canonical: "203.0.113.0/24",
    version: 4,
    bits: 24,
  });

  // Invalid / rejected inputs
  const rejected = [
    "",
    "0.0.0.0/0",
    "::/0",
    "::ffff:0:0/96",
    "::ffff:203.0.113.0/80",
    "fe80::1%eth0",
    "fe80::1%eth0/64",
    "203.0.113.1/33",
    "2001:db8::/129",
    "01.02.03.04",
    "999.0.0.1",
    "not-an-ip",
    "203.0.113.0/abc",
  ];
  for (const input of rejected) {
    const result = validateIPCIDR(input);
    assert.equal(result.valid, false, `expected ${input} to be rejected`);
    assert.equal(result.errorCode, "invalid_ip_cidr");
  }

  // Mask format parity with Go policy.MaskIPCIDR
  assert.equal(maskIPCIDR("203.0.113.0/24"), "203.0.*.*/24");
  assert.equal(maskIPCIDR("2001:db8:abcd::/48"), "2001:db8::*/48");
  assert.equal(maskIPCIDR("bad-value"), "***");
});

test("RBAC gating, IP masking, and 409 optimistic locking for bans and allowlist", async () => {
  const viewer = new MockOpsAPIClient({ role: "viewer" });
  const viewerBans = await viewer.listBans();
  assert.ok(viewerBans.bans.length > 0);
  const ipv4Ban = viewerBans.bans.find((b) => b.id === "ban-002");
  const ipv6Ban = viewerBans.bans.find((b) => b.id === "ban-003");
  assert.equal(ipv4Ban?.ip_cidr, "203.0.*.*/24");
  assert.equal(ipv6Ban?.ip_cidr, "2001:db8::*/48");

  await assert.rejects(
    () => viewer.createBan({ identity: "x", reason: "nope" }),
    (err: unknown) => err instanceof OpsAPIError && err.status === 403,
  );
  await assert.rejects(
    () => viewer.setAllowlistMode({ mode: "enforce" }),
    (err: unknown) => err instanceof OpsAPIError && err.status === 403,
  );

  // Moderator can manage identity-only bans, cannot see unmasked IPs or touch IP bans/allowlist
  const mod = new MockOpsAPIClient({ role: "moderator" });
  const modCreated = await mod.createBan({ identity: "troll", reason: "spam", disconnect_active: true });
  assert.equal(modCreated.disconnected_count, 1);
  assert.equal((await mod.getBan("ban-002")).ip_cidr, "203.0.*.*/24");
  await assert.rejects(
    () => mod.createBan({ ip_cidr: "198.51.100.10/32", reason: "ip ban" }),
    (err: unknown) => err instanceof OpsAPIError && err.status === 403,
  );
  await assert.rejects(
    () => mod.upsertAllowlistEntry("alice", { note: "nope" }),
    (err: unknown) => err instanceof OpsAPIError && err.status === 403,
  );

  // Admin sees unmasked IPs and enforces 400 validation & 409 version conflicts
  const admin = new MockOpsAPIClient({ role: "admin" });
  assert.equal((await admin.getBan("ban-002")).ip_cidr, "203.0.113.0/24");
  assert.equal((await admin.getBan("ban-003")).ip_cidr, "2001:db8:abcd::/48");
  await assert.rejects(
    () => admin.createBan({ ip_cidr: "0.0.0.0/0", reason: "wildcard" }),
    (err: unknown) => err instanceof OpsAPIError && err.status === 400 && err.code === "invalid_ip_cidr",
  );

  const updated = await admin.updateBan("ban-001", { reason: "updated reason" }, 2);
  assert.equal(updated.version, 3);
  await assert.rejects(
    () => admin.updateBan("ban-001", { reason: "stale write" }, 2),
    (err: unknown) => err instanceof OpsAPIError && err.status === 409 && err.code === "version_conflict",
  );
  await assert.rejects(
    () => admin.deleteBan("ban-001", 2),
    (err: unknown) => err instanceof OpsAPIError && err.status === 409 && err.code === "version_conflict",
  );

  // Allowlist optimistic locking
  const allowState = await admin.getAllowlist();
  const nextAllow = await admin.setAllowlistMode({ mode: "enforce" }, allowState.version);
  assert.equal(nextAllow.mode, "enforce");
  await assert.rejects(
    () => admin.setAllowlistMode({ mode: "off" }, allowState.version),
    (err: unknown) => err instanceof OpsAPIError && err.status === 409 && err.code === "version_conflict",
  );
});

test("HttpOpsAPIClient sends strong If-Match headers and CSRF without query-string tokens", async () => {
  const seen: Array<{ url: string; method: string; headers: Headers }> = [];
  const fetchImpl: typeof fetch = async (input, init) => {
    seen.push({
      url: String(input),
      method: init?.method ?? "GET",
      headers: new Headers(init?.headers),
    });
    if (String(input).includes("/api/v1/admin/bans/ban-001") && init?.method === "DELETE") {
      return new Response(null, { status: 204 });
    }
    return new Response(JSON.stringify({ id: "ban-001", reason: "ok", expires_at: null, version: 3, created_at: "2026-12-24T12:00:00Z", updated_at: "2026-12-24T12:00:00Z" }), {
      status: 200,
      headers: { "Content-Type": "application/json" },
    });
  };

  const client = new HttpOpsAPIClient({ fetchImpl, csrfToken: "csrf-xyz" });
  await client.updateBan("ban-001", { reason: "updated" }, 2);
  assert.equal(seen[0].headers.get("If-Match"), '"2"');
  assert.equal(seen[0].headers.get(CSRF_HEADER_NAME), "csrf-xyz");
  assert.ok(!seen[0].url.includes("csrf"));
  assert.ok(!seen[0].url.includes("token"));

  await client.deleteBan("ban-001", 3);
  assert.equal(seen[1].headers.get("If-Match"), '"3"');
  assert.ok(seen[1].url.endsWith("/api/v1/admin/bans/ban-001?version=3"));
});

test("SSE parser, bounded ring buffer, backoff, and URL safety", () => {
  const parser = new SSEParser();
  const part1 = parser.feed(": heartbeat\r\nid: 7\r\nevent: ban_created\r\ndata: {\"id\":7,");
  assert.equal(part1.length, 0);
  const part2 = parser.feed('"timestamp":"2026-12-24T12:00:00Z","type":"ban_created","summary":"ok"}\r\n\r\n');
  assert.equal(part2.length, 1);
  assert.equal(part2[0].id, "7");
  assert.equal(part2[0].event, "ban_created");

  // Bounded buffer capping at 500
  const initial: DiagnosticEvent[] = Array.from({ length: 495 }, (_, idx) => ({
    id: idx + 1,
    timestamp: "2026-12-24T12:00:00Z",
    type: "mcp_tool_call",
    summary: `event ${idx + 1}`,
  }));
  const incoming: DiagnosticEvent[] = Array.from({ length: 20 }, (_, idx) => ({
    id: 496 + idx,
    timestamp: "2026-12-24T12:00:00Z",
    type: "mcp_tool_call",
    summary: `event ${496 + idx}`,
  }));
  const capped = appendBoundedEvents(initial, incoming, DEFAULT_SSE_BUFFER_LIMIT, 0);
  assert.equal(capped.items.length, 500);
  assert.equal(capped.droppedTotal, 15);
  assert.equal(capped.items[0].id, 16);
  assert.equal(capped.items[499].id, 515);

  // Exponential backoff bounds
  assert.equal(computeReconnectDelayMs(0, { baseMs: 1000, maxMs: 8000 }), 1000);
  assert.equal(computeReconnectDelayMs(1, { baseMs: 1000, maxMs: 8000 }), 2000);
  assert.equal(computeReconnectDelayMs(2, { baseMs: 1000, maxMs: 8000 }), 4000);
  assert.equal(computeReconnectDelayMs(5, { baseMs: 1000, maxMs: 8000 }), 8000);

  assert.equal(buildEventsStreamPath(["ban_created", "mcp_tool_call"]), "/api/v1/admin/events/stream?types=ban_created%2Cmcp_tool_call");
  assert.equal(buildEventsStreamPath([]), "/api/v1/admin/events/stream");
  assert.equal(matchesEventTypeFilter("ban_created", "ban, mcp"), true);
  assert.equal(matchesEventTypeFilter("room_started", "ban, mcp"), false);
  assert.equal(
    classifyEventSeverity({ id: 1, timestamp: "2026-12-24T12:00:00Z", type: "webhook_rejected", summary: "bad sig" }),
    "error",
  );
  assert.equal(
    classifyEventSeverity({ id: 2, timestamp: "2026-12-24T12:00:00Z", type: "ban_created", summary: "banned" }),
    "warning",
  );
});

test("runFetchEventStream reconnects with Last-Event-ID and forbids URL tokens", async () => {
  assert.throws(() =>
    runFetchEventStream({
      url: "http://127.0.0.1:8090/api/v1/admin/events/stream?token=secret",
      fetchImpl: globalThis.fetch,
      onEvent: () => {},
    }),
  );

  const encoder = new TextEncoder();
  const requests: Array<{ url: string; lastEventId: string | null; auth: string | null }> = [];
  let attempt = 0;

  const received: DiagnosticEvent[] = [];
  const lags: string[] = [];
  let doneResolve!: () => void;
  const donePromise = new Promise<void>((resolve) => {
    doneResolve = resolve;
  });

  const fetchImpl: typeof fetch = async (input, init) => {
    const headers = new Headers(init?.headers);
    requests.push({
      url: String(input),
      lastEventId: headers.get("Last-Event-ID"),
      auth: headers.get("Authorization"),
    });
    attempt += 1;

    const stream = new ReadableStream<Uint8Array>({
      start(controller) {
        if (attempt === 1) {
          controller.enqueue(
            encoder.encode(
              'id: 41\nevent: room_started\ndata: {"id":41,"timestamp":"2026-12-24T12:00:00Z","type":"room_started","summary":"first"}\n\n',
            ),
          );
          controller.close();
          return;
        }
        controller.enqueue(
          encoder.encode(
            'event: lag\ndata: {"reason":"replay_gap","after_id":41}\n\nid: 42\nevent: mcp_tool_call\ndata: {"id":42,"timestamp":"2026-12-24T12:00:05Z","type":"mcp_tool_call","summary":"second"}\n\n',
          ),
        );
        controller.close();
      },
    });
    return new Response(stream, {
      status: 200,
      headers: { "Content-Type": "text/event-stream" },
    });
  };

  const sub = runFetchEventStream({
    url: "/api/v1/admin/events/stream",
    fetchImpl,
    bearerToken: "mem-bearer-only",
    baseBackoffMs: 10,
    maxBackoffMs: 20,
    jitterRatio: 0,
    onLag: (lag) => {
      lags.push(lag.reason);
    },
    onEvent: (ev) => {
      received.push(ev);
      if (received.length >= 2) {
        sub.close();
        doneResolve();
      }
    },
  });

  await donePromise;
  assert.equal(received.length, 2);
  assert.equal(received[0].id, 41);
  assert.equal(received[1].id, 42);
  assert.deepEqual(lags, ["replay_gap"]);
  assert.equal(requests[0].lastEventId, null);
  assert.equal(requests[0].auth, "Bearer mem-bearer-only");
  assert.ok(!requests[0].url.includes("mem-bearer-only"));
  assert.equal(requests[1].lastEventId, "41");
});

test("Audit pagination, redaction, CSV formula neutralization, and secret-absence checks", async () => {
  const client = new MockOpsAPIClient({ scenario: "security-warnings", role: "admin" });
  const page1 = await client.listAudit({ limit: 5 });
  assert.equal(page1.entries.length, 5);
  assert.ok(page1.next_cursor);
  const page2 = await client.listAudit({ limit: 5, cursor: page1.next_cursor });
  assert.equal(page2.entries.length, 5);
  assert.notEqual(page1.entries[0].id, page2.entries[0].id);

  // Redaction of secrets, JWTs, Bearer values, and CSV formula injection
  const sampleEntry: AuditEntry = {
    id: "=SUM(1,2)",
    timestamp: "2026-12-24T12:00:00Z",
    actor: "operator",
    role: "admin",
    action: "auth.test",
    target: "server",
    reason: "Bearer supersecret123 LIVEKIT_API_SECRET=topsecretvalue",
    outcome: "ok",
    metadata: {
      api_secret: "should-be-hidden",
      session_cookie: "mumbo_admin_session=abc",
      nested: {
        jwt: "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ0ZXN0In0.sigval123",
        safe: "ok",
      },
    },
  };

  const redacted = redactAuditEntryForExport(sampleEntry);
  assert.equal(redacted.metadata?.api_secret, "[REDACTED]");
  assert.equal(redacted.metadata?.session_cookie, "[REDACTED]");
  assert.equal((redacted.metadata?.nested as Record<string, unknown>).jwt, "[REDACTED]");
  assert.equal((redacted.metadata?.nested as Record<string, unknown>).safe, "ok");
  assert.ok(!String(redacted.reason).includes("supersecret123"));
  assert.ok(!String(redacted.reason).includes("topsecretvalue"));

  const jsonExport = formatAuditJSON([sampleEntry]);
  assert.ok(!jsonExport.includes("supersecret123"));
  assert.ok(!jsonExport.includes("should-be-hidden"));
  assert.ok(!jsonExport.includes("topsecretvalue"));
  assert.ok(!jsonExport.includes("eyJhbGciOiJIUzI1NiJ9"));

  const csvExport = formatAuditCSV([sampleEntry]);
  assert.ok(csvExport.startsWith("id,timestamp,actor,"));
  assert.ok(csvExport.includes("'=SUM(1,2)"));
  assert.ok(!csvExport.includes("supersecret123"));
  assert.ok(!csvExport.includes("should-be-hidden"));

  // Check mock fixtures expose zero secret values
  const serialized = JSON.stringify({
    config: await client.getConfig(),
    mcp: await client.getMCPDiagnostics(),
    webhooks: await client.getWebhookDiagnostics(),
    audit: await client.listAudit({ limit: 50 }),
  });
  assert.ok(!/eyJ[A-Za-z0-9_-]{8,}\./.test(serialized), "mock payload must not contain raw JWTs");
  assert.ok(!serialized.includes("mumbo_admin_session="), "mock payload must not contain session cookies");
});

test("Routes, RBAC gating, zero EventSource usage, and no hardcoded private hosts", () => {
  assert.equal(parseRoute("#/policy"), "policy");
  assert.equal(parseRoute("#/events"), "events");
  assert.equal(parseRoute("#/webhooks"), "webhooks");
  assert.equal(parseRoute("#/diagnostics"), "webhooks");
  assert.equal(parseRoute("#/mcp"), "mcp");
  assert.equal(parseRoute("#/ops"), "ops");

  assert.equal(canAccessRoute("viewer", "policy"), true);
  assert.equal(canAccessRoute("viewer", "events"), true);
  assert.equal(canAccessRoute("viewer", "webhooks"), true);
  assert.equal(canAccessRoute("viewer", "audit"), true);
  assert.equal(canAccessRoute("viewer", "mcp"), true);
  assert.equal(canAccessRoute("viewer", "config"), false);
  assert.equal(canAccessRoute("viewer", "ops"), false);
  assert.equal(canAccessRoute("moderator", "ops"), false);
  assert.equal(canAccessRoute("admin", "ops"), true);

  for (const file of walkFiles(ADMIN_SRC_DIR).filter((f) => /\.(ts|tsx)$/.test(f))) {
    const src = fs.readFileSync(file, "utf8");
    assert.ok(!/\bnew\s+EventSource\b/.test(src), `${path.relative(ADMIN_SRC_DIR, file)} must not use EventSource`);
  }

  const opsFile = path.join(ADMIN_SRC_DIR, "features", "config", "DeploymentOpsView.tsx");
  const opsSrc = fs.readFileSync(opsFile, "utf8");
  assert.ok(!/\b10\.\d{1,3}\.\d{1,3}\.\d{1,3}\b/.test(opsSrc), "DeploymentOpsView must not hardcode 10.x private IPs");
  assert.ok(!/\b192\.168\.\d{1,3}\.\d{1,3}\b/.test(opsSrc), "DeploymentOpsView must not hardcode 192.168.x private IPs");
  assert.ok(!/\b172\.(1[6-9]|2\d|3[01])\.\d{1,3}\.\d{1,3}\b/.test(opsSrc), "DeploymentOpsView must not hardcode 172.16-31.x private IPs");
});
