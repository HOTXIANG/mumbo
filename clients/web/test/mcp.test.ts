import assert from "node:assert/strict";
import { test } from "node:test";

import {
  MCP_PROTOCOL_VERSION,
  MumboServerMCPClient,
  MumboWebClientMCPBridge,
} from "../src/index.ts";

test("MumboWebClientMCPBridge implements canonical tools, resources, and prompts", () => {
  const bridge = new MumboWebClientMCPBridge({ platform: "web", serverUrl: "http://127.0.0.1:8080" });
  bridge.attachGlobalDebugBridge();
  assert.equal((globalThis as Record<string, unknown>).__MUMBO_MCP__, bridge);

  const init = bridge.handleRequest({ jsonrpc: "2.0", id: 1, method: "initialize", params: {} });
  assert.ok(init);
  assert.equal((init.result as { protocolVersion: string }).protocolVersion, MCP_PROTOCOL_VERSION);

  // Notifications produce no response.
  assert.equal(bridge.handleRequest({ jsonrpc: "2.0", method: "notifications/initialized" }), null);

  const tools = bridge.handleRequest({ jsonrpc: "2.0", id: 2, method: "tools/list" });
  assert.equal(((tools?.result as { tools: unknown[] }).tools).length, 19);

  const qosEmpty = bridge.handleRequest({
    jsonrpc: "2.0",
    id: 20,
    method: "tools/call",
    params: { name: "get_media_qos", arguments: {} },
  });
  const qosEmptyContent = (
    qosEmpty?.result as { structuredContent: { available: boolean; qos: unknown } }
  ).structuredContent;
  assert.equal(qosEmptyContent.available, false);
  assert.equal(qosEmptyContent.qos, null);

  // Sync channels, select, connect (token redacted in events), deafen=>mute.
  const sync = bridge.handleRequest({
    jsonrpc: "2.0",
    id: 3,
    method: "tools/call",
    params: {
      name: "client_sync_channels",
      arguments: {
        channels: [
          { id: "root", parent_id: null, name: "Root", room_name: "mumbo-root" },
          { id: "gen", parent_id: "root", name: "General", position: 1, room_name: "mumbo-gen" },
        ],
      },
    },
  });
  assert.equal(
    ((sync?.result as { structuredContent: { channel_count: number } }).structuredContent).channel_count,
    2,
  );

  bridge.handleRequest({
    jsonrpc: "2.0",
    id: 4,
    method: "tools/call",
    params: { name: "client_select_channel", arguments: { channel_id: "gen" } },
  });

  const conn = bridge.handleRequest({
    jsonrpc: "2.0",
    id: 5,
    method: "tools/call",
    params: {
      name: "client_connect",
      arguments: {
        channel_id: "gen",
        room_name: "mumbo-gen",
        url: "ws://127.0.0.1:7880",
        token: "secret-web-jwt",
        identity: "alice",
      },
    },
  });
  assert.equal(
    ((conn?.result as { structuredContent: { connection_state: { status: string } } }).structuredContent)
      .connection_state.status,
    "connected",
  );

  const audio = bridge.handleRequest({
    jsonrpc: "2.0",
    id: 6,
    method: "tools/call",
    params: { name: "client_set_audio_state", arguments: { muted: false, deafened: true } },
  });
  const audioState = (audio?.result as { structuredContent: { is_muted: boolean; is_deafened: boolean } })
    .structuredContent;
  assert.equal(audioState.is_deafened, true);
  assert.equal(audioState.is_muted, true);

  // Simulate participant upsert/list/remove.
  bridge.handleRequest({
    jsonrpc: "2.0",
    id: 7,
    method: "tools/call",
    params: {
      name: "client_simulate_participant",
      arguments: { action: "upsert", id: "bob", display_name: "Bob", channel_id: "gen", talking_state: "talking" },
    },
  });
  const parts = bridge.handleRequest({
    jsonrpc: "2.0",
    id: 8,
    method: "tools/call",
    params: { name: "client_list_participants", arguments: { channel_id: "gen" } },
  });
  assert.equal(((parts?.result as { structuredContent: { count: number } }).structuredContent).count, 1);

  bridge.handleRequest({
    jsonrpc: "2.0",
    id: 9,
    method: "tools/call",
    params: { name: "client_simulate_participant", arguments: { action: "remove", id: "bob" } },
  });

  // Event log must never leak raw JWT token.
  const ev = bridge.handleRequest({
    jsonrpc: "2.0",
    id: 10,
    method: "tools/call",
    params: { name: "client_list_events", arguments: { limit: 20 } },
  });
  assert.ok(!JSON.stringify(ev).includes("secret-web-jwt"));

  // Media QoS snapshot roundtrip, privacy check, and disconnect cleanup.
  bridge.setMediaQoS({
    connection_quality: "good",
    rtt_ms: 21.5,
    jitter_ms: 1.8,
    packet_loss_ratio: 0.005,
    bitrate_kbps: 48.0,
    audio_codec: "audio/opus",
    transport_type: "webtransport",
    ice_state: "connected",
    updated_at: "2026-12-24T16:00:00Z",
  });
  const qosLive = bridge.handleRequest({
    jsonrpc: "2.0",
    id: 21,
    method: "tools/call",
    params: { name: "get_media_qos", arguments: {} },
  });
  const qosLiveText = JSON.stringify(qosLive);
  assert.ok(!qosLiveText.includes("secret-web-jwt"));
  assert.ok(!qosLiveText.includes("127.0.0.1"));
  const qosLiveContent = (
    qosLive?.result as {
      structuredContent: {
        available: boolean;
        qos: { transport_type: string; ice_state: string; connection_quality: string };
      };
    }
  ).structuredContent;
  assert.equal(qosLiveContent.available, true);
  assert.equal(qosLiveContent.qos.transport_type, "webtransport");
  assert.equal(qosLiveContent.qos.ice_state, "connected");
  assert.equal(qosLiveContent.qos.connection_quality, "good");

  // Exercise PTT, chat, local participant audio, devices, bookmarks, and RPC validation.
  const ptt = bridge.handleRequest({
    jsonrpc: "2.0",
    id: 30,
    method: "tools/call",
    params: { name: "client_set_transmit_mode", arguments: { transmit_mode: "ptt", transmitting: true } },
  });
  assert.equal(
    ((ptt?.result as { structuredContent: { is_transmitting: boolean } }).structuredContent).is_transmitting,
    true,
  );
  const chatSend = bridge.handleRequest({
    jsonrpc: "2.0",
    id: 31,
    method: "tools/call",
    params: { name: "client_send_chat", arguments: { channel_id: "gen", text: "hi web" } },
  });
  assert.equal(((chatSend?.result as { structuredContent: { text: string } }).structuredContent).text, "hi web");
  const chatList = bridge.handleRequest({
    jsonrpc: "2.0",
    id: 32,
    method: "tools/call",
    params: { name: "client_list_chat", arguments: { channel_id: "gen" } },
  });
  assert.equal(((chatList?.result as { structuredContent: { count: number } }).structuredContent).count, 1);

  const pa = bridge.handleRequest({
    jsonrpc: "2.0",
    id: 33,
    method: "tools/call",
    params: { name: "client_set_participant_audio", arguments: { participant_id: "bob", local_muted: true, local_volume: 5 } },
  });
  assert.equal(((pa?.result as { structuredContent: { local_volume: number } }).structuredContent).local_volume, 2);

  const dev = bridge.handleRequest({
    jsonrpc: "2.0",
    id: 34,
    method: "tools/call",
    params: { name: "client_select_audio_device", arguments: { kind: "input", device_id: "loopback-input" } },
  });
  assert.equal(
    ((dev?.result as { structuredContent: { selected_device_id: string } }).structuredContent).selected_device_id,
    "loopback-input",
  );

  const bm = bridge.handleRequest({
    jsonrpc: "2.0",
    id: 35,
    method: "tools/call",
    params: { name: "client_manage_bookmarks", arguments: { action: "add", id: "b1", base_url: "http://127.0.0.1:8080", identity: "alice" } },
  });
  assert.equal(((bm?.result as { structuredContent: { count: number } }).structuredContent).count, 1);

  const badRpc = bridge.handleRequest({
    jsonrpc: "2.0",
    id: 36,
    method: "tools/call",
    params: { name: "client_simulate_rpc", arguments: { method: "lk.rpc.nope", payload: "{}" } },
  });
  assert.equal((badRpc?.result as { isError: boolean }).isError, true);

  const okRpc = bridge.handleRequest({
    jsonrpc: "2.0",
    id: 37,
    method: "tools/call",
    params: { name: "client_simulate_rpc", arguments: { method: "mumbo.rpc.ping", payload: "{}" } },
  });
  assert.equal(((okRpc?.result as { structuredContent: { accepted: boolean } }).structuredContent).accepted, true);

  // Resources & prompts.
  for (const uri of [
    "mumbo-client://state",
    "mumbo-client://channels",
    "mumbo-client://participants",
    "mumbo-client://events",
    "mumbo-client://media-qos",
    "mumbo-client://chat",
    "mumbo-client://audio",
  ]) {
    const rr = bridge.handleRequest({ jsonrpc: "2.0", id: 11, method: "resources/read", params: { uri } });
    assert.equal(rr?.error, undefined);
  }
  bridge.handleRequest({
    jsonrpc: "2.0",
    id: 22,
    method: "tools/call",
    params: { name: "client_disconnect", arguments: {} },
  });
  const qosAfterDisconnect = bridge.handleRequest({
    jsonrpc: "2.0",
    id: 23,
    method: "tools/call",
    params: { name: "get_media_qos", arguments: {} },
  });
  assert.equal(
    (qosAfterDisconnect?.result as { structuredContent: { available: boolean } }).structuredContent.available,
    false,
  );
  for (const name of ["diagnose_client_session", "verify_channel_tree_ui"]) {
    const pr = bridge.handleRequest({ jsonrpc: "2.0", id: 12, method: "prompts/get", params: { name } });
    assert.equal(pr?.error, undefined);
  }
});

test("MumboServerMCPClient manages session headers and auth token", async () => {
  const seen: Array<{ method: string; auth: string | null; sid: string | null; body?: string }> = [];
  const mockFetch: typeof fetch = async (_url, init) => {
    const headers = new Headers(init?.headers);
    seen.push({
      method: init?.method ?? "GET",
      auth: headers.get("Authorization"),
      sid: headers.get("Mcp-Session-Id"),
      body: typeof init?.body === "string" ? init.body : undefined,
    });
    if (init?.method === "DELETE") {
      return new Response(null, { status: 204 });
    }
    const parsed = JSON.parse(String(init?.body ?? "{}")) as { id?: number; method: string };
    if (parsed.id === undefined) {
      return new Response(null, { status: 202, headers: { "Mcp-Session-Id": "sess-1" } });
    }
    return new Response(
      JSON.stringify({
        jsonrpc: "2.0",
        id: parsed.id,
        result:
          parsed.method === "initialize"
            ? { protocolVersion: MCP_PROTOCOL_VERSION, capabilities: {}, serverInfo: { name: "mumbo-server", version: "0.1.0" } }
            : {},
      }),
      { status: 200, headers: { "Content-Type": "application/json", "Mcp-Session-Id": "sess-1" } },
    );
  };

  const client = new MumboServerMCPClient("http://127.0.0.1:8080/mcp", {
    authToken: "dev-bearer",
    fetchImpl: mockFetch,
  });

  const init = await client.initialize();
  assert.equal(init.serverInfo.name, "mumbo-server");
  assert.equal(client.currentSessionId, "sess-1");

  await client.ping();
  assert.equal(seen[2].sid, "sess-1");
  assert.equal(seen[2].auth, "Bearer dev-bearer");

  await client.closeSession();
  assert.equal(client.currentSessionId, null);
  assert.equal(seen[3].method, "DELETE");
});

test("MumboWebClientMCPBridge enforces channel validation, cycle promotion, timestamp, and schema parity", () => {
  const bridge = new MumboWebClientMCPBridge({ platform: "web" });

  // Zero synced channels allows any non-empty channel_id.
  const initialSel = bridge.handleRequest({
    jsonrpc: "2.0",
    id: 1,
    method: "tools/call",
    params: { name: "client_select_channel", arguments: { channel_id: "bootstrap" } },
  });
  assert.equal((initialSel?.result as { isError?: boolean }).isError, undefined);
  assert.equal(bridge.getState().selected_channel_id, "bootstrap");

  // Sync cyclic channels, then unknown channel_id returns isError=true without mutating state.
  bridge.handleRequest({
    jsonrpc: "2.0",
    id: 2,
    method: "tools/call",
    params: {
      name: "client_sync_channels",
      arguments: {
        channels: [
          { id: "cyc-b", parent_id: "cyc-a", name: "Beta", room_name: "mumbo-cyc-b" },
          { id: "cyc-a", parent_id: "cyc-b", name: "Alpha", room_name: "mumbo-cyc-a" },
        ],
      },
    },
  });
  const badSel = bridge.handleRequest({
    jsonrpc: "2.0",
    id: 3,
    method: "tools/call",
    params: { name: "client_select_channel", arguments: { channel_id: "does-not-exist-999" } },
  });
  assert.equal((badSel?.result as { isError?: boolean }).isError, true);
  assert.equal(bridge.getState().selected_channel_id, "bootstrap");

  const treeResp = bridge.handleRequest({
    jsonrpc: "2.0",
    id: 4,
    method: "tools/call",
    params: { name: "client_get_channel_tree", arguments: {} },
  });
  const tree = (
    treeResp?.result as {
      structuredContent: { tree: Array<{ channel: { id: string }; children: Array<{ channel: { id: string } }> }> };
    }
  ).structuredContent.tree;
  assert.equal(tree[0].channel.id, "cyc-a");
  assert.equal(tree[0].children[0].channel.id, "cyc-b");

  // Events emit canonical ISO-8601 UTC "timestamp".
  const eventsResp = bridge.handleRequest({
    jsonrpc: "2.0",
    id: 5,
    method: "tools/call",
    params: { name: "client_list_events", arguments: { limit: 5 } },
  });
  const ev0 = (
    eventsResp?.result as { structuredContent: { events: Array<Record<string, unknown>> } }
  ).structuredContent.events[0];
  assert.equal(typeof ev0.timestamp, "string");
  assert.ok(String(ev0.timestamp).includes("T") && String(ev0.timestamp).endsWith("Z"));
  assert.equal(ev0.timestamp_ms, undefined);

  // tools/list inputSchema parity across the 11 canonical tools aligned by Issue #154.
  const toolsResp = bridge.handleRequest({ jsonrpc: "2.0", id: 6, method: "tools/list" });
  const tools = (toolsResp?.result as { tools: Array<{ name: string; inputSchema: Record<string, unknown> }> }).tools;
  assert.equal(tools.length, 19);
  const byName = new Map(tools.map((t) => [t.name, t.inputSchema]));
  for (const toolName of [
    "client_get_state",
    "client_get_channel_tree",
    "client_select_channel",
    "client_connect",
    "client_disconnect",
    "client_set_audio_state",
    "client_list_participants",
    "client_list_events",
    "client_sync_channels",
    "client_simulate_participant",
    "get_media_qos",
  ]) {
    assert.equal(byName.get(toolName)?.additionalProperties, false, `expected additionalProperties=false for ${toolName}`);
  }
  assert.equal(
    ((byName.get("client_select_channel")?.properties as Record<string, Record<string, unknown>>).channel_id).minLength,
    1,
  );
  for (const field of ["channel_id", "room_name", "url", "token", "identity"]) {
    assert.equal(
      ((byName.get("client_connect")?.properties as Record<string, Record<string, unknown>>)[field]).minLength,
      1,
    );
  }
  assert.equal(
    ((byName.get("client_simulate_participant")?.properties as Record<string, Record<string, unknown>>).id).minLength,
    1,
  );
  const limitSchema = (byName.get("client_list_events")?.properties as Record<string, Record<string, unknown>>).limit;
  assert.equal(limitSchema.minimum, 1);
  assert.equal(limitSchema.maximum, 256);
  assert.equal(limitSchema.default, 50);
  const syncItems = (
    (byName.get("client_sync_channels")?.properties as Record<string, Record<string, unknown>>).channels
  ).items as Record<string, unknown>;
  assert.equal(syncItems.type, "object");
  assert.deepEqual(syncItems.required, ["id", "name", "room_name"]);
  assert.deepEqual(
    ((syncItems.properties as Record<string, Record<string, unknown>>).parent_id).type,
    ["string", "null"],
  );

  // resources/list includes description on mumbo-client://media-qos.
  const resResp = bridge.handleRequest({ jsonrpc: "2.0", id: 7, method: "resources/list" });
  const resources = (resResp?.result as { resources: Array<{ uri: string; description?: string }> }).resources;
  const mediaQoS = resources.find((r) => r.uri === "mumbo-client://media-qos");
  assert.ok(mediaQoS?.description && mediaQoS.description.length > 0);
});

test("client_set_audio_state enforces deafened implies muted across calls", () => {
  const bridge = new MumboWebClientMCPBridge({ platform: "web" });

  const call = (id: number, args: Record<string, unknown>) => {
    const res = bridge.handleRequest({
      jsonrpc: "2.0",
      id,
      method: "tools/call",
      params: { name: "client_set_audio_state", arguments: args },
    });
    return (res?.result as { structuredContent: { is_muted: boolean; is_deafened: boolean } })
      .structuredContent;
  };

  assert.deepEqual(call(1, { deafened: true }), { is_muted: true, is_deafened: true });
  assert.deepEqual(call(2, { muted: false }), { is_muted: true, is_deafened: true });
  assert.deepEqual(call(3, { deafened: true, muted: false }), { is_muted: true, is_deafened: true });
  assert.deepEqual(call(4, { deafened: false }), { is_muted: true, is_deafened: false });
  assert.deepEqual(call(5, { deafened: true }), { is_muted: true, is_deafened: true });
  assert.deepEqual(call(6, { deafened: false, muted: false }), { is_muted: false, is_deafened: false });
});
