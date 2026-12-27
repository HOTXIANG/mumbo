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
  assert.equal(((tools?.result as { tools: unknown[] }).tools).length, 35);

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
    "mumbo-client://audio-health",
    "mumbo-client://direct-messages",
    "mumbo-client://social",
    "mumbo-client://voice-ai",
    "mumbo-client://live-stage",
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

  // tools/list inputSchema parity across the canonical tools.
  const toolsResp = bridge.handleRequest({ jsonrpc: "2.0", id: 6, method: "tools/list" });
  const tools = (toolsResp?.result as { tools: Array<{ name: string; inputSchema: Record<string, unknown> }> }).tools;
  assert.equal(tools.length, 35);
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
    "get_audio_health",
    "query_diagnostics_logs",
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

  // resources/list includes description on mumbo-client://media-qos and mumbo-client://audio-health.
  const resResp = bridge.handleRequest({ jsonrpc: "2.0", id: 7, method: "resources/list" });
  const resources = (resResp?.result as { resources: Array<{ uri: string; description?: string }> }).resources;
  assert.equal(resources.length, 12);
  const mediaQoS = resources.find((r) => r.uri === "mumbo-client://media-qos");
  assert.ok(mediaQoS?.description && mediaQoS.description.length > 0);
  const audioHealth = resources.find((r) => r.uri === "mumbo-client://audio-health");
  assert.ok(audioHealth?.description && audioHealth.description.length > 0);
});

test("get_audio_health, query_diagnostics_logs, and mumbo-client://audio-health enforce filtering and redaction", () => {
  const bridge = new MumboWebClientMCPBridge({ platform: "web" });

  // Unavailable by default with 5s watchdog threshold and 32-bucket zeroed histograms.
  const emptyHealth = bridge.handleRequest({
    jsonrpc: "2.0",
    id: 1,
    method: "tools/call",
    params: { name: "get_audio_health", arguments: {} },
  });
  const emptyContent = (
    emptyHealth?.result as {
      structuredContent: {
        available: boolean;
        watchdog: { stall_threshold_ms: number; stalled_directions: string[] };
        latency: { input: { buckets: number[] }; output: { buckets: number[] } };
      };
    }
  ).structuredContent;
  assert.equal(emptyContent.available, false);
  assert.equal(emptyContent.watchdog.stall_threshold_ms, 5000);
  assert.equal(emptyContent.latency.input.buckets.length, 32);
  assert.equal(emptyContent.latency.output.buckets.length, 32);

  // Inject audio health snapshot with stalled input and P95/P99 latency.
  bridge.setAudioHealth({
    watchdog: {
      is_active: true,
      is_monitoring: true,
      stall_threshold_ms: 5000,
      stalled_directions: ["input"],
      backoff_attempt: 2,
      next_recovery_allowed_in_ms: 2000,
      alert_emitted: true,
      input_ms_since_last_callback: 5400,
      output_ms_since_last_callback: 12,
    },
    input_latency: {
      sample_count: 64,
      avg_us: 120.5,
      max_us: 900.0,
      p95_us: 512.0,
      p99_us: 256.0, // sanitizer ensures p99 >= p95
      buckets: [0, 0, 10, 54],
    },
    output_latency: {
      sample_count: 64,
      avg_us: 90.0,
      max_us: 400.0,
      p95_us: 256.0,
      p99_us: 400.0,
      buckets: [0, 5, 59],
    },
    updated_at: "2026-12-24T22:50:00.000Z",
  });

  const liveHealth = bridge.handleRequest({
    jsonrpc: "2.0",
    id: 2,
    method: "tools/call",
    params: { name: "get_audio_health", arguments: {} },
  });
  const liveContent = (
    liveHealth?.result as {
      structuredContent: {
        available: boolean;
        watchdog: { stalled_directions: string[]; backoff_attempt: number };
        latency: { input: { p95_us: number; p99_us: number; buckets: number[] } };
      };
    }
  ).structuredContent;
  assert.equal(liveContent.available, true);
  assert.deepEqual(liveContent.watchdog.stalled_directions, ["input"]);
  assert.equal(liveContent.watchdog.backoff_attempt, 2);
  assert.equal(liveContent.latency.input.p95_us, 512);
  assert.equal(liveContent.latency.input.p99_us, 512);
  assert.equal(liveContent.latency.input.buckets.length, 32);

  // Resource matches.
  const res = bridge.handleRequest({
    jsonrpc: "2.0",
    id: 3,
    method: "resources/read",
    params: { uri: "mumbo-client://audio-health" },
  });
  const resText = (
    res?.result as { contents: Array<{ text: string }> }
  ).contents[0].text;
  assert.ok(resText.includes("\"stalled_directions\""));
  assert.ok(resText.includes("\"p95_us\": 512"));

  // Record sensitive diagnostics entries — must redact JWT, Bearer, password, secret, turn_credential, audio samples, and raw IPv4/IPv6.
  const fakeJwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjMifQ.secretSignatureXYZ";
  bridge.recordDiagnosticsLog(
    "warning",
    "audio",
    `stall from ws://192.168.42.99:7880 ws://[2001:db8::1]:7880 fe80::1%en0 ::ffff:192.0.2.1 Bearer my-bearer-secret password="my-super-password" secret=top-secret-val turn_credential=turn-secret-1 audio_samples=[0.1, -0.2, 0.3] jwt=${fakeJwt}`,
    {
      token: "raw-tok-123",
      password: "raw-pw-456",
      client_ip: "203.0.113.7",
      audio_samples: "[0.1, -0.2, 0.3]",
      room: "mumbo-lab",
    },
  );
  bridge.recordDiagnosticsLog("error", "security", "auth failed from 10.20.30.40", {});

  const audioWarn = bridge.handleRequest({
    jsonrpc: "2.0",
    id: 4,
    method: "tools/call",
    params: {
      name: "query_diagnostics_logs",
      arguments: { level: "warning", category: "audio", limit: 9999 },
    },
  });
  const audioWarnText = JSON.stringify(audioWarn);
  for (const leaked of [
    "192.168.42.99",
    "2001:db8::1",
    "fe80::1",
    "%en0",
    "::ffff:",
    "192.0.2.1",
    "203.0.113.7",
    "10.20.30.40",
    "my-bearer-secret",
    "my-super-password",
    "top-secret-val",
    "turn-secret-1",
    "0.1, -0.2, 0.3",
    fakeJwt,
    "raw-tok-123",
    "raw-pw-456",
    "[0.1, -0.2, 0.3]",
  ]) {
    assert.ok(!audioWarnText.includes(leaked), `Secret/IP leaked: ${leaked}`);
  }
  const audioWarnContent = (
    audioWarn?.result as {
      structuredContent: {
        count: number;
        filters: { limit: number; level: string; category: string };
        entries: Array<{ metadata: Record<string, string> }>;
      };
    }
  ).structuredContent;
  assert.equal(audioWarnContent.count, 1);
  assert.equal(audioWarnContent.filters.limit, 256);
  assert.equal(audioWarnContent.entries[0].metadata.room, "mumbo-lab");
  assert.equal(audioWarnContent.entries[0].metadata.audio_samples, "<redacted>");

  // Invalid filter returns isError=true.
  const badFilter = bridge.handleRequest({
    jsonrpc: "2.0",
    id: 5,
    method: "tools/call",
    params: { name: "query_diagnostics_logs", arguments: { level: "fatal" } },
  });
  assert.equal((badFilter?.result as { isError: boolean }).isError, true);

  // Disconnect clears audio health availability.
  bridge.handleRequest({
    jsonrpc: "2.0",
    id: 6,
    method: "tools/call",
    params: { name: "client_disconnect", arguments: {} },
  });
  const afterDisc = bridge.handleRequest({
    jsonrpc: "2.0",
    id: 7,
    method: "tools/call",
    params: { name: "get_audio_health", arguments: {} },
  });
  assert.equal(
    (afterDisc?.result as { structuredContent: { available: boolean } }).structuredContent.available,
    false,
  );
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

test("MumboWebClientMCPBridge canonical v2 covers presentation kinds, is_enterable guard, and all 14 new tools + 4 resources", () => {
  const bridge = new MumboWebClientMCPBridge({ platform: "web", serverUrl: "http://127.0.0.1:8080" });
  let nextId = 1;
  const callTool = (name: string, args: Record<string, unknown> = {}) => {
    const res = bridge.handleRequest({
      jsonrpc: "2.0",
      id: nextId++,
      method: "tools/call",
      params: { name, arguments: args },
    });
    return res?.result as { isError?: boolean; structuredContent?: Record<string, unknown>; content: Array<{ text: string }> };
  };
  const readRes = (uri: string) => {
    const res = bridge.handleRequest({
      jsonrpc: "2.0",
      id: nextId++,
      method: "resources/read",
      params: { uri },
    });
    assert.equal(res?.error, undefined);
    const contents = (res?.result as { contents: Array<{ text: string }> }).contents;
    return JSON.parse(contents[0].text) as Record<string, unknown>;
  };

  // Exact canonical v2 inventory (35 tools, 12 resources, 2 prompts).
  const expectedTools = [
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
    "get_audio_health",
    "query_diagnostics_logs",
    "client_set_transmit_mode",
    "client_send_chat",
    "client_list_chat",
    "client_set_participant_audio",
    "client_list_audio_devices",
    "client_select_audio_device",
    "client_manage_bookmarks",
    "client_simulate_rpc",
    "client_send_dm",
    "client_list_dms",
    "client_edit_message",
    "client_delete_message",
    "client_toggle_reaction",
    "client_set_typing",
    "client_mark_read",
    "client_set_social_relation",
    "client_set_channel_preference",
    "client_get_voice_ai",
    "client_set_voice_ai",
    "client_set_loopback",
    "client_set_live_stage",
    "client_get_unread_summary",
  ];
  const toolList = bridge.handleRequest({ jsonrpc: "2.0", id: nextId++, method: "tools/list" });
  const actualToolNames = (toolList?.result as { tools: Array<{ name: string }> }).tools.map((t) => t.name);
  assert.equal(actualToolNames.length, 35);
  assert.deepEqual(new Set(actualToolNames), new Set(expectedTools));

  const resList = bridge.handleRequest({ jsonrpc: "2.0", id: nextId++, method: "resources/list" });
  const actualResUris = (resList?.result as { resources: Array<{ uri: string }> }).resources.map((r) => r.uri);
  assert.equal(actualResUris.length, 12);
  assert.deepEqual(
    new Set(actualResUris),
    new Set([
      "mumbo-client://state",
      "mumbo-client://channels",
      "mumbo-client://participants",
      "mumbo-client://events",
      "mumbo-client://media-qos",
      "mumbo-client://chat",
      "mumbo-client://audio",
      "mumbo-client://audio-health",
      "mumbo-client://direct-messages",
      "mumbo-client://social",
      "mumbo-client://voice-ai",
      "mumbo-client://live-stage",
    ]),
  );

  // Sync channels with category_folder, restricted_channel, password_channel, and plain channel.
  const syncRes = callTool("client_sync_channels", {
    channels: [
      {
        id: "cat",
        parent_id: null,
        name: "Categories",
        room_name: "mumbo-cat",
        my_permissions: { enter: false, speak: false },
      },
      {
        id: "locked",
        parent_id: "cat",
        name: "VIP",
        position: 1,
        room_name: "mumbo-vip",
        has_password: true,
        my_permissions: { enter: true, speak: true },
      },
      {
        id: "gen",
        parent_id: "cat",
        name: "General",
        position: 2,
        room_name: "mumbo-gen",
      },
      {
        id: "restricted",
        parent_id: null,
        name: "Restricted",
        position: 3,
        room_name: "mumbo-restricted",
        my_permissions: { enter: false },
      },
    ],
  });
  assert.equal(syncRes.isError, undefined);
  assert.ok(!JSON.stringify(syncRes).includes("is_category"), "must not emit fabricated is_category field");

  const treeRes = callTool("client_get_channel_tree");
  const tree = (treeRes.structuredContent as { tree: Array<Record<string, unknown>> }).tree;
  assert.equal(tree[0].presentation_kind, "category_folder");
  assert.equal(tree[0].is_enterable, false);
  const children = tree[0].children as Array<Record<string, unknown>>;
  assert.equal(children[0].presentation_kind, "password_channel");
  assert.equal(children[0].is_enterable, true);
  assert.equal(children[1].presentation_kind, "channel");
  assert.equal(children[1].is_enterable, true);
  assert.equal(tree[1].presentation_kind, "restricted_channel");
  assert.equal(tree[1].is_enterable, false);

  const channelsRes = readRes("mumbo-client://channels");
  assert.ok(!JSON.stringify(channelsRes).includes("is_category"));
  assert.equal((channelsRes.tree as Array<Record<string, unknown>>)[0].presentation_kind, "category_folder");

  // client_connect rejects non-enterable channels without mutating state.
  const deniedCategory = callTool("client_connect", {
    channel_id: "cat",
    room_name: "mumbo-cat",
    url: "ws://127.0.0.1:7880",
    token: "secret-cat-jwt",
    identity: "alice",
  });
  assert.equal(deniedCategory.isError, true);
  assert.ok(deniedCategory.content[0].text.includes("channel is not enterable"));
  assert.equal(bridge.getState().connection_state.status, "disconnected");

  const deniedRestricted = callTool("client_connect", {
    channel_id: "restricted",
    room_name: "mumbo-restricted",
    url: "ws://127.0.0.1:7880",
    token: "secret-res-jwt",
    identity: "alice",
  });
  assert.equal(deniedRestricted.isError, true);
  assert.ok(deniedRestricted.content[0].text.includes("channel is not enterable"));

  // Connect to enterable channel succeeds.
  const connected = callTool("client_connect", {
    channel_id: "gen",
    room_name: "mumbo-gen",
    url: "ws://127.0.0.1:7880",
    token: "secret-connect-jwt",
    identity: "alice",
  });
  assert.equal(connected.isError, undefined);
  assert.equal((connected.structuredContent?.connection_state as { status: string }).status, "connected");

  // Verify additive state fields defaults.
  assert.equal(connected.structuredContent?.dm_count, 0);
  assert.equal(connected.structuredContent?.total_unread_count, 0);
  assert.equal(connected.structuredContent?.total_unread_mention_count, 0);
  assert.equal(connected.structuredContent?.loopback_mode, "off");
  assert.equal(connected.structuredContent?.stage_layout_mode, "hidden");
  assert.equal(connected.structuredContent?.voice_ai_tier, "off");

  // Channel chat with v2 fields + unread/mention tracking for non-selected channel.
  const chMsg1 = callTool("client_send_chat", {
    channel_id: "locked",
    sender: "bob",
    text: "SECRET_CHANNEL_BODY_1",
    reply_to_id: "0",
    attachment_ids: ["att-1"],
    mention_identities: ["alice"],
  });
  assert.equal(chMsg1.isError, undefined);
  assert.equal(chMsg1.structuredContent?.scope, "channel");
  assert.equal(chMsg1.structuredContent?.reply_to_id, "0");
  assert.deepEqual(chMsg1.structuredContent?.attachment_ids, ["att-1"]);
  assert.deepEqual(chMsg1.structuredContent?.reactions, []);
  assert.equal(chMsg1.structuredContent?.deleted, false);
  const chMsg1Id = chMsg1.structuredContent?.id as number;

  const chMsg2 = callTool("client_send_chat", {
    channel_id: "locked",
    sender: "carol",
    text: "SECRET_CHANNEL_BODY_2",
    mention_all: true,
  });
  const chMsg2Id = chMsg2.structuredContent?.id as number;

  // DMs: validation, send, list conversations, list peer, limit clamp.
  assert.equal(callTool("client_send_dm", { peer_identity: "", text: "nope" }).isError, true);
  assert.equal(callTool("client_send_dm", { peer_identity: "bob", text: "   " }).isError, true);

  const dm1 = callTool("client_send_dm", {
    peer_identity: "bob",
    sender: "bob",
    text: "TOP_SECRET_DM_ALPHA",
    attachment_ids: ["dm-att-1"],
  });
  assert.equal(dm1.isError, undefined);
  assert.equal(dm1.structuredContent?.dm_count, 1);
  const dm1Id = ((dm1.structuredContent?.message as Record<string, unknown>).id) as string;

  const dm2 = callTool("client_send_dm", {
    peer_identity: "bob",
    sender: "alice",
    text: "TOP_SECRET_DM_REPLY",
    reply_to_id: dm1Id,
  });
  assert.equal(dm2.structuredContent?.dm_count, 2);
  const dm2Id = ((dm2.structuredContent?.message as Record<string, unknown>).id) as string;

  const convs = callTool("client_list_dms", { limit: 999 });
  assert.equal(convs.structuredContent?.count, 1);
  const peerDms = callTool("client_list_dms", { peer_identity: "bob", limit: 1 });
  assert.equal(peerDms.structuredContent?.count, 1);
  assert.equal(peerDms.structuredContent?.unread_count, 1);

  // Edit, reaction, delete on both channel and DM.
  const editedCh = callTool("client_edit_message", {
    scope: "channel",
    channel_id: "locked",
    message_id: chMsg1Id,
    text: "EDITED_CHANNEL_SECRET",
  });
  assert.equal(editedCh.isError, undefined);
  assert.equal((editedCh.structuredContent?.message as Record<string, unknown>).text, "EDITED_CHANNEL_SECRET");
  assert.equal(typeof (editedCh.structuredContent?.message as Record<string, unknown>).edited_at_ms, "number");

  const editedDm = callTool("client_edit_message", {
    scope: "direct",
    peer_identity: "bob",
    message_id: dm1Id,
    text: "EDITED_DM_SECRET",
  });
  assert.equal(editedDm.isError, undefined);
  assert.equal((editedDm.structuredContent?.message as Record<string, unknown>).text, "EDITED_DM_SECRET");

  // Reactions: reject slash, idempotent add/remove, sorted output, reacted_by_me.
  assert.equal(
    callTool("client_toggle_reaction", {
      scope: "direct",
      peer_identity: "bob",
      message_id: dm1Id,
      emoji: "a/b",
      action: "add",
    }).isError,
    true,
  );
  callTool("client_toggle_reaction", {
    scope: "direct",
    peer_identity: "bob",
    message_id: dm1Id,
    emoji: "👍",
    action: "add",
  });
  callTool("client_toggle_reaction", {
    scope: "direct",
    peer_identity: "bob",
    message_id: dm1Id,
    emoji: "👍",
    action: "add",
  });
  const reactRes = callTool("client_toggle_reaction", {
    scope: "direct",
    peer_identity: "bob",
    message_id: dm1Id,
    emoji: "🔥",
    action: "add",
    actor: "bob",
  });
  assert.deepEqual(reactRes.structuredContent?.reactions, [
    { emoji: "👍", count: 1, reacted_by_me: true },
    { emoji: "🔥", count: 1, reacted_by_me: false },
  ]);
  const reactRemove = callTool("client_toggle_reaction", {
    scope: "direct",
    peer_identity: "bob",
    message_id: dm1Id,
    emoji: "🔥",
    action: "remove",
    actor: "bob",
  });
  assert.deepEqual(reactRemove.structuredContent?.reactions, [
    { emoji: "👍", count: 1, reacted_by_me: true },
  ]);

  // Channel reaction works with numeric or string message_id.
  const chReact = callTool("client_toggle_reaction", {
    scope: "channel",
    channel_id: "locked",
    message_id: String(chMsg1Id),
    emoji: "🎉",
    action: "add",
  });
  assert.equal(chReact.isError, undefined);
  assert.equal((chReact.structuredContent?.reactions as unknown[]).length, 1);

  // Delete tombstones idempotently and rejects subsequent edit / reaction.
  const delDm = callTool("client_delete_message", {
    scope: "direct",
    peer_identity: "bob",
    message_id: dm2Id,
  });
  assert.equal(delDm.structuredContent?.deleted, true);
  const tomb = delDm.structuredContent?.message as Record<string, unknown>;
  assert.equal(tomb.deleted, true);
  assert.equal(tomb.text, "");
  assert.deepEqual(tomb.attachment_ids, []);
  assert.equal(typeof tomb.deleted_at_ms, "number");
  // Idempotent second delete.
  assert.equal(
    callTool("client_delete_message", { scope: "direct", peer_identity: "bob", message_id: dm2Id }).isError,
    undefined,
  );
  // Reject edit & reaction on deleted tombstone.
  assert.equal(
    callTool("client_edit_message", { scope: "direct", peer_identity: "bob", message_id: dm2Id, text: "revive" }).isError,
    true,
  );
  assert.equal(
    callTool("client_toggle_reaction", {
      scope: "direct",
      peer_identity: "bob",
      message_id: dm2Id,
      emoji: "👍",
      action: "add",
    }).isError,
    true,
  );
  // Missing message errors.
  assert.equal(
    callTool("client_delete_message", { scope: "direct", peer_identity: "bob", message_id: "dm-999" }).isError,
    true,
  );

  // Typing indicators.
  const typingOn = callTool("client_set_typing", {
    scope: "direct",
    target_id: "bob",
    is_typing: true,
    identity: "bob",
  });
  assert.deepEqual(typingOn.structuredContent?.active_typers, ["bob"]);
  const dmResource = readRes("mumbo-client://direct-messages");
  assert.equal(dmResource.total_dm_count, 2);
  assert.deepEqual((dmResource.active_dm_typers as Record<string, string[]>).bob, ["bob"]);
  const typingOff = callTool("client_set_typing", {
    scope: "direct",
    target_id: "bob",
    is_typing: false,
    identity: "bob",
  });
  assert.deepEqual(typingOff.structuredContent?.active_typers, []);

  // Unread summary before mark_read.
  const unreadBefore = callTool("client_get_unread_summary");
  assert.equal(unreadBefore.structuredContent?.total_unread_count, 3);
  assert.equal(unreadBefore.structuredContent?.total_unread_mention_count, 2);
  assert.deepEqual(unreadBefore.structuredContent?.channel_unreads, {
    locked: { unread_count: 2, unread_mention_count: 2 },
  });
  assert.deepEqual(unreadBefore.structuredContent?.dm_unreads, { bob: 1 });

  // Mark read advances monotonically (cannot regress).
  const readCh1 = callTool("client_mark_read", {
    scope: "channel",
    target_id: "locked",
    last_read_message_id: String(chMsg1Id),
  });
  assert.equal(readCh1.structuredContent?.unread_count, 1);
  assert.equal(readCh1.structuredContent?.unread_mention_count, 1);
  const readCh2 = callTool("client_mark_read", {
    scope: "channel",
    target_id: "locked",
    last_read_message_id: String(chMsg2Id),
  });
  assert.equal(readCh2.structuredContent?.unread_count, 0);
  // Attempting to regress keeps chMsg2Id.
  const readRegress = callTool("client_mark_read", {
    scope: "channel",
    target_id: "locked",
    last_read_message_id: String(chMsg1Id),
  });
  assert.equal(readRegress.structuredContent?.last_read_message_id, String(chMsg2Id));
  const readDm = callTool("client_mark_read", {
    scope: "direct",
    target_id: "bob",
    last_read_message_id: dm1Id,
  });
  assert.equal(readDm.structuredContent?.unread_count, 0);
  assert.equal(callTool("client_get_unread_summary").structuredContent?.total_unread_count, 0);

  // Social relations + ignored helper state.
  const socialSet = callTool("client_set_social_relation", {
    identity: "mallory",
    is_friend: false,
    is_ignored: true,
    alias: "Spammer",
    note: "muted locally",
  });
  assert.equal(socialSet.structuredContent?.is_ignored, true);
  assert.equal(socialSet.structuredContent?.alias, "Spammer");
  assert.equal(bridge.isIdentityIgnored("mallory"), true);
  const socialCleared = callTool("client_set_social_relation", {
    identity: "mallory",
    is_ignored: false,
    alias: "",
    note: null,
  });
  assert.equal(socialCleared.structuredContent?.alias, undefined);
  assert.equal(socialCleared.structuredContent?.note, undefined);
  assert.equal(bridge.isIdentityIgnored("mallory"), false);

  // Channel preferences validation & updates.
  assert.equal(callTool("client_set_channel_preference", { pinned: true }).isError, true);
  assert.equal(callTool("client_set_channel_preference", { channel_id: "missing", pinned: true }).isError, true);
  const prefs = callTool("client_set_channel_preference", {
    channel_id: "gen",
    pinned: true,
    hidden: false,
    show_hidden_channels: true,
  });
  assert.deepEqual(prefs.structuredContent?.pinned_channel_ids, ["gen"]);
  assert.equal(prefs.structuredContent?.show_hidden_channels, true);
  const socialRes = readRes("mumbo-client://social");
  assert.deepEqual(socialRes.pinned_channel_ids, ["gen"]);
  assert.equal((socialRes.relations as unknown[]).length, 1);

  // Voice AI defaults, validation, clamping, and runtime_active.
  const aiDefault = callTool("client_get_voice_ai");
  assert.deepEqual(aiDefault.structuredContent, {
    tier: "off",
    bvc_level: "off",
    aec_mode: "software_aec3",
    rnnoise_enabled: false,
    priority_ducking_enabled: false,
    duck_factor: 0.35,
    tts_enabled: false,
    runtime_active: false,
    fallback_reason: null,
  });
  assert.equal(callTool("client_set_voice_ai", { tier: "turbo" }).isError, true);
  assert.equal(callTool("client_set_voice_ai", { bvc_level: "extreme" }).isError, true);
  assert.equal(callTool("client_set_voice_ai", { aec_mode: "magic" }).isError, true);
  const aiUpdated = callTool("client_set_voice_ai", {
    tier: "enhanced",
    bvc_level: "high",
    aec_mode: "system",
    rnnoise_enabled: true,
    priority_ducking_enabled: true,
    duck_factor: 2.5,
    tts_enabled: true,
  });
  assert.equal(aiUpdated.structuredContent?.duck_factor, 1.0);
  assert.equal(aiUpdated.structuredContent?.runtime_active, true);

  // Loopback validation, gain clamping, deafen => output_muted.
  assert.equal(callTool("client_set_loopback", { mode: "remote" }).isError, true);
  callTool("client_set_audio_state", { deafened: true });
  const lb = callTool("client_set_loopback", { mode: "local", gain: 9.5 });
  assert.equal(lb.structuredContent?.gain, 2.0);
  assert.equal(lb.structuredContent?.is_active, true);
  assert.equal(lb.structuredContent?.output_muted, true);
  const voiceAiRes = readRes("mumbo-client://voice-ai");
  assert.equal((voiceAiRes.voice_ai as Record<string, unknown>).tier, "enhanced");
  assert.equal((voiceAiRes.loopback as Record<string, unknown>).mode, "local");

  // Live stage validation, stream key/ingest URL stripping, focus cleanup.
  assert.equal(callTool("client_set_live_stage", { layout_mode: "cinema" }).isError, true);
  assert.equal(
    callTool("client_set_live_stage", {
      simulate_stream: { action: "upsert", id: "s1", source: "rtmp" },
    }).isError,
    true,
  );
  const stageUp = callTool("client_set_live_stage", {
    layout_mode: "spotlight",
    focused_stream_id: "s1",
    simulate_stream: {
      action: "upsert",
      id: "s1",
      participant_identity: "bob",
      source: "whip",
      title: "Studio Feed",
      status: "live",
      stream_key: "SUPER_SECRET_WHIP_KEY",
      whip_url: "https://ingest.secret.example/whip/s1",
      ingest_url: "rtmps://ingest.secret.example/live/s1",
    },
  });
  assert.equal(stageUp.structuredContent?.layout_mode, "spotlight");
  assert.equal(stageUp.structuredContent?.focused_stream_id, "s1");
  assert.equal(stageUp.structuredContent?.stream_count, 1);
  const stageRes = readRes("mumbo-client://live-stage");
  assert.equal(stageRes.stream_count, 1);
  const stageRemoved = callTool("client_set_live_stage", {
    simulate_stream: { action: "remove", id: "s1" },
  });
  assert.equal(stageRemoved.structuredContent?.stream_count, 0);
  assert.equal(stageRemoved.structuredContent?.focused_stream_id, undefined);

  // Additive fields on client_get_state and mumbo-client://state reflect all updates.
  const stateRes = readRes("mumbo-client://state");
  assert.equal(stateRes.dm_count, 2);
  assert.equal(stateRes.total_unread_count, 0);
  assert.equal(stateRes.total_unread_mention_count, 0);
  assert.equal(stateRes.loopback_mode, "local");
  assert.equal(stateRes.stage_layout_mode, "spotlight");
  assert.equal(stateRes.voice_ai_tier, "enhanced");

  // Strict zero-leak check across events, diagnostics logs, and live-stage resource.
  const eventsText = JSON.stringify(callTool("client_list_events", { limit: 256 }));
  const diagText = JSON.stringify(callTool("query_diagnostics_logs", { limit: 256 }));
  const stageText = JSON.stringify(stageRes);
  for (const secret of [
    "secret-cat-jwt",
    "secret-res-jwt",
    "secret-connect-jwt",
    "SECRET_CHANNEL_BODY_1",
    "SECRET_CHANNEL_BODY_2",
    "TOP_SECRET_DM_ALPHA",
    "TOP_SECRET_DM_REPLY",
    "EDITED_CHANNEL_SECRET",
    "EDITED_DM_SECRET",
    "SUPER_SECRET_WHIP_KEY",
    "ingest.secret.example",
  ]) {
    assert.ok(!eventsText.includes(secret), `Secret leaked in events: ${secret}`);
    assert.ok(!diagText.includes(secret), `Secret leaked in diagnostics logs: ${secret}`);
    assert.ok(!stageText.includes(secret), `Secret leaked in live-stage resource: ${secret}`);
  }
});

test("query_diagnostics_logs redacts stream_key, whip_url, ingest_url, and message_text", () => {
  const bridge = new MumboWebClientMCPBridge({ platform: "web" });
  bridge.recordDiagnosticsLog(
    "info",
    "transport",
    "whip stream_key=wk_live_secret_123 whip_url=https://edge.example/whip ingest_url=rtmps://edge.example/live",
    {
      stream_key: "wk_meta_secret",
      whip_url: "https://edge.example/meta",
      ingest_url: "rtmps://edge.example/meta",
      message_text: "PRIVATE_CHAT_TEXT",
      dm_text: "PRIVATE_DM_TEXT",
    },
  );
  const logs = bridge.handleRequest({
    jsonrpc: "2.0",
    id: 1,
    method: "tools/call",
    params: { name: "query_diagnostics_logs", arguments: { limit: 10 } },
  });
  const text = JSON.stringify(logs);
  for (const leaked of [
    "wk_live_secret_123",
    "https://edge.example/whip",
    "rtmps://edge.example/live",
    "wk_meta_secret",
    "https://edge.example/meta",
    "rtmps://edge.example/meta",
    "PRIVATE_CHAT_TEXT",
    "PRIVATE_DM_TEXT",
  ]) {
    assert.ok(!text.includes(leaked), `Secret leaked in diagnostics log: ${leaked}`);
  }
});
