import assert from "node:assert/strict";
import test from "node:test";
import { HttpOpsAPIClient, OpsAPIError } from "../src/api/client.ts";
import { MockOpsAPIClient } from "../src/api/mock.ts";
import {
  buildMimeBreakdown,
  buildScopeBreakdown,
  canDeleteAttachments,
  computeQuotaPercent,
  formatByteSize,
  isValidAttachmentId,
} from "../src/features/attachments/attachmentModel.ts";

function jsonResponse(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}

test("HttpOpsAPIClient calls GET /api/v1/admin/attachments/stats and DELETE /api/v1/admin/attachments/{id} with CSRF", async () => {
  const calls: Array<{ url: string; method: string; headers: Headers; body: string | null }> = [];
  const client = new HttpOpsAPIClient({
    csrfToken: "csrf-att-test",
    fetchImpl: async (input, init) => {
      const headers = new Headers(init?.headers);
      const body = typeof init?.body === "string" ? init.body : null;
      calls.push({ url: String(input), method: init?.method ?? "GET", headers, body });
      if (init?.method === "DELETE") {
        return jsonResponse({ id: "att_0123456789abcdef0123456789abcdef", deleted: true });
      }
      return jsonResponse({
        backend: "local_disk",
        total_count: 2,
        referenced_count: 1,
        orphan_count: 1,
        total_bytes: 2048,
        original_bytes: 1536,
        thumb_bytes: 512,
        max_total_bytes: 10240,
        max_uploader_bytes: 4096,
        by_mime_type: { "image/png": 1, "application/octet-stream": 1 },
        bytes_by_mime_type: { "image/png": 1536, "application/octet-stream": 512 },
        by_scope: { channel: 1, tree: 0, direct: 1, unbound: 0 },
      });
    },
  });

  const stats = await client.getAttachmentStats();
  assert.equal(stats.backend, "local_disk");
  assert.equal(stats.total_count, 2);
  assert.equal(stats.total_bytes, 2048);

  const deleted = await client.deleteAttachment(
    "att_0123456789abcdef0123456789abcdef",
    "abuse takedown",
  );
  assert.equal(deleted.deleted, true);

  assert.equal(calls.length, 2);
  assert.equal(calls[0].method, "GET");
  assert.equal(calls[0].url, "/api/v1/admin/attachments/stats");

  assert.equal(calls[1].method, "DELETE");
  assert.equal(calls[1].url, "/api/v1/admin/attachments/att_0123456789abcdef0123456789abcdef");
  assert.equal(calls[1].headers.get("X-CSRF-Token"), "csrf-att-test");
  assert.deepEqual(JSON.parse(calls[1].body ?? "{}"), { reason: "abuse takedown" });
});

test("MockOpsAPIClient enforces RBAC on attachment stats and takedown without leaking sensitive metadata", async () => {
  const mock = new MockOpsAPIClient({ role: "viewer" });
  const initialStats = await mock.getAttachmentStats();
  assert.equal(initialStats.backend, "local_disk");
  assert.equal(initialStats.total_count, 4);
  assert.equal(initialStats.referenced_count, 3);
  assert.equal(initialStats.orphan_count, 1);

  const rawStats = JSON.stringify(initialStats);
  assert.ok(!rawStats.includes("/var/"));
  assert.ok(!rawStats.includes("recipient_identity"));
  assert.ok(!rawStats.includes("uploader_identity"));

  await assert.rejects(
    () => mock.deleteAttachment("att_11112222333344445555666677778888", "nope"),
    (err: unknown) => err instanceof OpsAPIError && err.status === 403,
  );

  mock.setRole("moderator");
  await assert.rejects(
    () => mock.deleteAttachment("not-valid"),
    (err: unknown) => err instanceof OpsAPIError && err.status === 400 && err.code === "invalid_attachment_id",
  );
  await assert.rejects(
    () => mock.deleteAttachment("att_99999999999999999999999999999999"),
    (err: unknown) => err instanceof OpsAPIError && err.status === 404 && err.code === "attachment_not_found",
  );

  const deleted = await mock.deleteAttachment("att_11112222333344445555666677778888", "dm abuse");
  assert.equal(deleted.id, "att_11112222333344445555666677778888");
  assert.equal(deleted.deleted, true);

  const afterStats = await mock.getAttachmentStats();
  assert.equal(afterStats.total_count, 3);
  assert.equal(afterStats.by_scope.direct, 0);

  const audit = await mock.listAudit({ action: "admin.attachment.delete" });
  assert.equal(audit.entries.length, 1);
  assert.equal(audit.entries[0].target, "att_11112222333344445555666677778888");
  assert.equal(audit.entries[0].reason, "dm abuse");
  assert.equal(audit.entries[0].metadata?.recipient_identity, undefined);
  assert.equal(audit.entries[0].metadata?.uploader_identity, undefined);
});

test("attachmentModel validates IDs, role gating, quotas, and breakdowns", () => {
  assert.equal(canDeleteAttachments("viewer"), false);
  assert.equal(canDeleteAttachments("moderator"), true);
  assert.equal(canDeleteAttachments("admin"), true);

  assert.equal(isValidAttachmentId("att_0123456789abcdef0123456789abcdef"), true);
  assert.equal(isValidAttachmentId("att_0123456789ABCDEF0123456789abcdef"), false);
  assert.equal(isValidAttachmentId("att_short"), false);

  assert.equal(formatByteSize(0), "0 B");
  assert.equal(formatByteSize(512), "512 B");
  assert.equal(formatByteSize(2048), "2.00 KiB");
  assert.equal(formatByteSize(15 * 1024 * 1024), "15.0 MiB");

  assert.equal(computeQuotaPercent(500, 0), null);
  assert.equal(computeQuotaPercent(250, 1000), 25);
  assert.equal(computeQuotaPercent(2000, 1000), 100);

  const mimeRows = buildMimeBreakdown({
    backend: "local_disk",
    total_count: 2,
    referenced_count: 2,
    orphan_count: 0,
    total_bytes: 3000,
    original_bytes: 2500,
    thumb_bytes: 500,
    max_total_bytes: 0,
    max_uploader_bytes: 0,
    by_mime_type: { "image/png": 1, "application/octet-stream": 1 },
    bytes_by_mime_type: { "image/png": 1000, "application/octet-stream": 2000 },
    by_scope: { channel: 1, direct: 1 },
  });
  assert.equal(mimeRows[0].mimeType, "application/octet-stream");
  assert.equal(mimeRows[1].mimeType, "image/png");

  const scopeRows = buildScopeBreakdown({
    backend: "local_disk",
    total_count: 2,
    referenced_count: 2,
    orphan_count: 0,
    total_bytes: 3000,
    original_bytes: 2500,
    thumb_bytes: 500,
    max_total_bytes: 0,
    max_uploader_bytes: 0,
    by_mime_type: {},
    bytes_by_mime_type: {},
    by_scope: { channel: 1, direct: 1 },
  });
  assert.deepEqual(
    scopeRows.map((r) => [r.scope, r.count]),
    [
      ["channel", 1],
      ["tree", 0],
      ["direct", 1],
      ["unbound", 0],
    ],
  );
});
