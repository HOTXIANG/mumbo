import assert from "node:assert/strict";
import { test } from "node:test";

import {
  MUMBO_REALTIME_TOPICS,
  MumboAPIClient,
  MumboAPIError,
  buildChannelTree,
  filterChannelTree,
  flattenChannelTree,
  hasEffectiveMovePermission,
  isValidMumboRpcMethod,
  isValidMumboTopic,
  parseServerTimingHeader,
} from "../src/index.ts";
import type {
  AudioProfilePreset,
  Channel,
  ChannelAudioProfile,
  EffectivePermissions,
  FlatChannelRow,
  MoveChannelParticipantResponse,
  PresenceParticipant,
  PresenceResponse,
} from "../src/index.ts";

function makeChannel(overrides: Partial<Channel> & { id: string }): Channel {
  return {
    parent_id: null,
    name: overrides.id,
    description: "",
    position: 0,
    max_users: 0,
    room_name: `mumbo-${overrides.id}`,
    created_at: "2026-12-24T12:00:00Z",
    ...overrides,
  };
}

interface RecordedRequest {
  url: string;
  method: string;
  headers: Headers;
  body?: string;
}

function createMockFetch(
  handler: (req: RecordedRequest) => Response,
): { fetchImpl: typeof fetch; requests: RecordedRequest[] } {
  const requests: RecordedRequest[] = [];
  const fetchImpl: typeof fetch = async (input, init) => {
    const rec: RecordedRequest = {
      url: String(input),
      method: init?.method ?? "GET",
      headers: new Headers(init?.headers),
      body: typeof init?.body === "string" ? init.body : undefined,
    };
    requests.push(rec);
    return handler(rec);
  };
  return { fetchImpl, requests };
}

test("MumboAPIClient healthz trims trailing slashes and returns status", async () => {
  const { fetchImpl, requests } = createMockFetch(
    () =>
      new Response(JSON.stringify({ status: "ok" }), {
        status: 200,
        headers: { "Content-Type": "application/json" },
      }),
  );
  const client = new MumboAPIClient("http://127.0.0.1:8080///", fetchImpl);

  const health = await client.healthz();
  assert.equal(health.status, "ok");
  assert.equal(requests.length, 1);
  assert.equal(requests[0].method, "GET");
  assert.equal(requests[0].url, "http://127.0.0.1:8080/healthz");
  assert.equal(requests[0].headers.get("accept"), "application/json");
});

test("MumboAPIClient getServerInfo parses server metadata including mcp_endpoint", async () => {
  const { fetchImpl, requests } = createMockFetch(
    () =>
      new Response(
        JSON.stringify({
          name: "Mumbo",
          version: "0.1.0",
          protocol_version: "1",
          livekit_url: "ws://localhost:7880",
          root_channel_id: "root",
          channel_count: 3,
          mcp_endpoint: "/mcp",
        }),
        { status: 200, headers: { "Content-Type": "application/json" } },
      ),
  );
  const client = new MumboAPIClient("http://127.0.0.1:8080", fetchImpl);

  const info = await client.getServerInfo();
  assert.equal(info.name, "Mumbo");
  assert.equal(info.livekit_url, "ws://localhost:7880");
  assert.equal(info.root_channel_id, "root");
  assert.equal(info.channel_count, 3);
  assert.equal(info.mcp_endpoint, "/mcp");
  assert.equal(requests[0].url, "http://127.0.0.1:8080/api/v1/server");
});

test("MumboAPIClient listChannels and getChannel parse optional audio and policy fields", async () => {
  const profile: ChannelAudioProfile = "music_hifi";
  const channels: Channel[] = [
    makeChannel({
      id: "root",
      parent_id: null,
      name: "Root",
      e2ee_enabled: false,
      e2ee_mode: "none",
    }),
    makeChannel({
      id: "studio/1",
      parent_id: "root",
      name: "Studio 1",
      position: 1,
      max_users: 8,
      audio_profile: profile,
      allow_screen_share: true,
      allow_video: false,
      e2ee_enabled: true,
      e2ee_mode: "sframe_shared_key",
    }),
  ];

  const { fetchImpl, requests } = createMockFetch((req) => {
    if (req.url.endsWith("/api/v1/channels")) {
      return new Response(JSON.stringify({ channels }), {
        status: 200,
        headers: { "Content-Type": "application/json" },
      });
    }
    return new Response(JSON.stringify(channels[1]), {
      status: 200,
      headers: { "Content-Type": "application/json" },
    });
  });
  const client = new MumboAPIClient("http://127.0.0.1:8080", fetchImpl);

  const listed = await client.listChannels();
  assert.equal(listed.length, 2);
  assert.equal(listed[0].parent_id, null);
  assert.equal(listed[1].audio_profile, "music_hifi");
  assert.equal(listed[1].allow_screen_share, true);
  assert.equal(listed[1].e2ee_mode, "sframe_shared_key");

  const fetched = await client.getChannel("studio/1");
  assert.equal(fetched.id, "studio/1");
  assert.equal(fetched.audio_profile, "music_hifi");
  assert.equal(fetched.e2ee_enabled, true);
  assert.equal(requests[1].method, "GET");
  assert.equal(requests[1].url, "http://127.0.0.1:8080/api/v1/channels/studio%2F1");
});

test("MumboAPIClient createChannel sends JSON payload with optional audio_profile and policy flags", async () => {
  const created = makeChannel({
    id: "lobby",
    parent_id: "root",
    name: "Lobby",
    description: "Hangout",
    position: 2,
    max_users: 5,
    audio_profile: "low_bandwidth",
    allow_screen_share: false,
    allow_video: false,
    e2ee_enabled: false,
    e2ee_mode: "none",
  });
  const { fetchImpl, requests } = createMockFetch(
    () =>
      new Response(JSON.stringify(created), {
        status: 201,
        headers: { "Content-Type": "application/json" },
      }),
  );
  const client = new MumboAPIClient("http://127.0.0.1:8080", fetchImpl);

  const res = await client.createChannel({
    parent_id: "root",
    name: "Lobby",
    description: "Hangout",
    position: 2,
    max_users: 5,
    audio_profile: "low_bandwidth",
    allow_screen_share: false,
    allow_video: false,
    e2ee_enabled: false,
    e2ee_mode: "none",
  });
  assert.equal(res.id, "lobby");
  assert.equal(res.audio_profile, "low_bandwidth");
  assert.equal(requests[0].method, "POST");
  assert.equal(requests[0].url, "http://127.0.0.1:8080/api/v1/channels");
  assert.equal(requests[0].headers.get("content-type"), "application/json");
  const parsed = JSON.parse(requests[0].body ?? "{}") as Record<string, unknown>;
  assert.equal(parsed.parent_id, "root");
  assert.equal(parsed.audio_profile, "low_bandwidth");
  assert.equal(parsed.max_users, 5);
});

test("MumboAPIClient deleteChannel URL-encodes id and handles 204", async () => {
  const { fetchImpl, requests } = createMockFetch(
    () => new Response(null, { status: 204 }),
  );
  const client = new MumboAPIClient("http://127.0.0.1:8080", fetchImpl);

  await client.deleteChannel("chan/with space");
  assert.equal(requests[0].method, "DELETE");
  assert.equal(requests[0].url, "http://127.0.0.1:8080/api/v1/channels/chan%2Fwith%20space");
});

test("MumboAPIClient requestJoinToken parses audio_preset and policy fields", async () => {
  const preset: AudioProfilePreset = {
    profile: "voice",
    max_bitrate_bps: 32_000,
    stereo: false,
    dtx: true,
    red: true,
    in_band_fec: true,
    sample_rate_hz: 48_000,
    recommended_aec: true,
    recommended_ns: true,
    recommended_agc: true,
    noise_cancellation_mode: "webrtc_ns",
  };
  const fakeToken = "fake-placeholder-token-for-unit-test";
  const { fetchImpl, requests } = createMockFetch(
    () =>
      new Response(
        JSON.stringify({
          url: "ws://localhost:7880",
          token: fakeToken,
          channel_id: "gen/main",
          room_name: "mumbo-gen-main",
          identity: "alice",
          display_name: "Alice",
          audio_profile: "voice",
          audio_preset: preset,
          e2ee_enabled: false,
          e2ee_mode: "none",
          expires_at: "2026-12-24T13:00:00Z",
        }),
        { status: 200, headers: { "Content-Type": "application/json" } },
      ),
  );
  const client = new MumboAPIClient("http://127.0.0.1:8080", fetchImpl);

  const res = await client.requestJoinToken("gen/main", {
    identity: "alice",
    display_name: "Alice",
  });
  assert.equal(res.token, fakeToken);
  assert.equal(res.room_name, "mumbo-gen-main");
  assert.equal(res.audio_profile, "voice");
  assert.deepEqual(res.audio_preset, preset);
  assert.equal(res.audio_preset?.noise_cancellation_mode, "webrtc_ns");
  assert.equal(requests[0].method, "POST");
  assert.equal(requests[0].url, "http://127.0.0.1:8080/api/v1/channels/gen%2Fmain/token");
});

test("MumboAPIClient listPresence handles empty and populated responses", async () => {
  const sample: PresenceParticipant = {
    identity: "alice",
    display_name: "Alice",
    channel_id: "root",
    room_name: "mumbo-root",
    is_muted: false,
    metadata: "role:host",
    attributes: { client: "web" },
    hidden: false,
    agent: false,
    recorder: false,
    joined_at: "2026-12-24T12:00:00Z",
  };
  let callIndex = 0;
  const { fetchImpl, requests } = createMockFetch(() => {
    const payload: PresenceResponse =
      callIndex++ === 0 ? { participants: [] } : { participants: [sample] };
    return new Response(JSON.stringify(payload), {
      status: 200,
      headers: { "Content-Type": "application/json" },
    });
  });
  const client = new MumboAPIClient("http://127.0.0.1:8080", fetchImpl);

  assert.deepEqual(await client.listPresence(), []);
  const populated = await client.listPresence();
  assert.equal(populated.length, 1);
  assert.deepEqual(populated[0], sample);
  assert.equal(requests[0].method, "GET");
  assert.equal(requests[0].url, "http://127.0.0.1:8080/api/v1/presence");
});

test("MumboAPIError parses 409 channel_full JSON envelope and plain-text 502 fallback", async () => {
  const { fetchImpl: jsonErrorFetch } = createMockFetch(
    () =>
      new Response(
        JSON.stringify({
          error: { code: "channel_full", message: "Channel is at capacity" },
        }),
        { status: 409, headers: { "Content-Type": "application/json" } },
      ),
  );
  const clientA = new MumboAPIClient("http://127.0.0.1:8080", jsonErrorFetch);

  await assert.rejects(
    () => clientA.requestJoinToken("general", { identity: "bob" }),
    (err: unknown) => {
      assert.ok(err instanceof MumboAPIError);
      assert.equal(err.name, "MumboAPIError");
      assert.equal(err.status, 409);
      assert.equal(err.code, "channel_full");
      assert.equal(err.message, "Channel is at capacity");
      return true;
    },
  );

  const { fetchImpl: textErrorFetch } = createMockFetch(
    () =>
      new Response("Bad Gateway", {
        status: 502,
        headers: { "Content-Type": "text/plain" },
      }),
  );
  const clientB = new MumboAPIClient("http://127.0.0.1:8080", textErrorFetch);

  await assert.rejects(
    () => clientB.getServerInfo(),
    (err: unknown) => {
      assert.ok(err instanceof MumboAPIError);
      assert.equal(err.status, 502);
      assert.equal(err.code, "http_error");
      assert.equal(err.message, "HTTP 502");
      return true;
    },
  );
});

test("buildChannelTree sorts by position, case-insensitive name, and id, and promotes orphans", () => {
  const channels: Channel[] = [
    makeChannel({ id: "root", parent_id: null, name: "Root", position: 0 }),
    makeChannel({ id: "z", parent_id: "root", name: "Zulu", position: 1 }),
    makeChannel({ id: "dup-2", parent_id: "root", name: "Alpha", position: 1 }),
    makeChannel({ id: "b", parent_id: "root", name: "alpha", position: 1 }),
    makeChannel({ id: "dup-1", parent_id: "root", name: "Alpha", position: 1 }),
    makeChannel({ id: "a", parent_id: "root", name: "Alpha", position: 1 }),
    makeChannel({ id: "first", parent_id: "root", name: "Lobby", position: 0 }),
    makeChannel({ id: "sub", parent_id: "first", name: "Quiet Corner", position: 0 }),
    makeChannel({ id: "orphan", parent_id: "missing-parent", name: "Orphan", position: 1 }),
  ];

  const tree = buildChannelTree(channels);
  assert.deepEqual(
    tree.map((node) => node.channel.id),
    ["root", "orphan"],
  );
  assert.deepEqual(
    tree[0].children.map((node) => node.channel.id),
    ["first", "a", "b", "dup-1", "dup-2", "z"],
  );
  assert.deepEqual(
    tree[0].children[0].children.map((node) => node.channel.id),
    ["sub"],
  );
});

test("buildChannelTree promotes cyclic parents deterministically without infinite recursion", () => {
  const selfCycle: Channel[] = [makeChannel({ id: "self", parent_id: "self", name: "Self" })];
  assert.deepEqual(
    flattenChannelTree(buildChannelTree(selfCycle)).map((r) => [r.channel.id, r.depth]),
    [["self", 0]],
  );

  const pureCycle: Channel[] = [
    makeChannel({ id: "cyc-b", parent_id: "cyc-a", name: "Beta" }),
    makeChannel({ id: "cyc-a", parent_id: "cyc-b", name: "Alpha" }),
  ];
  assert.deepEqual(
    flattenChannelTree(buildChannelTree(pureCycle)).map((r) => [r.channel.id, r.depth]),
    [
      ["cyc-a", 0],
      ["cyc-b", 1],
    ],
  );

  const duplicateIdCycle: Channel[] = [
    makeChannel({ id: "root", parent_id: null, name: "Root" }),
    makeChannel({ id: "a", parent_id: "root", name: "A" }),
    makeChannel({ id: "b", parent_id: "a", name: "B" }),
    makeChannel({ id: "a", parent_id: "b", name: "A-dup" }),
  ];
  assert.deepEqual(
    flattenChannelTree(buildChannelTree(duplicateIdCycle)).map((r) => [r.channel.id, r.depth]),
    [
      ["root", 0],
      ["a", 1],
      ["b", 2],
    ],
  );
});

test("filterChannelTree handles empty queries, channel/description, participant terms, and ancestors", () => {
  const tree = buildChannelTree([
    makeChannel({ id: "root", parent_id: null, name: "Root", position: 0 }),
    makeChannel({
      id: "games",
      parent_id: "root",
      name: "Games",
      description: "Casual play",
      position: 0,
    }),
    makeChannel({ id: "raid", parent_id: "games", name: "Raid Night", position: 0 }),
    makeChannel({ id: "work", parent_id: "root", name: "Work", position: 1 }),
  ]);

  assert.equal(filterChannelTree(tree, ""), tree);
  assert.equal(filterChannelTree(tree, "   \t  "), tree);

  const byName = filterChannelTree(tree, "  RAID ");
  assert.deepEqual(
    flattenChannelTree(byName).map((r) => r.channel.id),
    ["root", "games", "raid"],
  );

  const byDescription = filterChannelTree(tree, "casual");
  assert.deepEqual(
    flattenChannelTree(byDescription).map((r) => r.channel.id),
    ["root", "games"],
  );

  const byParticipant = filterChannelTree(tree, "alice", {
    work: ["Alice Smith", "alice"],
  });
  assert.deepEqual(
    flattenChannelTree(byParticipant).map((r) => r.channel.id),
    ["root", "work"],
  );

  assert.deepEqual(filterChannelTree(tree, "nonexistent"), []);
});

test("flattenChannelTree emits pre-order rows with expected depths", () => {
  const tree = buildChannelTree([
    makeChannel({ id: "root", parent_id: null, name: "Root", position: 0 }),
    makeChannel({ id: "child", parent_id: "root", name: "Child", position: 0 }),
    makeChannel({ id: "grandchild", parent_id: "child", name: "Grandchild", position: 0 }),
  ]);

  const rows: FlatChannelRow[] = flattenChannelTree(tree);
  assert.deepEqual(
    rows.map((r) => [r.channel.id, r.depth]),
    [
      ["root", 0],
      ["child", 1],
      ["grandchild", 2],
    ],
  );

  const offsetRows = flattenChannelTree(tree, 2);
  assert.deepEqual(
    offsetRows.map((r) => [r.channel.id, r.depth]),
    [
      ["root", 2],
      ["child", 3],
      ["grandchild", 4],
    ],
  );
});

test("isValidMumboTopic and isValidMumboRpcMethod validate prefixes and reject invalid inputs", () => {
  assert.equal(isValidMumboTopic(MUMBO_REALTIME_TOPICS.legacyChat), true);
  assert.equal(isValidMumboTopic(MUMBO_REALTIME_TOPICS.textChat), true);
  assert.equal(isValidMumboTopic(MUMBO_REALTIME_TOPICS.bytesAttachment), true);
  assert.equal(isValidMumboTopic(MUMBO_REALTIME_TOPICS.telemetryAudioLevel), true);
  assert.equal(isValidMumboTopic("  mumbo.text.chat  "), true);

  assert.equal(isValidMumboTopic(""), false);
  assert.equal(isValidMumboTopic("   "), false);
  assert.equal(isValidMumboTopic("mumbo.text."), false);
  assert.equal(isValidMumboTopic("mumbo.bytes."), false);
  assert.equal(isValidMumboTopic("mumbo.telemetry."), false);
  assert.equal(isValidMumboTopic("lk.rpc.ping"), false);
  assert.equal(isValidMumboTopic("other.topic"), false);
  assert.equal(isValidMumboTopic(`mumbo.text.${"a".repeat(250)}`), false);

  assert.equal(isValidMumboRpcMethod(MUMBO_REALTIME_TOPICS.rpcPing), true);
  assert.equal(isValidMumboRpcMethod(MUMBO_REALTIME_TOPICS.rpcChannelSync), true);
  assert.equal(isValidMumboRpcMethod(MUMBO_REALTIME_TOPICS.rpcPresetRequest), true);
  assert.equal(isValidMumboRpcMethod("  mumbo.rpc.custom  "), true);

  assert.equal(isValidMumboRpcMethod(""), false);
  assert.equal(isValidMumboRpcMethod("   "), false);
  assert.equal(isValidMumboRpcMethod("mumbo.rpc."), false);
  assert.equal(isValidMumboRpcMethod("lk.rpc.custom"), false);
  assert.equal(isValidMumboRpcMethod("mumbo.text.chat"), false);
  assert.equal(isValidMumboRpcMethod(`mumbo.rpc.${"a".repeat(250)}`), false);
});

test("MumboAPIClient #523 persistent history and read-cursor endpoints use Bearer header only and omit peer unread_count", async () => {
  const { fetchImpl, requests } = createMockFetch((req) => {
    const { url, method } = req;
    if (url.endsWith("/api/v1/channels")) {
      return new Response(
        JSON.stringify({
          channels: [
            {
              id: "lobby",
              parent_id: null,
              name: "Lobby",
              description: "",
              position: 0,
              max_users: 0,
              room_name: "mumbo-lobby",
              created_at: "2026-12-26T00:00:00Z",
              unread_count: 4,
              last_read_message_id: "msg_1",
            },
          ],
        }),
        { status: 200, headers: { "Content-Type": "application/json" } },
      );
    }
    if (url.includes("/api/v1/channels/lobby/messages")) {
      return new Response(
        JSON.stringify({
          messages: [
            {
              id: "msg_2",
              seq: 2,
              client_msg_id: "uuid-2",
              scope: "channel",
              channel_id: "lobby",
              sender_identity: "maya",
              body: "Hi",
              format: "plain",
              created_at: "2026-12-26T00:01:00Z",
            },
          ],
          has_more: false,
          read_cursor: {
            identity: "alice",
            channel_id: "lobby",
            last_read_message_id: "msg_1",
            last_read_seq: 1,
            unread_count: 1,
            updated_at: "2026-12-26T00:00:00Z",
          },
          read_cursors: [
            {
              identity: "maya",
              channel_id: "lobby",
              last_read_message_id: "msg_2",
              last_read_seq: 2,
              unread_count: 0,
              updated_at: "2026-12-26T00:01:00Z",
            },
          ],
        }),
        { status: 200, headers: { "Content-Type": "application/json" } },
      );
    }
    if (url.endsWith("/api/v1/channels/lobby/read-cursor")) {
      return new Response(
        JSON.stringify({
          identity: "alice",
          channel_id: "lobby",
          last_read_message_id: method === "PUT" ? "msg_2" : "msg_1",
          last_read_seq: method === "PUT" ? 2 : 1,
          unread_count: method === "PUT" ? 0 : 1,
          updated_at: "2026-12-26T00:01:00Z",
        }),
        { status: 200, headers: { "Content-Type": "application/json" } },
      );
    }
    if (url.endsWith("/api/v1/channels/lobby/read-cursors")) {
      return new Response(
        JSON.stringify({
          channel_id: "lobby",
          read_cursors: [],
          total_readers: 0,
        }),
        { status: 200, headers: { "Content-Type": "application/json" } },
      );
    }
    if (url.includes("/api/v1/direct-messages/maya/read-cursor")) {
      return new Response(
        JSON.stringify({
          peer_identity: "maya",
          self_cursor: {
            identity: "alice",
            peer_identity: "maya",
            last_read_message_id: "dm_2",
            last_read_seq: 2,
            unread_count: 0,
            updated_at: "2026-12-26T00:02:00Z",
          },
          peer_cursor: {
            identity: "maya",
            last_read_message_id: "dm_1",
            last_read_seq: 1,
            unread_count: 77, // must be stripped by client sanitizer
            updated_at: "2026-12-26T00:01:00Z",
          },
        }),
        { status: 200, headers: { "Content-Type": "application/json", "Cache-Control": "no-store" } },
      );
    }
    if (url.includes("/api/v1/direct-messages/maya")) {
      return new Response(
        JSON.stringify({
          messages: [],
          has_more: false,
          self_cursor: {
            identity: "alice",
            peer_identity: "maya",
            last_read_message_id: "dm_1",
            last_read_seq: 1,
            unread_count: 1,
          },
          peer_cursor: {
            identity: "maya",
            last_read_message_id: "dm_1",
            last_read_seq: 1,
            unread_count: 55,
          },
        }),
        { status: 200, headers: { "Content-Type": "application/json", "Cache-Control": "no-store" } },
      );
    }
    return new Response("not found", { status: 404 });
  });

  const client = new MumboAPIClient("http://127.0.0.1:8080", fetchImpl);
  const channels = await client.listChannels("join-jwt-123");
  assert.equal(channels[0].unread_count, 4);
  assert.equal(requests[0].url.includes("identity="), false);
  assert.equal(new Headers(requests[0].headers).get("authorization"), "Bearer join-jwt-123");
  assert.equal(new Headers(requests[0].headers).get("x-mumbo-identity"), null);

  const history = await client.listChannelMessages("lobby", { limit: 25, token: "join-jwt-123" });
  assert.equal(history.messages.length, 1);
  assert.equal(history.read_cursor?.unread_count, 1);
  assert.equal(history.read_cursors?.length, 1);

  const gotCursor = await client.getChannelReadCursor("lobby", "join-jwt-123");
  assert.equal(gotCursor.last_read_message_id, "msg_1");
  const putCursor = await client.putChannelReadCursor("lobby", { last_read_message_id: "msg_2" }, "join-jwt-123");
  assert.equal(putCursor.last_read_message_id, "msg_2");
  assert.equal(putCursor.unread_count, 0);

  const listCursors = await client.getChannelReadCursors("lobby", "join-jwt-123");
  assert.equal(listCursors.channel_id, "lobby");

  const dmHistory = await client.listDirectMessages("maya", { token: "join-jwt-123", limit: 20 });
  assert.equal(dmHistory.self_cursor?.unread_count, 1);
  assert.equal("unread_count" in (dmHistory.peer_cursor ?? {}), false);

  const dmCursor = await client.getDirectReadCursor("maya", "join-jwt-123");
  assert.equal("unread_count" in (dmCursor.peer_cursor ?? {}), false);

  const dmPut = await client.putDirectReadCursor("maya", { last_read_message_id: "dm_2" }, "join-jwt-123");
  assert.equal(dmPut.self_cursor.unread_count, 0);
  assert.equal("unread_count" in (dmPut.peer_cursor ?? {}), false);
});

test("MumboAPIClient preserves optional reader metadata on PeerReadReceipt (omitting unread_count) and fetches user avatars with header-only Bearer + ETag", async () => {
  const { fetchImpl, requests } = createMockFetch((req) => {
    const url = req.url;
    if (url.includes("/api/v1/direct-messages/maya/read-cursor")) {
      return new Response(
        JSON.stringify({
          peer_identity: "maya",
          self_cursor: {
            identity: "alice",
            peer_identity: "maya",
            last_read_message_id: "dm_1",
            unread_count: 0,
          },
          peer_cursor: {
            identity: "maya",
            last_read_message_id: "dm_2",
            last_read_seq: 2,
            updated_at: "2026-12-26T17:42:00Z",
            display_name: " Maya ",
            has_avatar: true,
            avatar_etag: " sha-1 ",
            unread_count: 42,
          },
        }),
        { status: 200, headers: { "Content-Type": "application/json" } },
      );
    }
    if (url.includes("/api/v1/direct-messages/alex/read-cursor")) {
      return new Response(
        JSON.stringify({
          peer_identity: "alex",
          self_cursor: {
            identity: "alice",
            peer_identity: "alex",
            last_read_message_id: "dm_1",
            unread_count: 0,
          },
          peer_cursor: {
            identity: "alex",
            last_read_message_id: "dm_2",
            has_avatar: false,
            avatar_etag: "should-drop",
          },
        }),
        { status: 200, headers: { "Content-Type": "application/json" } },
      );
    }
    if (url.includes("/api/v1/users/maya/avatar")) {
      const h = new Headers(req.headers);
      if (h.get("if-none-match") === '"sha-1"') {
        return new Response(null, { status: 304, headers: { ETag: '"sha-1"' } });
      }
      return new Response(new Uint8Array([137, 80, 78, 71]), {
        status: 200,
        headers: { "Content-Type": "image/png", ETag: '"sha-1"' },
      });
    }
    if (url.includes("/api/v1/users/ghost/avatar")) {
      return new Response(null, { status: 404 });
    }
    return new Response("not found", { status: 404 });
  });

  const client = new MumboAPIClient("http://127.0.0.1:8080", fetchImpl);
  const mayaCursor = await client.getDirectReadCursor("maya", "join-jwt-999");
  assert.deepEqual(mayaCursor.peer_cursor, {
    identity: "maya",
    last_read_message_id: "dm_2",
    last_read_seq: 2,
    updated_at: "2026-12-26T17:42:00Z",
    display_name: "Maya",
    has_avatar: true,
    avatar_etag: "sha-1",
  });
  assert.equal("unread_count" in (mayaCursor.peer_cursor ?? {}), false);

  const alexCursor = await client.getDirectReadCursor("alex", "join-jwt-999");
  assert.equal(alexCursor.peer_cursor?.has_avatar, false);
  assert.equal("avatar_etag" in (alexCursor.peer_cursor ?? {}), false);

  const av1 = await client.getUserAvatar("maya", { token: "join-jwt-999" });
  assert.equal(av1.status, "ok");
  if (av1.status === "ok") {
    assert.equal(av1.eTag, '"sha-1"');
    assert.equal(av1.mimeType, "image/png");
  }
  const avReq = requests.find((r) => r.url.includes("/api/v1/users/maya/avatar"));
  assert.equal(avReq?.url.includes("join-jwt-999"), false);
  assert.equal(new Headers(avReq?.headers).get("authorization"), "Bearer join-jwt-999");

  const av304 = await client.getUserAvatar("maya", {
    token: "join-jwt-999",
    ifNoneMatch: '"sha-1"',
  });
  assert.equal(av304.status, "not_modified");

  const av404 = await client.getUserAvatar("ghost", { token: "join-jwt-999" });
  assert.equal(av404.status, "not_found");
});

test("hasEffectiveMovePermission defaults to false when omitted", () => {
  assert.equal(hasEffectiveMovePermission(undefined), false);
  assert.equal(hasEffectiveMovePermission(null), false);
  const legacy: EffectivePermissions = {
    traverse: true,
    enter: true,
    speak: true,
    text_message: true,
    screen_share: false,
    screen_share_audio: false,
    camera: false,
    write_acl: false,
  };
  assert.equal(hasEffectiveMovePermission(legacy), false);
  assert.equal(hasEffectiveMovePermission({ ...legacy, move: false }), false);
  assert.equal(hasEffectiveMovePermission({ ...legacy, move: true }), true);
});

test("MumboAPIClient moveChannelParticipant uses header-only Bearer auth and redacts secrets", async () => {
  const secretJwt = "eyJ.secret-move-jwt.sig";
  const secretPw = "super-secret-room-pw";
  const { fetchImpl, requests } = createMockFetch(() => {
    const res: MoveChannelParticipantResponse = {
      room_name: "mumbo-lobby",
      identity: "bob",
      action: "move",
      reason: "Move to ops",
      ok: true,
      target_channel_id: "ops",
      destination_room: "mumbo-ops",
      move_mode: "rpc_switch",
      request_id: "req-123",
    };
    return new Response(JSON.stringify(res), {
      status: 200,
      headers: { "Content-Type": "application/json" },
    });
  });

  const client = new MumboAPIClient("http://127.0.0.1:8080", fetchImpl);
  const moved = await client.moveChannelParticipant(
    "lobby/main",
    "bob user",
    { target_channel_id: "ops", reason: "  Move to ops  ", password: secretPw },
    secretJwt,
  );
  assert.equal(moved.ok, true);
  assert.equal(moved.move_mode, "rpc_switch");
  assert.equal(moved.destination_room, "mumbo-ops");

  assert.equal(requests.length, 1);
  assert.equal(requests[0].method, "POST");
  assert.equal(
    requests[0].url,
    "http://127.0.0.1:8080/api/v1/channels/lobby%2Fmain/participants/bob%20user/move",
  );
  assert.equal(requests[0].url.includes(secretJwt), false);
  assert.equal(requests[0].url.includes(secretPw), false);
  assert.equal(requests[0].headers.get("authorization"), `Bearer ${secretJwt}`);
  assert.equal(requests[0].headers.get("x-mumbo-identity"), null);
  const body = JSON.parse(requests[0].body ?? "{}") as Record<string, unknown>;
  assert.deepEqual(Object.keys(body).sort(), ["password", "reason", "target_channel_id"]);
  assert.equal(body.target_channel_id, "ops");
  assert.equal(body.reason, "Move to ops");
  assert.equal(body.password, secretPw);

  // Verify secret redaction on error responses.
  const errMock = createMockFetch(
    () =>
      new Response(
        JSON.stringify({
          error: {
            code: "invalid_channel_password",
            message: `Bad password ${secretPw} for token ${secretJwt}`,
          },
        }),
        { status: 403, headers: { "Content-Type": "application/json" } },
      ),
  );
  const errClient = new MumboAPIClient("http://127.0.0.1:8080", errMock.fetchImpl);
  await assert.rejects(
    () =>
      errClient.moveChannelParticipant(
        "lobby",
        "bob",
        { target_channel_id: "ops", password: secretPw },
        secretJwt,
      ),
    (err: unknown) => {
      assert.ok(err instanceof MumboAPIError);
      assert.equal(err.status, 403);
      assert.equal(err.code, "invalid_channel_password");
      assert.equal(err.message.includes(secretPw), false);
      assert.equal(err.message.includes(secretJwt), false);
      return true;
    },
  );

  // Validation guards before network call.
  await assert.rejects(
    () => errClient.moveChannelParticipant("lobby", "a".repeat(129), { target_channel_id: "ops" }, secretJwt),
    (err: unknown) => err instanceof MumboAPIError && err.status === 400 && err.code === "invalid_identity",
  );
  await assert.rejects(
    () => errClient.moveChannelParticipant("lobby", "bob", { target_channel_id: "ops", reason: "r".repeat(257) }, secretJwt),
    (err: unknown) => err instanceof MumboAPIError && err.status === 400 && err.code === "invalid_reason",
  );
  await assert.rejects(
    () => errClient.moveChannelParticipant("lobby", "bob", { target_channel_id: "ops" }, "   "),
    (err: unknown) => err instanceof MumboAPIError && err.status === 401 && err.code === "unauthorized",
  );
  assert.equal(errMock.requests.length, 1);
});

test("MumboAPIClient adminMoveParticipant posts clean payload with header-only Bearer auth", async () => {
  const adminToken = "adm-secret-token-xyz";
  const { fetchImpl, requests } = createMockFetch(
    () =>
      new Response(
        JSON.stringify({
          room_name: "mumbo-lobby",
          identity: "bob",
          action: "move",
          ok: true,
          target_channel_id: "ops",
          destination_room: "mumbo-ops",
          move_mode: "sfu_move",
        }),
        { status: 200, headers: { "Content-Type": "application/json" } },
      ),
  );
  const client = new MumboAPIClient("http://127.0.0.1:8080", fetchImpl);
  const res = await client.adminMoveParticipant(
    "mumbo-lobby",
    "bob",
    { target_channel_id: "ops", reason: "Mod move" },
    adminToken,
  );
  assert.equal(res.ok, true);
  assert.equal(res.move_mode, "sfu_move");
  assert.equal(
    requests[0].url,
    "http://127.0.0.1:8080/api/v1/admin/rooms/mumbo-lobby/participants/bob/move",
  );
  assert.equal(requests[0].headers.get("authorization"), `Bearer ${adminToken}`);
  assert.equal(requests[0].url.includes(adminToken), false);
  const body = JSON.parse(requests[0].body ?? "{}") as Record<string, unknown>;
  assert.deepEqual(body, { target_channel_id: "ops", reason: "Mod move" });
});

test("parseServerTimingHeader parses only numeric known stages and ignores untrusted text", () => {
  assert.deepEqual(
    parseServerTimingHeader("acl;dur=0.2, conflict;dur=0.4, mint;dur=1.1"),
    { acl_ms: 0.2, conflict_ms: 0.4, mint_ms: 1.1 },
  );
  assert.deepEqual(
    parseServerTimingHeader(
      'ACL; dur=2, token;dur=9.9;desc="eyJhbGci.secret", conflict;dur=-1, mint;dur=0.5, extra;dur=NaN',
    ),
    { acl_ms: 2, mint_ms: 0.5 },
  );
  assert.equal(parseServerTimingHeader(null), undefined);
  assert.equal(parseServerTimingHeader(""), undefined);
  assert.equal(parseServerTimingHeader("unknown;dur=1.2, mint;dur=Infinity"), undefined);
  assert.equal(parseServerTimingHeader("acl;dur=-0.1, conflict;dur=abc"), undefined);
});

test("MumboAPIClient requestJoinToken attaches redacted Server-Timing when present and omits when absent", async () => {
  let includeHeader = true;
  const { fetchImpl } = createMockFetch(() =>
    new Response(
      JSON.stringify({
        url: "wss://lk.example.com",
        token: "secret-jwt-value",
        channel_id: "gen",
        room_name: "mumbo-gen",
        identity: "alice",
        display_name: "Alice",
        expires_at: "2026-12-26T00:00:00Z",
      }),
      {
        status: 200,
        headers: {
          "Content-Type": "application/json",
          ...(includeHeader
            ? { "Server-Timing": "acl;dur=0.3, conflict;dur=1.2, mint;dur=0.8" }
            : {}),
        },
      },
    ),
  );
  const client = new MumboAPIClient("http://127.0.0.1:8080", fetchImpl);

  const withTiming = await client.requestJoinToken("gen", { identity: "alice" });
  assert.deepEqual(withTiming.server_timing, { acl_ms: 0.3, conflict_ms: 1.2, mint_ms: 0.8 });

  includeHeader = false;
  const withoutTiming = await client.requestJoinToken("gen", { identity: "alice" });
  assert.equal("server_timing" in withoutTiming, false);
});

test("MumboAPIClient getServerInfo tolerates missing livekit_url on legacy servers", async () => {
  const { fetchImpl } = createMockFetch(() =>
    new Response(
      JSON.stringify({
        name: "Legacy Mumbo",
        version: "0.0.9",
        protocol_version: "1",
        root_channel_id: "root",
        channel_count: 1,
      }),
      { status: 200, headers: { "Content-Type": "application/json" } },
    ),
  );
  const client = new MumboAPIClient("http://127.0.0.1:8080", fetchImpl);
  const info = await client.getServerInfo();
  assert.equal(info.name, "Legacy Mumbo");
  assert.equal(info.livekit_url, undefined);
});

test("MumboAPIClient setChannelTyping and setDirectTyping enforce method, headers, Cache-Control, and blank/self rejection", async () => {
  const { fetchImpl, requests } = createMockFetch((req) => {
    if (req.url.includes("/direct-messages/")) {
      return new Response(
        JSON.stringify({
          scope: "direct",
          peer_identity: "bob",
          identity: "alice",
          is_typing: true,
          expires_at: "2026-12-26T12:00:06Z",
        }),
        { status: 200, headers: { "Content-Type": "application/json", "Cache-Control": "no-store" } },
      );
    }
    return new Response(
      JSON.stringify({
        scope: "channel",
        channel_id: "chan/1",
        identity: "alice",
        is_typing: false,
      }),
      { status: 200, headers: { "Content-Type": "application/json" } },
    );
  });

  const client = new MumboAPIClient("https://mumbo.example.com", fetchImpl);

  const chRes = await client.setChannelTyping("chan/1", false, "join-jwt-abc");
  assert.equal(chRes.scope, "channel");
  assert.equal(chRes.is_typing, false);
  assert.equal(requests[0].method, "POST");
  assert.equal(requests[0].url, "https://mumbo.example.com/api/v1/channels/chan%2F1/typing");
  assert.equal(requests[0].headers.get("authorization"), "Bearer join-jwt-abc");
  assert.deepEqual(JSON.parse(requests[0].body ?? "{}"), { is_typing: false });

  const dmRes = await client.setDirectTyping("bob", true, "join-jwt-abc", "alice");
  assert.equal(dmRes.scope, "direct");
  assert.equal(dmRes.is_typing, true);
  assert.equal(requests[1].method, "POST");
  assert.equal(requests[1].url, "https://mumbo.example.com/api/v1/direct-messages/bob/typing");
  assert.equal(requests[1].headers.get("authorization"), "Bearer join-jwt-abc");
  assert.equal(requests[1].headers.get("cache-control"), "no-store");
  assert.deepEqual(JSON.parse(requests[1].body ?? "{}"), { is_typing: true });

  await assert.rejects(() => client.setChannelTyping("   ", true, "join-jwt-abc"), MumboAPIError);
  await assert.rejects(() => client.setChannelTyping("gen", true, "   "), MumboAPIError);
  await assert.rejects(() => client.setDirectTyping("   ", true, "join-jwt-abc"), MumboAPIError);
  await assert.rejects(() => client.setDirectTyping("alice", true, "join-jwt-abc", "alice"), MumboAPIError);

  const selfJwtPayload = btoa(JSON.stringify({ sub: "alice" }))
    .replace(/\+/g, "-")
    .replace(/\//g, "_")
    .replace(/=+$/, "");
  const fakeSelfJwt = `hdr.${selfJwtPayload}.sig`;
  await assert.rejects(() => client.setDirectTyping("alice", true, fakeSelfJwt), MumboAPIError);
  assert.equal(requests.length, 2, "Validation failures must not hit fetch");
});
