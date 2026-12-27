import assert from "node:assert/strict";
import { test } from "node:test";

import { CSRF_HEADER_NAME, HttpOpsAPIClient, OpsAPIError } from "../src/api/client.ts";
import { MockOpsAPIClient } from "../src/api/mock.ts";
import type { MediaNode } from "../src/api/types.ts";
import { canAccessRoute, parseRoute, routeHref, ROUTES } from "../src/app/routeUtils.ts";
import {
  buildCreateNodePayload,
  buildDeleteNodeOptions,
  buildUpdateNodePayload,
  canManageNodes,
  clearNodeDraftSecrets,
  createNodeDraft,
  getBoundChannelCount,
  getReassignCandidates,
  validateNodeDraft,
  validateNodeHttpUrl,
  validateNodeWSUrl,
} from "../src/features/nodes/nodeModel.ts";
import { t } from "../src/i18n/messages.ts";

function sampleNode(overrides: Partial<MediaNode> = {}): MediaNode {
  return {
    id: "edge-voice-eu",
    name: "EU Edge Voice",
    region: "eu-central-1",
    ws_url: "wss://eu-voice.media.example.invalid",
    has_api_key: true,
    api_key_hint: "****0002",
    has_api_secret: true,
    capabilities: ["voice"],
    enabled: true,
    is_default: false,
    priority: 80,
    max_rooms: 50,
    health_status: "healthy",
    health_latency_ms: 28,
    last_probe_at: "2026-12-24T11:49:00Z",
    voice_channel_count: 1,
    stream_channel_count: 0,
    created_at: "2026-12-05T08:00:00Z",
    updated_at: "2026-12-24T11:49:00Z",
    ...overrides,
  };
}

test("nodes route is registered with viewer read access and EN/ZH labels", () => {
  assert.equal(parseRoute("#/nodes"), "nodes");
  assert.equal(parseRoute("#/nodes?tab=health"), "nodes");
  assert.equal(routeHref("nodes"), "#/nodes");
  assert.ok(ROUTES.some((r) => r.id === "nodes" && r.minRole === "viewer" && r.implemented));
  assert.equal(canAccessRoute("viewer", "nodes"), true);
  assert.equal(canAccessRoute("moderator", "nodes"), true);
  assert.equal(canAccessRoute("admin", "nodes"), true);
  assert.equal(canManageNodes("viewer"), false);
  assert.equal(canManageNodes("moderator"), false);
  assert.equal(canManageNodes("admin"), true);
  assert.equal(t("en", "nav.nodes"), "Media Nodes");
  assert.equal(t("zh", "nav.nodes"), "媒体节点");
});

test("node URL and draft validation rejects invalid schemes, userinfo, and missing capabilities", () => {
  assert.equal(validateNodeWSUrl("wss://livekit.example.invalid"), true);
  assert.equal(validateNodeWSUrl("ws://localhost:7880"), true);
  assert.equal(validateNodeWSUrl("https://livekit.example.invalid"), false);
  assert.equal(validateNodeWSUrl("wss://user:pass@livekit.example.invalid"), false);
  assert.equal(validateNodeWSUrl("wss://"), false);
  assert.equal(validateNodeWSUrl(""), false);

  assert.equal(validateNodeHttpUrl(""), true);
  assert.equal(validateNodeHttpUrl("https://api.example.invalid"), true);
  assert.equal(validateNodeHttpUrl("http://127.0.0.1:7880"), true);
  assert.equal(validateNodeHttpUrl("wss://api.example.invalid"), false);
  assert.equal(validateNodeHttpUrl("https://user:pass@api.example.invalid"), false);

  const blankCreate = createNodeDraft();
  assert.equal(validateNodeDraft({ ...blankCreate, id: "BAD ID" }, false), "invalid_id");
  assert.equal(validateNodeDraft({ ...blankCreate, id: "good-id" }, false), "invalid_name");
  assert.equal(
    validateNodeDraft(
      {
        ...blankCreate,
        id: "node-1",
        name: "Node 1",
        wsUrl: "wss://node-1.example.invalid",
        apiKey: "key123",
        apiSecret: "secret123",
        capVoice: false,
        capStream: false,
      },
      false,
    ),
    "missing_capability",
  );
  assert.equal(
    validateNodeDraft(
      {
        ...blankCreate,
        id: "node-1",
        name: "Node 1",
        wsUrl: "wss://node-1.example.invalid",
        apiKey: "key123",
        apiSecret: "",
      },
      false,
    ),
    "missing_api_secret",
  );
  assert.equal(
    validateNodeDraft(
      {
        ...blankCreate,
        id: "node-1",
        name: "Node 1",
        wsUrl: "wss://node-1.example.invalid",
        apiKey: "",
        apiSecret: "secret123",
      },
      false,
    ),
    "missing_api_key",
  );
});

test("buildCreateNodePayload and buildUpdateNodePayload keep credentials strictly write-only", () => {
  const createRes = buildCreateNodePayload({
    ...createNodeDraft(),
    id: "edge-apac",
    name: "APAC Edge",
    region: "ap-northeast-1",
    wsUrl: "wss://apac.example.invalid/",
    apiUrl: "https://apac-api.example.invalid/",
    apiKey: "mock_key_apac_9999",
    apiSecret: "mock-secret-apac",
    capVoice: true,
    capStream: false,
    priority: "50",
    maxRooms: "40",
  });
  assert.equal(createRes.ok, true);
  if (createRes.ok) {
    assert.deepEqual(createRes.payload, {
      id: "edge-apac",
      name: "APAC Edge",
      region: "ap-northeast-1",
      ws_url: "wss://apac.example.invalid",
      api_url: "https://apac-api.example.invalid",
      api_key: "mock_key_apac_9999",
      api_secret: "mock-secret-apac",
      capabilities: ["voice"],
      enabled: true,
      priority: 50,
      max_rooms: 40,
    });
  }

  const existing = sampleNode();
  const editDraft = createNodeDraft(existing);
  assert.equal(editDraft.apiKey, "");
  assert.equal(editDraft.apiSecret, "");

  // Unchanged edit -> no_changes
  assert.deepEqual(buildUpdateNodePayload(existing, editDraft), {
    ok: false,
    error: "no_changes",
  });

  // Changing name without touching secret must OMIT api_secret and api_key completely.
  const renameRes = buildUpdateNodePayload(existing, {
    ...editDraft,
    name: "EU Edge Voice v2",
  });
  assert.equal(renameRes.ok, true);
  if (renameRes.ok) {
    assert.deepEqual(renameRes.payload, { name: "EU Edge Voice v2" });
    assert.equal("api_secret" in renameRes.payload, false);
    assert.equal("api_key" in renameRes.payload, false);
    assert.equal(renameRes.secretRotated, false);
  }

  // Explicitly typing a new api_secret rotates it.
  const rotateRes = buildUpdateNodePayload(existing, {
    ...editDraft,
    apiSecret: "new-rotated-secret",
  });
  assert.equal(rotateRes.ok, true);
  if (rotateRes.ok) {
    assert.deepEqual(rotateRes.payload, { api_secret: "new-rotated-secret" });
    assert.equal(rotateRes.secretRotated, true);
  }

  // clearNodeDraftSecrets scrubs both credential fields cleanly.
  const scrubbed = clearNodeDraftSecrets({
    ...editDraft,
    apiKey: "temp-key",
    apiSecret: "temp-secret",
  });
  assert.equal(scrubbed.apiKey, "");
  assert.equal(scrubbed.apiSecret, "");
});

test("getReassignCandidates filters out disabled and incompatible nodes", () => {
  const def = sampleNode({ id: "default", is_default: true, capabilities: ["voice", "stream"] });
  const target = sampleNode({
    id: "busy-node",
    capabilities: ["voice", "stream"],
    voice_channel_count: 1,
    stream_channel_count: 1,
  });
  const voiceOnly = sampleNode({ id: "voice-only", capabilities: ["voice"] });
  const disabledDual = sampleNode({
    id: "disabled-dual",
    capabilities: ["voice", "stream"],
    enabled: false,
  });
  const healthyDual = sampleNode({ id: "dual-2", capabilities: ["voice", "stream"] });

  assert.deepEqual(getBoundChannelCount(target), { voice: 1, stream: 1, total: 2 });
  const cands = getReassignCandidates(target, [def, target, voiceOnly, disabledDual, healthyDual]);
  assert.deepEqual(
    cands.map((n) => n.id),
    ["default", "dual-2"],
  );

  assert.deepEqual(buildDeleteNodeOptions("none", ""), { ok: true, options: undefined });
  assert.deepEqual(buildDeleteNodeOptions("force", ""), { ok: true, options: { force: true } });
  assert.deepEqual(buildDeleteNodeOptions("reassign", "  "), {
    ok: false,
    error: "missing_reassign_target",
  });
  assert.deepEqual(buildDeleteNodeOptions("reassign", "default"), {
    ok: true,
    options: { reassign_to: "default" },
  });
});

test("MockOpsAPIClient enforces redaction, CRUD, duplicate guards, delete guards, RBAC, and probe", async () => {
  const viewerClient = new MockOpsAPIClient({ role: "viewer" });
  const initialList = await viewerClient.listMediaNodes();
  assert.equal(initialList.items.length, 3);
  for (const node of initialList.items) {
    assert.equal("api_secret" in node, false);
    assert.equal("api_key" in node, false);
    assert.equal(node.has_api_secret, true);
    assert.match(node.api_key_hint ?? "", /^\*{4}/);
  }
  await assert.rejects(
    () =>
      viewerClient.createMediaNode({
        id: "nope",
        name: "Nope",
        ws_url: "wss://nope.example.invalid",
        api_key: "key_nope_1",
        api_secret: "secret_nope",
        capabilities: ["voice"],
      }),
    (err: unknown) => err instanceof OpsAPIError && err.status === 403 && err.code === "forbidden",
  );
  await assert.rejects(
    () => viewerClient.probeMediaNode("default"),
    (err: unknown) => err instanceof OpsAPIError && err.status === 403 && err.code === "forbidden",
  );

  const modClient = new MockOpsAPIClient({ role: "moderator" });
  await assert.rejects(
    () => modClient.updateChannel("ch-ops", { voice_node_id: "edge-voice-eu" }),
    (err: unknown) => err instanceof OpsAPIError && err.status === 403 && err.code === "forbidden",
  );

  const adminClient = new MockOpsAPIClient({ role: "admin" });

  // Duplicate ID & duplicate API key rejected (409)
  await assert.rejects(
    () =>
      adminClient.createMediaNode({
        id: "edge-voice-eu",
        name: "Dup ID",
        ws_url: "wss://dup.example.invalid",
        api_key: "unique_key_1234",
        api_secret: "sec",
        capabilities: ["voice"],
      }),
    (err: unknown) =>
      err instanceof OpsAPIError && err.status === 409 && err.code === "node_already_exists",
  );
  await assert.rejects(
    () =>
      adminClient.createMediaNode({
        id: "new-node",
        name: "Dup Key",
        ws_url: "wss://dup.example.invalid",
        api_key: "mock_key_eu_voice_0002",
        api_secret: "sec",
        capabilities: ["voice"],
      }),
    (err: unknown) =>
      err instanceof OpsAPIError && err.status === 409 && err.code === "duplicate_api_key",
  );

  // Default node delete / disable protected (400)
  await assert.rejects(
    () => adminClient.deleteMediaNode("default"),
    (err: unknown) =>
      err instanceof OpsAPIError && err.status === 400 && err.code === "default_node_protected",
  );
  await assert.rejects(
    () => adminClient.updateMediaNode("default", { enabled: false }),
    (err: unknown) =>
      err instanceof OpsAPIError && err.status === 400 && err.code === "default_node_protected",
  );

  // In-use delete & disable guard (409)
  await assert.rejects(
    () => adminClient.deleteMediaNode("stream-gpu-us"),
    (err: unknown) => err instanceof OpsAPIError && err.status === 409 && err.code === "node_in_use",
  );
  await assert.rejects(
    () => adminClient.updateMediaNode("stream-gpu-us", { enabled: false }),
    (err: unknown) => err instanceof OpsAPIError && err.status === 409 && err.code === "node_in_use",
  );

  // Create + probe + reassign delete flow
  const created = await adminClient.createMediaNode({
    id: "backup-dual",
    name: "Backup Dual",
    region: "us-central-1",
    ws_url: "wss://backup.example.invalid",
    api_key: "mock_key_backup_7777",
    api_secret: "mock-secret-backup",
    capabilities: ["voice", "stream"],
  });
  assert.equal("api_secret" in created, false);
  assert.equal(created.api_key_hint, "****7777");

  const probe = await adminClient.probeMediaNode("backup-dual");
  assert.equal(probe.node_id, "backup-dual");
  assert.equal(probe.status, "healthy");

  const delReassign = await adminClient.deleteMediaNode("stream-gpu-us", {
    reassign_to: "backup-dual",
  });
  assert.equal(delReassign.deleted, true);
  assert.equal(delReassign.reassigned_channels, 1);
  assert.equal(delReassign.reassigned_to, "backup-dual");

  const channelsAfter = await adminClient.listChannels();
  const lobby = channelsAfter.channels.find((c) => c.id === "ch-lobby")!;
  assert.equal(lobby.stream_node_id, "backup-dual");

  // Force delete resets bindings back to default (undefined)
  const delForce = await adminClient.deleteMediaNode("edge-voice-eu", { force: true });
  assert.equal(delForce.deleted, true);
  assert.equal(delForce.reassigned_channels, 1);
  const channelsForce = await adminClient.listChannels();
  const gaming = channelsForce.channels.find((c) => c.id === "ch-gaming")!;
  assert.equal(gaming.voice_node_id, undefined);

  // Degraded scenario probe returns unhealthy
  const degradedClient = new MockOpsAPIClient({ scenario: "degraded-livekit", role: "admin" });
  const degradedProbe = await degradedClient.probeMediaNode("default");
  assert.equal(degradedProbe.status, "unhealthy");
  assert.ok(degradedProbe.error_message);
});

test("HttpOpsAPIClient calls media node endpoints with CSRF and query parameters", async () => {
  const calls: Array<{ url: string; method: string; csrf: string | null; body: string }> = [];
  const client = new HttpOpsAPIClient({
    csrfToken: "csrf-nodes",
    fetchImpl: async (input, init) => {
      calls.push({
        url: String(input),
        method: init?.method ?? "GET",
        csrf: new Headers(init?.headers).get(CSRF_HEADER_NAME),
        body: String(init?.body ?? ""),
      });
      if (String(input).endsWith("/probe")) {
        return new Response(
          JSON.stringify({
            node_id: "node/a",
            status: "healthy",
            latency_ms: 12,
            room_count: 3,
            probed_at: "2026-12-27T00:00:00Z",
          }),
          { status: 200, headers: { "Content-Type": "application/json" } },
        );
      }
      if ((init?.method ?? "GET") === "DELETE") {
        return new Response(
          JSON.stringify({
            deleted: true,
            node_id: "node/a",
            reassigned_channels: 1,
            reassigned_to: "default",
          }),
          { status: 200, headers: { "Content-Type": "application/json" } },
        );
      }
      return new Response(JSON.stringify({ items: [] }), {
        status: 200,
        headers: { "Content-Type": "application/json" },
      });
    },
  });

  await client.listMediaNodes();
  await client.probeMediaNode("node/a");
  await client.deleteMediaNode("node/a", { reassign_to: "default" });

  assert.equal(calls[0].url, "/api/v1/admin/nodes");
  assert.equal(calls[0].method, "GET");

  assert.equal(calls[1].url, "/api/v1/admin/nodes/node%2Fa/probe");
  assert.equal(calls[1].method, "POST");
  assert.equal(calls[1].csrf, "csrf-nodes");

  assert.equal(calls[2].url, "/api/v1/admin/nodes/node%2Fa?reassign_to=default");
  assert.equal(calls[2].method, "DELETE");
  assert.equal(calls[2].csrf, "csrf-nodes");
});
