import assert from "node:assert/strict";
import test from "node:test";
import { HttpOpsAPIClient, OpsAPIError } from "../src/api/client.ts";
import { MockOpsAPIClient } from "../src/api/mock.ts";
import type { AdminRetentionPolicyResponse, AdminRetentionSweepStats } from "../src/api/types.ts";
import {
  DEFAULT_RETENTION_DAYS,
  SECONDS_PER_DAY,
  applyRetentionDraftChange,
  applyRetentionLoadError,
  applyRetentionLoadStart,
  applyRetentionLoadSuccess,
  applyRetentionSaveError,
  applyRetentionSaveStart,
  applyRetentionSaveSuccess,
  applySweepDialogOpen,
  applySweepError,
  applySweepStart,
  applySweepSuccess,
  buildRetentionPayload,
  canManageRetention,
  computeRetentionDayBounds,
  createInitialRetentionCardState,
  createRetentionDraft,
  daysToSeconds,
  formatRetentionSourceBadge,
  hasNonWholeDayRetention,
  mapRetentionErrorKey,
  secondsToDisplayDays,
  validateRetentionDays,
  validateRetentionDraft,
} from "../src/features/attachments/retentionModel.ts";

function jsonResponse(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}

function makePolicy(
  overrides: Partial<AdminRetentionPolicyResponse> = {},
): AdminRetentionPolicyResponse {
  return {
    message_retention_seconds: 30 * SECONDS_PER_DAY,
    attachment_retention_seconds: 30 * SECONDS_PER_DAY,
    min_retention_seconds: 3_600,
    max_retention_seconds: 365 * SECONDS_PER_DAY,
    message_cleanup_interval_seconds: 900,
    attachment_cleanup_interval_seconds: 900,
    source: "default",
    updated_at: "2026-12-26T00:00:00Z",
    updated_by: "system",
    last_sweep: null,
    ...overrides,
  };
}

test("retentionModel converts days and seconds, validates bounds, and enforces role gating", () => {
  assert.equal(SECONDS_PER_DAY, 86_400);
  assert.equal(DEFAULT_RETENTION_DAYS, 30);
  assert.equal(daysToSeconds(30), 2_592_000);
  assert.equal(secondsToDisplayDays(2_592_000), 30);
  assert.equal(secondsToDisplayDays(3_600), 1);

  assert.equal(canManageRetention("viewer"), false);
  assert.equal(canManageRetention("moderator"), false);
  assert.equal(canManageRetention("admin"), true);

  const policy = makePolicy();
  const bounds = computeRetentionDayBounds(policy);
  assert.deepEqual(bounds, { minDays: 1, maxDays: 365 });

  assert.equal(hasNonWholeDayRetention(policy), false);
  assert.equal(
    hasNonWholeDayRetention(makePolicy({ message_retention_seconds: 3_600 })),
    true,
  );

  // Strict integer validation
  assert.deepEqual(validateRetentionDays("1", 1, 365), { value: 1, error: null });
  assert.deepEqual(validateRetentionDays("365", 1, 365), { value: 365, error: null });
  assert.deepEqual(validateRetentionDays(" 30 ", 1, 365), { value: 30, error: null });
  assert.deepEqual(validateRetentionDays("", 1, 365), { value: null, error: "required" });
  assert.deepEqual(validateRetentionDays("   ", 1, 365), { value: null, error: "required" });
  assert.deepEqual(validateRetentionDays("0", 1, 365), { value: null, error: "below_min" });
  assert.deepEqual(validateRetentionDays("-1", 1, 365), { value: null, error: "invalid_integer" });
  assert.deepEqual(validateRetentionDays("30.5", 1, 365), { value: null, error: "invalid_integer" });
  assert.deepEqual(validateRetentionDays("1e2", 1, 365), { value: null, error: "invalid_integer" });
  assert.deepEqual(validateRetentionDays("abc", 1, 365), { value: null, error: "invalid_integer" });
  assert.deepEqual(validateRetentionDays("366", 1, 365), { value: null, error: "exceeds_max" });

  // Draft dirty tracking & payload building
  const initialDraft = createRetentionDraft(policy);
  const unchanged = validateRetentionDraft(initialDraft, policy);
  assert.equal(unchanged.valid, true);
  assert.equal(unchanged.dirty, false);

  const editedMsg = validateRetentionDraft({ ...initialDraft, messageDays: "14" }, policy);
  assert.equal(editedMsg.valid, true);
  assert.equal(editedMsg.dirty, true);
  assert.equal(editedMsg.messageDirty, true);
  assert.equal(editedMsg.attachmentDirty, false);
  assert.deepEqual(buildRetentionPayload(editedMsg), {
    message_retention_seconds: 14 * SECONDS_PER_DAY,
  });

  const editedBoth = validateRetentionDraft({ messageDays: "7", attachmentDays: "90" }, policy);
  assert.deepEqual(buildRetentionPayload(editedBoth), {
    message_retention_seconds: 7 * SECONDS_PER_DAY,
    attachment_retention_seconds: 90 * SECONDS_PER_DAY,
  });

  // Source badge mapping (supports #587 server enums + runtime alias)
  assert.equal(formatRetentionSourceBadge("default").labelKey, "retention.source.default");
  assert.equal(formatRetentionSourceBadge("env").labelKey, "retention.source.env");
  assert.equal(formatRetentionSourceBadge("persisted").labelKey, "retention.source.persisted");
  assert.equal(formatRetentionSourceBadge("admin").labelKey, "retention.source.admin");
  assert.equal(formatRetentionSourceBadge("runtime").labelKey, "retention.source.runtime");

  // Error status mapping
  assert.equal(
    mapRetentionErrorKey(new OpsAPIError(400, "invalid_retention_ttl", "bad")),
    "retention.error.badRequest",
  );
  assert.equal(
    mapRetentionErrorKey(new OpsAPIError(401, "unauthorized", "expired")),
    "retention.error.unauthorized",
  );
  assert.equal(
    mapRetentionErrorKey(new OpsAPIError(403, "forbidden", "denied")),
    "retention.error.forbidden",
  );
  assert.equal(mapRetentionErrorKey(new Error("offline")), "retention.error.generic");
});

test("HttpOpsAPIClient calls retention GET/PATCH/sweep with CSRF and Bearer auth and handles 400/401/403", async () => {
  const calls: Array<{ url: string; method: string; headers: Headers; body: string | null }> = [];
  const policy = makePolicy();
  const updatedPolicy = makePolicy({
    message_retention_seconds: 14 * SECONDS_PER_DAY,
    attachment_retention_seconds: 60 * SECONDS_PER_DAY,
    source: "admin",
    updated_by: "ops-admin",
  });
  const sweepStats: AdminRetentionSweepStats = {
    purged_messages: 5,
    purged_attachments: 2,
    freed_bytes: 12_288,
    swept_at: "2026-12-26T02:00:00Z",
  };

  const csrfClient = new HttpOpsAPIClient({
    csrfToken: "csrf-ret-test",
    fetchImpl: async (input, init) => {
      const headers = new Headers(init?.headers);
      const body = typeof init?.body === "string" ? init.body : null;
      const method = init?.method ?? "GET";
      calls.push({ url: String(input), method, headers, body });
      if (method === "GET") return jsonResponse(policy);
      if (method === "PATCH") return jsonResponse(updatedPolicy);
      return jsonResponse(sweepStats);
    },
  });

  const got = await csrfClient.getRetentionPolicy();
  assert.equal(got.message_retention_seconds, 30 * SECONDS_PER_DAY);

  const patched = await csrfClient.updateRetentionPolicy({
    message_retention_seconds: 14 * SECONDS_PER_DAY,
    attachment_retention_seconds: 60 * SECONDS_PER_DAY,
  });
  assert.equal(patched.source, "admin");

  const swept = await csrfClient.triggerRetentionSweep();
  assert.equal(swept.purged_messages, 5);
  assert.equal(swept.freed_bytes, 12_288);

  assert.equal(calls.length, 3);
  assert.equal(calls[0].method, "GET");
  assert.equal(calls[0].url, "/api/v1/admin/retention");

  assert.equal(calls[1].method, "PATCH");
  assert.equal(calls[1].url, "/api/v1/admin/retention");
  assert.equal(calls[1].headers.get("X-CSRF-Token"), "csrf-ret-test");
  assert.deepEqual(JSON.parse(calls[1].body ?? "{}"), {
    message_retention_seconds: 14 * SECONDS_PER_DAY,
    attachment_retention_seconds: 60 * SECONDS_PER_DAY,
  });

  assert.equal(calls[2].method, "POST");
  assert.equal(calls[2].url, "/api/v1/admin/retention/sweep");
  assert.equal(calls[2].headers.get("X-CSRF-Token"), "csrf-ret-test");

  // Bearer mode + 400 / 403 / 401 handling
  let unauthorizedCount = 0;
  let nextStatus = 400;
  const bearerClient = new HttpOpsAPIClient({
    bearerToken: "bearer-ret-token",
    onUnauthorized: () => {
      unauthorizedCount += 1;
    },
    fetchImpl: async (_input, init) => {
      const headers = new Headers(init?.headers);
      assert.equal(headers.get("Authorization"), "Bearer bearer-ret-token");
      assert.equal(headers.get("X-CSRF-Token"), null);
      if (nextStatus === 400) {
        return jsonResponse(
          { error: { code: "invalid_retention_ttl", message: "out of range" } },
          400,
        );
      }
      if (nextStatus === 403) {
        return jsonResponse({ error: { code: "forbidden", message: "admin required" } }, 403);
      }
      return jsonResponse({ error: { code: "unauthorized", message: "session expired" } }, 401);
    },
  });

  await assert.rejects(
    () => bearerClient.updateRetentionPolicy({ message_retention_seconds: 60 }),
    (err: unknown) =>
      err instanceof OpsAPIError && err.status === 400 && err.code === "invalid_retention_ttl",
  );
  assert.equal(bearerClient.getAuthState().hasBearerToken, true);

  nextStatus = 403;
  await assert.rejects(
    () => bearerClient.triggerRetentionSweep(),
    (err: unknown) => err instanceof OpsAPIError && err.status === 403,
  );
  assert.equal(bearerClient.getAuthState().hasBearerToken, true);
  assert.equal(unauthorizedCount, 0);

  nextStatus = 401;
  await assert.rejects(
    () => bearerClient.getRetentionPolicy(),
    (err: unknown) => err instanceof OpsAPIError && err.status === 401,
  );
  assert.equal(bearerClient.getAuthState().hasBearerToken, false);
  assert.equal(unauthorizedCount, 1);
});

test("MockOpsAPIClient enforces RBAC, persists retention policy, updates config, and emits redacted audits", async () => {
  const mock = new MockOpsAPIClient({ role: "viewer" });

  const initial = await mock.getRetentionPolicy();
  assert.equal(initial.source, "default");
  assert.equal(initial.message_retention_seconds, 2_592_000);
  assert.equal(initial.attachment_retention_seconds, 2_592_000);
  assert.equal(initial.last_sweep, null);

  await assert.rejects(
    () => mock.updateRetentionPolicy({ message_retention_seconds: 86_400 }),
    (err: unknown) => err instanceof OpsAPIError && err.status === 403,
  );
  await assert.rejects(
    () => mock.triggerRetentionSweep(),
    (err: unknown) => err instanceof OpsAPIError && err.status === 403,
  );

  mock.setRole("moderator");
  await assert.rejects(
    () => mock.updateRetentionPolicy({ message_retention_seconds: 86_400 }),
    (err: unknown) => err instanceof OpsAPIError && err.status === 403,
  );
  await assert.rejects(
    () => mock.triggerRetentionSweep(),
    (err: unknown) => err instanceof OpsAPIError && err.status === 403,
  );

  mock.setRole("admin");
  await assert.rejects(
    () => mock.updateRetentionPolicy({}),
    (err: unknown) =>
      err instanceof OpsAPIError && err.status === 400 && err.code === "invalid_retention_ttl",
  );
  await assert.rejects(
    () => mock.updateRetentionPolicy({ message_retention_seconds: 1_800 }),
    (err: unknown) =>
      err instanceof OpsAPIError && err.status === 400 && err.code === "invalid_retention_ttl",
  );
  await assert.rejects(
    () => mock.updateRetentionPolicy({ attachment_retention_seconds: 400 * SECONDS_PER_DAY }),
    (err: unknown) =>
      err instanceof OpsAPIError && err.status === 400 && err.code === "invalid_retention_ttl",
  );

  const updated = await mock.updateRetentionPolicy({
    message_retention_seconds: 14 * SECONDS_PER_DAY,
    attachment_retention_seconds: 60 * SECONDS_PER_DAY,
  });
  assert.equal(updated.source, "admin");
  assert.equal(updated.message_retention_seconds, 14 * SECONDS_PER_DAY);
  assert.equal(updated.attachment_retention_seconds, 60 * SECONDS_PER_DAY);

  const cfg = await mock.getConfig();
  assert.equal(cfg.message_retention_ttl_seconds?.value, 14 * SECONDS_PER_DAY);
  assert.equal(cfg.message_retention_ttl_seconds?.source, "admin");
  assert.equal(cfg.attachment_retention_ttl_seconds?.value, 60 * SECONDS_PER_DAY);
  assert.equal(cfg.retention_max_ttl_seconds?.value, 365 * SECONDS_PER_DAY);

  const sweep = await mock.triggerRetentionSweep();
  assert.equal(sweep.purged_attachments, 1);
  assert.equal(sweep.freed_bytes, 65_536 + 12_288);
  assert.ok(sweep.swept_at.length > 0);

  const afterSweep = await mock.getRetentionPolicy();
  assert.deepEqual(afterSweep.last_sweep, sweep);

  const updateAudit = await mock.listAudit({ action: "admin.retention.update" });
  assert.equal(updateAudit.entries.length, 1);
  assert.equal(updateAudit.entries[0].metadata?.source, "admin");
  assert.equal(updateAudit.entries[0].metadata?.message_body, undefined);
  assert.equal(updateAudit.entries[0].metadata?.recipient_identity, undefined);

  const sweepAudit = await mock.listAudit({ action: "admin.retention.sweep" });
  assert.equal(sweepAudit.entries.length, 1);
  assert.equal(sweepAudit.entries[0].metadata?.purged_attachments, 1);
  assert.equal(sweepAudit.entries[0].metadata?.freed_bytes, 65_536 + 12_288);
  assert.equal(sweepAudit.entries[0].metadata?.sender_identity, undefined);
});

test("retention card pure state transitions preserve drafts on failure and update last_sweep", () => {
  const policy = makePolicy();
  let state = createInitialRetentionCardState();
  assert.equal(state.loading, true);

  state = applyRetentionLoadError(state, new OpsAPIError(403, "forbidden", "denied"));
  assert.equal(state.loading, false);
  assert.equal(state.loadErrorKey, "retention.error.forbidden");

  state = applyRetentionLoadStart(state);
  assert.equal(state.loading, true);
  assert.equal(state.loadErrorKey, null);

  state = applyRetentionLoadSuccess(state, policy);
  assert.equal(state.loading, false);
  assert.equal(state.draft.messageDays, "30");
  assert.equal(state.draft.attachmentDays, "30");

  state = applyRetentionDraftChange(state, "messageDays", "15");
  assert.equal(state.draft.messageDays, "15");

  // Save failure preserves draft
  state = applyRetentionSaveStart(state);
  assert.equal(state.saving, true);
  state = applyRetentionSaveError(state, new OpsAPIError(400, "invalid_retention_ttl", "bad"));
  assert.equal(state.saving, false);
  assert.equal(state.saveSuccess, false);
  assert.equal(state.saveErrorKey, "retention.error.badRequest");
  assert.equal(state.draft.messageDays, "15");

  // Save success updates policy and clears dirty draft
  const updated = makePolicy({
    message_retention_seconds: 15 * SECONDS_PER_DAY,
    source: "admin",
  });
  state = applyRetentionSaveSuccess(state, updated);
  assert.equal(state.saveSuccess, true);
  assert.equal(state.policy?.source, "admin");
  assert.equal(state.draft.messageDays, "15");

  // Sweep dialog cannot be dismissed while sweeping
  state = applySweepDialogOpen(state, true);
  assert.equal(state.sweepDialogOpen, true);
  state = applySweepStart(state);
  assert.equal(state.sweeping, true);
  state = applySweepDialogOpen(state, false);
  assert.equal(state.sweepDialogOpen, true);

  state = applySweepError(state, new OpsAPIError(403, "forbidden", "denied"));
  assert.equal(state.sweeping, false);
  assert.equal(state.sweepErrorKey, "retention.error.forbidden");
  assert.equal(state.sweepDialogOpen, true);

  const sweepStats: AdminRetentionSweepStats = {
    purged_messages: 4,
    purged_attachments: 2,
    freed_bytes: 4096,
    swept_at: "2026-12-26T02:10:00Z",
  };
  state = applySweepSuccess(state, sweepStats);
  assert.equal(state.sweeping, false);
  assert.equal(state.sweepDialogOpen, false);
  assert.deepEqual(state.sweepSuccess, sweepStats);
  assert.deepEqual(state.policy?.last_sweep, sweepStats);
});
