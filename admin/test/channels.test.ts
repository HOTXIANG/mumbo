import assert from "node:assert/strict";
import { test } from "node:test";

import { CSRF_HEADER_NAME, HttpOpsAPIClient, OpsAPIError } from "../src/api/client.ts";
import { MockOpsAPIClient } from "../src/api/mock.ts";
import type { Channel, MediaNode } from "../src/api/types.ts";
import {
  buildChannelUpdatePatch,
  canEditChannels,
  collectDescendantIds,
  createChannelEditDraft,
  deriveChannelsFromRooms,
  filterChannelTree,
  formatAPIErrorMessage,
  isSplitNodeChannel,
  resolveEffectiveNodeIds,
  sortChannelsDeterministically,
} from "../src/features/channels/channelModel.ts";
import { t } from "../src/i18n/messages.ts";

function sampleChannels(): Channel[] {
  return [
    {
      id: "ch-b",
      parent_id: "root",
      name: "bravo",
      description: "Second branch",
      position: 1,
      max_users: 5,
      room_name: "mumbo-ch-b",
      created_at: "2026-12-01T00:00:00Z",
    },
    {
      id: "ch-a-2",
      parent_id: "ch-a",
      name: "Zulu",
      description: "Last child",
      position: 1,
      max_users: 0,
      room_name: "mumbo-ch-a-2",
      created_at: "2026-12-01T00:00:00Z",
    },
    {
      id: "ch-a-1",
      parent_id: "ch-a",
      name: "alpha",
      description: "Incident bridge",
      position: 1,
      max_users: 2,
      room_name: "mumbo-ch-a-1",
      created_at: "2026-12-01T00:00:00Z",
    },
    {
      id: "ch-a",
      parent_id: "root",
      name: "Alpha",
      description: "First branch",
      position: 1,
      max_users: 10,
      room_name: "mumbo-ch-a",
      created_at: "2026-12-01T00:00:00Z",
    },
    {
      id: "root",
      parent_id: null,
      name: "Root",
      description: "Default root",
      position: 0,
      max_users: 0,
      room_name: "mumbo-root",
      created_at: "2026-12-01T00:00:00Z",
    },
    {
      id: "ch-a-0",
      parent_id: "ch-a",
      name: "Beta",
      description: "Sorted before alpha/Zulu by position",
      position: 0,
      max_users: 4,
      room_name: "mumbo-ch-a-0",
      created_at: "2026-12-01T00:00:00Z",
    },
  ];
}

test("sortChannelsDeterministically orders by parent_id, position, name, and id", () => {
  const sorted = sortChannelsDeterministically(sampleChannels());
  assert.deepEqual(
    sorted.map((n) => `${n.depth}:${n.channel.id}`),
    [
      "0:root",
      "1:ch-a",
      "2:ch-a-0",
      "2:ch-a-1",
      "2:ch-a-2",
      "1:ch-b",
    ],
  );
  assert.equal(sorted[0].isRoot, true);
  assert.equal(sorted[1].childCount, 3);
  assert.equal(sorted[3].path, "Root / Alpha / alpha");
});

test("filterChannelTree matches name, id, room_name, description and keeps ancestors", () => {
  const sorted = sortChannelsDeterministically(sampleChannels());

  const byDesc = filterChannelTree(sorted, "incident bridge");
  assert.deepEqual(
    byDesc.map((n) => n.channel.id),
    ["root", "ch-a", "ch-a-1"],
  );

  const byRoom = filterChannelTree(sorted, "mumbo-ch-b");
  assert.deepEqual(
    byRoom.map((n) => n.channel.id),
    ["root", "ch-b"],
  );

  const empty = filterChannelTree(sorted, "nonexistent-xyz");
  assert.deepEqual(empty, []);

  const all = filterChannelTree(sorted, "   ");
  assert.equal(all.length, sorted.length);
});

test("collectDescendantIds detects nested descendants to prevent cycles", () => {
  const descendants = collectDescendantIds(sampleChannels(), "ch-a");
  assert.deepEqual(
    [...descendants].sort(),
    ["ch-a-0", "ch-a-1", "ch-a-2"],
  );
  assert.equal(descendants.has("ch-b"), false);
  assert.equal(descendants.has("root"), false);
});

test("buildChannelUpdatePatch validates fields and produces minimal atomic PATCH", () => {
  const channels = sampleChannels();
  const root = channels.find((c) => c.id === "root")!;
  const branch = channels.find((c) => c.id === "ch-a")!;

  assert.deepEqual(buildChannelUpdatePatch(branch, createChannelEditDraft(branch)), {
    ok: false,
    error: "no_changes",
  });

  const valid = buildChannelUpdatePatch(branch, {
    ...createChannelEditDraft(branch),
    description: "Updated description",
    maxUsers: "25",
  });
  assert.deepEqual(valid, {
    ok: true,
    patch: { description: "Updated description", max_users: 25 },
    changedFields: ["description", "max_users"],
  });

  // Root ignores name/parent changes in patch builder so edits to description/max_users succeed cleanly.
  const rootDescEdit = buildChannelUpdatePatch(root, {
    ...createChannelEditDraft(root),
    name: "RenamedRoot",
    parentId: "ch-a",
    description: "New root desc",
  });
  assert.deepEqual(rootDescEdit, {
    ok: true,
    patch: { description: "New root desc" },
    changedFields: ["description"],
  });

  assert.equal(
    buildChannelUpdatePatch(branch, { ...createChannelEditDraft(branch), name: "   " }).ok,
    false,
  );
  assert.equal(
    buildChannelUpdatePatch(branch, { ...createChannelEditDraft(branch), position: "-1" }).ok,
    false,
  );
  assert.equal(
    buildChannelUpdatePatch(branch, { ...createChannelEditDraft(branch), maxUsers: "abc" }).ok,
    false,
  );
  assert.equal(
    buildChannelUpdatePatch(branch, { ...createChannelEditDraft(branch), parentId: "" }).ok,
    false,
  );
});

test("MockOpsAPIClient surfaces 400 root/cycle, 403 viewer, 404 missing, and 409 duplicate errors", async () => {
  assert.equal(canEditChannels("viewer"), false);
  assert.equal(canEditChannels("moderator"), true);
  assert.equal(canEditChannels("admin"), true);
  // Fallback mode derived from /api/v1/admin/rooms must disable editing for every role.
  assert.equal(canEditChannels("viewer", true), false);
  assert.equal(canEditChannels("moderator", true), false);
  assert.equal(canEditChannels("admin", true), false);

  const viewerClient = new MockOpsAPIClient({ role: "viewer" });
  await assert.rejects(
    () => viewerClient.updateChannel("ch-lobby", { description: "denied" }),
    (err: unknown) => err instanceof OpsAPIError && err.status === 403 && err.code === "forbidden",
  );

  const modClient = new MockOpsAPIClient({ role: "moderator" });

  // 400: root protected
  await assert.rejects(
    () => modClient.updateChannel("root", { name: "NotRoot" }),
    (err: unknown) =>
      err instanceof OpsAPIError && err.status === 400 && err.code === "root_channel_protected",
  );
  await assert.rejects(
    () => modClient.updateChannel("root", { parent_id: "ch-lobby" }),
    (err: unknown) =>
      err instanceof OpsAPIError && err.status === 400 && err.code === "root_channel_protected",
  );

  // 400: self-cycle and descendant-cycle
  await assert.rejects(
    () => modClient.updateChannel("ch-ops", { parent_id: "ch-ops" }),
    (err: unknown) =>
      err instanceof OpsAPIError && err.status === 400 && err.code === "channel_cycle",
  );
  await assert.rejects(
    () => modClient.updateChannel("ch-ops", { parent_id: "ch-ops-warroom" }),
    (err: unknown) =>
      err instanceof OpsAPIError && err.status === 400 && err.code === "channel_cycle",
  );

  // 404: missing channel / parent
  await assert.rejects(
    () => modClient.updateChannel("ch-missing", { description: "nope" }),
    (err: unknown) =>
      err instanceof OpsAPIError && err.status === 404 && err.code === "channel_not_found",
  );
  await assert.rejects(
    () => modClient.updateChannel("ch-lobby", { parent_id: "ch-missing" }),
    (err: unknown) =>
      err instanceof OpsAPIError && err.status === 404 && err.code === "parent_not_found",
  );

  // 409: duplicate sibling name (case-insensitive)
  await assert.rejects(
    () => modClient.updateChannel("ch-lobby", { name: "operations" }),
    (err: unknown) =>
      err instanceof OpsAPIError && err.status === 409 && err.code === "duplicate_channel_name",
  );

  // Successful atomic update persists
  const updated = await modClient.updateChannel("ch-ops-warroom", {
    max_users: 4,
    description: "Expanded incident bridge",
  });
  assert.equal(updated.max_users, 4);
  assert.equal(updated.description, "Expanded incident bridge");

  // formatAPIErrorMessage exposes status + code + message cleanly
  const msg = formatAPIErrorMessage(
    new OpsAPIError(409, "duplicate_channel_name", "sibling exists"),
    "fallback",
  );
  assert.equal(msg, "409 (duplicate_channel_name): sibling exists");
});

test("HttpOpsAPIClient sends PATCH /api/v1/admin/channels/{id} with CSRF and encodes ID", async () => {
  let capturedUrl = "";
  let capturedMethod = "";
  let capturedCsrf: string | null = null;
  let capturedBody = "";

  const client = new HttpOpsAPIClient({
    csrfToken: "csrf-xyz",
    fetchImpl: async (input, init) => {
      capturedUrl = String(input);
      capturedMethod = init?.method ?? "GET";
      capturedCsrf = new Headers(init?.headers).get(CSRF_HEADER_NAME);
      capturedBody = String(init?.body ?? "");
      return new Response(
        JSON.stringify({
          id: "ch/special",
          parent_id: "root",
          name: "Ops",
          description: "Desc",
          position: 1,
          max_users: 8,
          room_name: "mumbo-ops",
          created_at: "2026-12-01T00:00:00Z",
        }),
        { status: 200, headers: { "Content-Type": "application/json" } },
      );
    },
  });

  await client.updateChannel("ch/special", { max_users: 8 });
  assert.equal(capturedUrl, "/api/v1/admin/channels/ch%2Fspecial");
  assert.equal(capturedMethod, "PATCH");
  assert.equal(capturedCsrf, "csrf-xyz");
  assert.deepEqual(JSON.parse(capturedBody), { max_users: 8 });
});

test("deriveChannelsFromRooms provides fallback mapping when /api/v1/channels is 404", () => {
  const derived = deriveChannelsFromRooms([
    {
      room_name: "mumbo-root",
      channel_id: "root",
      channel_name: "Root",
      num_participants: 2,
      max_participants: 0,
      active: true,
    },
    {
      room_name: "mumbo-unmapped",
      num_participants: 1,
      max_participants: 0,
      active: true,
    },
    {
      room_name: "mumbo-ch-ops",
      channel_id: "ch-ops",
      channel_name: "Operations",
      num_participants: 3,
      max_participants: 10,
      active: true,
    },
  ]);

  assert.deepEqual(
    derived.map((c) => ({ id: c.id, parent_id: c.parent_id, max_users: c.max_users })),
    [
      { id: "root", parent_id: null, max_users: 0 },
      { id: "ch-ops", parent_id: "root", max_users: 10 },
    ],
  );
  assert.match(t("en", "channels.fallbackNotice"), /Editing is disabled/i);
  assert.match(t("zh", "channels.fallbackNotice"), /已禁用编辑/);
});

test("channelModel computes voice/stream node patches and split-node routing accurately", () => {
  const nodes: MediaNode[] = [
    {
      id: "default",
      name: "Default",
      ws_url: "wss://default.example.invalid",
      has_api_key: true,
      has_api_secret: true,
      capabilities: ["voice", "stream"],
      enabled: true,
      is_default: true,
      priority: 100,
      max_rooms: 0,
      health_status: "healthy",
      health_latency_ms: 10,
      created_at: "2026-12-01T00:00:00Z",
      updated_at: "2026-12-01T00:00:00Z",
    },
    {
      id: "edge-voice-eu",
      name: "EU Voice",
      ws_url: "wss://eu.example.invalid",
      has_api_key: true,
      has_api_secret: true,
      capabilities: ["voice"],
      enabled: true,
      is_default: false,
      priority: 80,
      max_rooms: 0,
      health_status: "healthy",
      health_latency_ms: 20,
      created_at: "2026-12-01T00:00:00Z",
      updated_at: "2026-12-01T00:00:00Z",
    },
    {
      id: "dual-apac",
      name: "APAC Dual",
      ws_url: "wss://apac.example.invalid",
      has_api_key: true,
      has_api_secret: true,
      capabilities: ["voice", "stream"],
      enabled: true,
      is_default: false,
      priority: 70,
      max_rooms: 0,
      health_status: "healthy",
      health_latency_ms: 30,
      created_at: "2026-12-01T00:00:00Z",
      updated_at: "2026-12-01T00:00:00Z",
    },
    {
      id: "stream-gpu-us",
      name: "Stream GPU",
      ws_url: "wss://stream.example.invalid",
      has_api_key: true,
      has_api_secret: true,
      capabilities: ["stream"],
      enabled: true,
      is_default: false,
      priority: 90,
      max_rooms: 0,
      health_status: "healthy",
      health_latency_ms: 40,
      created_at: "2026-12-01T00:00:00Z",
      updated_at: "2026-12-01T00:00:00Z",
    },
  ];

  const base: Channel = {
    id: "ch-1",
    parent_id: "root",
    name: "General",
    description: "",
    position: 0,
    max_users: 0,
    room_name: "mumbo-ch-1",
    created_at: "2026-12-01T00:00:00Z",
  };

  // Unbound -> default/default (unsplit)
  assert.deepEqual(resolveEffectiveNodeIds(base, nodes), {
    voiceNodeId: "default",
    streamNodeId: "default",
    isSplit: false,
    liveRoomName: "mumbo-live-ch-1",
  });
  assert.equal(isSplitNodeChannel(base, nodes), false);

  // Sharded voice on dual-capable node keeps stream unsplit on that node
  const dualChannel: Channel = { ...base, voice_node_id: "dual-apac" };
  assert.equal(isSplitNodeChannel(dualChannel, nodes), false);
  assert.equal(resolveEffectiveNodeIds(dualChannel, nodes).streamNodeId, "dual-apac");

  // Voice-only node falls back stream to default -> split
  const voiceOnlyCh: Channel = { ...base, voice_node_id: "edge-voice-eu" };
  assert.deepEqual(resolveEffectiveNodeIds(voiceOnlyCh, nodes), {
    voiceNodeId: "edge-voice-eu",
    streamNodeId: "default",
    isSplit: true,
    liveRoomName: "mumbo-live-ch-1",
  });

  // Explicit split channel
  const splitCh: Channel = {
    ...base,
    voice_node_id: "default",
    stream_node_id: "stream-gpu-us",
  };
  assert.equal(isSplitNodeChannel(splitCh, nodes), true);

  // Patch emits node diffs when allowed, skips when disallowed (moderator mode)
  const patchAllowed = buildChannelUpdatePatch(base, {
    ...createChannelEditDraft(base),
    voiceNodeId: "edge-voice-eu",
    streamNodeId: "stream-gpu-us",
  });
  assert.deepEqual(patchAllowed, {
    ok: true,
    patch: { voice_node_id: "edge-voice-eu", stream_node_id: "stream-gpu-us" },
    changedFields: ["voice_node_id", "stream_node_id"],
  });

  const patchDisallowed = buildChannelUpdatePatch(
    base,
    {
      ...createChannelEditDraft(base),
      description: "Edited by moderator",
      voiceNodeId: "edge-voice-eu",
    },
    { allowNodeBindings: false },
  );
  assert.deepEqual(patchDisallowed, {
    ok: true,
    patch: { description: "Edited by moderator" },
    changedFields: ["description"],
  });
});
