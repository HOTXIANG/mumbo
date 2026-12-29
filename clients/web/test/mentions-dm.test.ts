import assert from "node:assert/strict";
import { test } from "node:test";

import { sanitizeMentionIdentities } from "../src/attachments.ts";
import {
  MumboEventStreamClient,
  PUBLIC_EVENT_TYPES,
  shouldAdvancePublicEventID,
} from "../src/events.ts";
import type { PublicEvent } from "../src/events.ts";
import {
  LiveKitWebVoiceTransport,
  MumboAPIClient,
  MumboAPIError,
} from "../src/index.ts";
import type {
  LiveKitEventHandler,
  LiveKitRoomFactory,
  LiveKitRoomLike,
} from "../src/index.ts";
import { MumboWebClientController } from "../src/app/client-controller.ts";
import {
  MENTION_PREFS_STORAGE_KEY,
  applyPublicEvent,
  buildMentionCandidates,
  dtoToChatMessageEntry,
  extractActiveMentionQuery,
  extractMentionsFromBody,
  filterMentionCandidates,
  formatDirectMessagePreview,
  formatRelativeDirectTime,
  isAuthorizedDirectMessageEvent,
  isMessageMentioningUser,
  loadMentionPreferences,
  resolveDirectPeerIdentity,
  saveMentionPreferences,
  sumDirectUnreadCount,
  tokenizeMessageMentions,
  upsertDirectConversationFromMessage,
} from "../src/app/state.ts";
import type { StorageLike } from "../src/app/state.ts";

class MemoryStorage implements StorageLike {
  readonly data = new Map<string, string>();
  getItem(key: string): string | null {
    return this.data.get(key) ?? null;
  }
  setItem(key: string, value: string): void {
    this.data.set(key, value);
  }
  removeItem(key: string): void {
    this.data.delete(key);
  }
}

class FakeRoom implements LiveKitRoomLike {
  isRecording = false;
  disconnectCount = 0;
  localParticipant = {
    identity: "jordan",
    setMicrophoneEnabled: async () => undefined,
  };
  private readonly handlers = new Map<string, Set<LiveKitEventHandler>>();
  async connect(): Promise<void> {}
  async disconnect(): Promise<void> {
    this.disconnectCount += 1;
  }
  on(event: string, handler: LiveKitEventHandler): void {
    const bucket = this.handlers.get(event) ?? new Set<LiveKitEventHandler>();
    bucket.add(handler);
    this.handlers.set(event, bucket);
  }
  off(event: string, handler: LiveKitEventHandler): void {
    this.handlers.get(event)?.delete(handler);
  }
}

function makeRoomFactory(rooms: FakeRoom[] = []): LiveKitRoomFactory {
  return {
    createRoom: () => {
      const room = new FakeRoom();
      rooms.push(room);
      return room;
    },
  };
}

function makeJsonResponse(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}

function makeSseResponse(chunks: string[]): Response {
  const encoder = new TextEncoder();
  let idx = 0;
  const stream = new ReadableStream<Uint8Array>({
    pull(controller) {
      if (idx < chunks.length) {
        controller.enqueue(encoder.encode(chunks[idx++]));
      } else {
        controller.close();
      }
    },
  });
  return new Response(stream, {
    status: 200,
    headers: { "Content-Type": "text/event-stream" },
  });
}

test("listDirectConversations sends Bearer auth + cache no-store and sanitizes DTOs", async () => {
  let seenUrl = "";
  let seenInit: RequestInit | undefined;
  const client = new MumboAPIClient("http://127.0.0.1:8080", async (input, init) => {
    seenUrl = String(input);
    seenInit = init;
    return makeJsonResponse({
      conversations: [
        {
          peer_identity: "maya",
          peer_display_name: "Maya Lin",
          peer_has_avatar: true,
          peer_avatar_etag: '"abc123"',
          last_message_id: "msg_1",
          last_message_seq: 4,
          last_message_preview: "Sound check starts at 2pm",
          last_message_sender_identity: "maya",
          last_message_at: "2026-12-26T02:00:00Z",
          unread_count: 3,
        },
        {
          // has_avatar === false must drop avatar_etag
          peer_identity: "noah",
          peer_has_avatar: false,
          peer_avatar_etag: '"stale"',
          last_message_id: "msg_2",
          last_message_seq: 2,
          last_message_preview: "[Image]",
          last_message_sender_identity: "noah",
          last_message_at: "2026-12-25T02:00:00Z",
          unread_count: 0,
        },
      ],
    });
  });

  const res = await client.listDirectConversations({ token: "join-jwt-abc", limit: 250 });
  assert.equal(seenUrl, "http://127.0.0.1:8080/api/v1/direct-messages?limit=100");
  assert.equal(seenInit?.method, "GET");
  assert.equal(seenInit?.cache, "no-store");
  assert.equal(
    (seenInit?.headers as Record<string, string>)?.Authorization,
    "Bearer join-jwt-abc",
  );
  assert.equal(res.conversations.length, 2);
  assert.equal(res.conversations[0].peer_identity, "maya");
  assert.equal(res.conversations[0].unread_count, 3);
  assert.equal(res.conversations[1].peer_avatar_etag, undefined);
});

test("sendDirectMessage sends Bearer auth + no-store and rejects mention_all client-side", async () => {
  let fetchCalled = false;
  let capturedBody: Record<string, unknown> = {};
  let capturedCache: RequestCache | undefined;

  const client = new MumboAPIClient("http://127.0.0.1:8080", async (_input, init) => {
    fetchCalled = true;
    capturedCache = init?.cache;
    capturedBody = JSON.parse(String(init?.body)) as Record<string, unknown>;
    return makeJsonResponse(
      {
        message: {
          id: "dm_1",
          seq: 1,
          client_msg_id: "uuid-1",
          scope: "direct",
          sender_identity: "jordan",
          recipient_identity: "maya",
          body: "Hey @maya",
          format: "plain",
          mention_identities: ["maya"],
          created_at: "2026-12-26T02:00:00Z",
        },
        deduplicated: false,
      },
      201,
    );
  });

  await assert.rejects(
    () =>
      client.sendDirectMessage(
        "maya",
        { client_msg_id: "uuid-bad", body: "@all secret", mention_all: true },
        "jwt-secret",
      ),
    (err: unknown) =>
      err instanceof MumboAPIError && err.status === 400 && err.code === "invalid_message",
  );
  assert.equal(fetchCalled, false, "must reject mention_all before network request");

  await client.sendDirectMessage(
    "maya",
    {
      client_msg_id: "uuid-1",
      body: "Hey @maya",
      mention_identities: ["  maya  ", "maya", "", "bad\u0007id"],
      mention_all: false,
    },
    "jwt-secret",
  );
  assert.equal(fetchCalled, true);
  assert.equal(capturedCache, "no-store");
  assert.deepEqual(capturedBody.mention_identities, ["maya"]);
  assert.equal("mention_all" in capturedBody, false);

  // Also omit mention_identities when empty
  await client.sendDirectMessage(
    "maya",
    { client_msg_id: "uuid-2", body: "plain hi", mention_identities: ["  "] },
    "jwt-secret",
  );
  assert.equal("mention_identities" in capturedBody, false);
});

test("sendChannelMessage omits empty mention_identities and false mention_all", async () => {
  const bodies: Array<Record<string, unknown>> = [];
  const client = new MumboAPIClient("http://127.0.0.1:8080", async (_input, init) => {
    bodies.push(JSON.parse(String(init?.body)) as Record<string, unknown>);
    return makeJsonResponse({
      message: {
        id: "m1",
        seq: 1,
        client_msg_id: "c1",
        scope: "channel",
        channel_id: "ch-1",
        sender_identity: "jordan",
        body: "hi",
        format: "plain",
        created_at: "2026-12-26T02:00:00Z",
      },
      deduplicated: false,
    });
  });

  await client.sendChannelMessage(
    "ch-1",
    { client_msg_id: "c1", body: "hi", mention_identities: [], mention_all: false },
    "jwt",
  );
  assert.equal("mention_identities" in bodies[0], false);
  assert.equal("mention_all" in bodies[0], false);

  await client.sendChannelMessage(
    "ch-1",
    {
      client_msg_id: "c2",
      body: "hey @all @maya",
      mention_identities: ["maya", "maya"],
      mention_all: true,
    },
    "jwt",
  );
  assert.deepEqual(bodies[1].mention_identities, ["maya"]);
  assert.equal(bodies[1].mention_all, true);
});

test("direct_message_created SSE preserves lastEventId and enforces fail-closed guards", async () => {
  assert.ok(PUBLIC_EVENT_TYPES.includes("direct_message_created"));
  assert.equal(
    shouldAdvancePublicEventID({ id: 0, type: "direct_message_created" }, undefined),
    false,
  );
  assert.equal(
    shouldAdvancePublicEventID({ id: 99, type: "direct_message_created" }, "99"),
    false,
  );
  assert.equal(
    shouldAdvancePublicEventID(
      {
        id: 50,
        type: "read_cursor_updated",
        read_cursor: {
          scope: "direct",
          identity: "maya",
          peer_identity: "jordan",
          last_read_message_id: "dm_1",
          updated_at: "2026-12-26T02:00:00Z",
        },
      },
      "50",
    ),
    false,
  );
  assert.equal(shouldAdvancePublicEventID({ id: 42, type: "message_created" }, "42"), true);
  assert.equal(shouldAdvancePublicEventID({ id: 0, type: "message_created" }, "0"), false);

  const received: PublicEvent[] = [];
  const sseChunks = [
    'id: 10\nevent: message_created\ndata: {"id":10,"timestamp":"2026-12-26T02:00:00Z","type":"message_created","channel_id":"ch-1","message":{"id":"m10","seq":10,"client_msg_id":"c10","scope":"channel","channel_id":"ch-1","sender_identity":"maya","body":"hi","format":"plain","created_at":"2026-12-26T02:00:00Z"}}\n\n',
    'event: direct_message_created\ndata: {"id":0,"timestamp":"2026-12-26T02:00:01Z","type":"direct_message_created","identity":"jordan","message":{"id":"dm1","seq":1,"client_msg_id":"d1","scope":"direct","sender_identity":"maya","recipient_identity":"jordan","body":"secret dm","format":"plain","mention_all":true,"created_at":"2026-12-26T02:00:01Z"}}\n\n',
  ];

  const stream = new MumboEventStreamClient({
    baseUrl: "http://127.0.0.1:8080",
    bearerToken: "jwt-123",
    fetchImpl: async () => makeSseResponse(sseChunks),
    reconnectPolicy: { maxAttempts: 0 },
    onEvent: (ev) => received.push(ev),
  });
  stream.start();
  await new Promise((r) => setTimeout(r, 30));
  stream.stop();

  assert.equal(stream.getLastEventId(), "10", "private DM frame must never advance lastEventId");
  const dmEv = received.find((e) => e.type === "direct_message_created");
  assert.ok(dmEv);
  assert.equal(dmEv.id, 0);
  assert.equal(dmEv.message?.mention_all, undefined, "mention_all must be stripped on DM");
  assert.equal(dmEv.channel_id, undefined);
});

test("applyPublicEvent drops third-party DMs and prevents DM leakage into channel timeline", () => {
  const dmEvent: PublicEvent = {
    id: 0,
    timestamp: "2026-12-26T02:00:00Z",
    type: "direct_message_created",
    message: {
      id: "dm_x",
      seq: 1,
      client_msg_id: "c_x",
      scope: "direct",
      sender_identity: "maya",
      recipient_identity: "alex",
      body: "not for jordan",
      format: "plain",
      created_at: "2026-12-26T02:00:00Z",
    },
  };

  assert.equal(isAuthorizedDirectMessageEvent(dmEvent.message, "jordan"), false);
  assert.equal(isAuthorizedDirectMessageEvent(dmEvent.message, ""), false);
  assert.equal(isAuthorizedDirectMessageEvent(dmEvent.message, "maya"), true);
  assert.equal(isAuthorizedDirectMessageEvent(dmEvent.message, "alex"), true);
  assert.equal(resolveDirectPeerIdentity(dmEvent.message, "maya"), "alex");
  assert.equal(resolveDirectPeerIdentity(dmEvent.message, "alex"), "maya");

  const thirdPartyApplied = applyPublicEvent([], [], dmEvent, {}, "jordan");
  assert.equal(thirdPartyApplied.directMessageCreated, undefined);
  assert.equal(thirdPartyApplied.messageCreated, undefined);

  const authApplied = applyPublicEvent([], [], dmEvent, {}, "alex");
  assert.equal(authApplied.directMessageCreated?.peerIdentity, "maya");
  assert.equal(authApplied.messageCreated, undefined);

  // Leaked direct message inside message_created must be rejected completely
  const leakedChannelEv: PublicEvent = {
    id: 55,
    timestamp: "2026-12-26T02:00:00Z",
    type: "message_created",
    channel_id: "ch-1",
    message: {
      id: "dm_leak",
      seq: 1,
      client_msg_id: "c_leak",
      scope: "direct",
      channel_id: "ch-1",
      sender_identity: "maya",
      recipient_identity: "jordan",
      body: "leaked",
      format: "plain",
      created_at: "2026-12-26T02:00:00Z",
    },
  };
  const leakApplied = applyPublicEvent([], [], leakedChannelEv, {}, "jordan");
  assert.equal(leakApplied.messageCreated, undefined);
});

test("mention query extraction, ranking, extraction, tokenizer reconstruction, and mentionAll DM suppression", () => {
  // Query boundaries
  assert.deepEqual(extractActiveMentionQuery("@ma", 3), {
    query: "ma",
    startIndex: 0,
    endIndex: 3,
  });
  assert.deepEqual(extractActiveMentionQuery("你好@小", 4), {
    query: "小",
    startIndex: 2,
    endIndex: 4,
  });
  assert.deepEqual(extractActiveMentionQuery("hi (@al", 7), {
    query: "al",
    startIndex: 4,
    endIndex: 7,
  });
  assert.equal(extractActiveMentionQuery("alice@example.com", 10), null);
  assert.equal(extractActiveMentionQuery("foo.bar@baz", 11), null);
  assert.equal(extractActiveMentionQuery("user_1@host", 11), null);
  // Surrogate pair safety: emoji before `@`
  const emojiText = "🎉@ma";
  assert.deepEqual(extractActiveMentionQuery(emojiText, emojiText.length), {
    query: "ma",
    startIndex: 2,
    endIndex: 5,
  });

  // Ranking: @all pinned in channel, hidden in DM; in-channel > online > history; self excluded
  const pool = buildMentionCandidates({
    participants: [
      {
        identity: "jordan",
        display_name: "Jordan",
        channel_id: "ch-1",
        room_name: "r1",
        is_muted: false,
        joined_at: "2026-12-26T00:00:00Z",
      },
      {
        identity: "maya",
        display_name: "Maya Lin",
        channel_id: "ch-1",
        room_name: "r1",
        is_muted: false,
        joined_at: "2026-12-26T00:00:00Z",
      },
      {
        identity: "alex",
        display_name: "Alex Rivera",
        channel_id: "ch-2",
        room_name: "r2",
        is_muted: false,
        joined_at: "2026-12-26T00:00:00Z",
      },
    ],
    activeChannelId: "ch-1",
    historyEntries: [
      {
        id: "h1",
        channelId: "ch-1",
        kind: "chat",
        senderId: "noah",
        senderName: "Noah Park",
        body: "earlier",
        sentAtIso: "2026-12-26T00:00:00Z",
        status: "sent",
      },
    ],
    selfIdentity: "jordan",
  });

  const channelRanked = filterMentionCandidates({
    candidates: pool,
    query: "",
    includeAll: true,
    selfIdentity: "jordan",
  });
  assert.deepEqual(
    channelRanked.map((c) => c.identity),
    ["all", "maya", "alex", "noah"],
  );

  const dmRanked = filterMentionCandidates({
    candidates: pool,
    query: "",
    includeAll: false,
    selfIdentity: "jordan",
  });
  assert.equal(dmRanked.some((c) => c.kind === "all"), false);
  assert.deepEqual(
    dmRanked.map((c) => c.identity),
    ["maya", "alex", "noah"],
  );

  // Phantom-mention prevention & longest-prefix match
  const extracted = extractMentionsFromBody(
    "Ping @al_long and @all plus email a@al",
    ["al", "al_long", "maya"],
    false,
  );
  assert.deepEqual(extracted.mentionIdentities, ["al_long"]);
  assert.equal(extracted.mentionAll, true);

  const dmExtracted = extractMentionsFromBody("Ping @all @所有人 @maya", ["maya"], true);
  assert.deepEqual(dmExtracted.mentionIdentities, ["maya"]);
  assert.equal(dmExtracted.mentionAll, false);

  // Tokenizer exact reconstruction invariant
  const sampleBody = "Hey @al_long and @all, check alice@al and @al!";
  const tokens = tokenizeMessageMentions(
    sampleBody,
    ["al", "al_long"],
    true,
    { al: "Al", al_long: "Al Long" },
  );
  assert.equal(
    tokens.map((t) => t.raw).join(""),
    sampleBody,
    "concatenating token.raw must reconstruct exact body",
  );
  const mentionTokens = tokens.filter((t) => t.kind !== "text");
  assert.deepEqual(
    mentionTokens.map((t) => [t.kind, t.raw, t.label]),
    [
      ["mention_user", "@al_long", "@Al Long"],
      ["mention_all", "@all", "@all"],
      ["mention_user", "@al", "@Al"],
    ],
  );

  // @all suppressed when mentionAll is false
  const gatedTokens = tokenizeMessageMentions("Hello @all", [], false);
  assert.equal(gatedTokens.length, 1);
  assert.equal(gatedTokens[0].kind, "text");

  // Mention detection excludes self, ignored, system, and DM mentionAll
  assert.equal(
    isMessageMentioningUser(
      { kind: "chat", senderId: "maya", mentionIdentities: ["jordan"], mentionAll: false },
      "jordan",
    ),
    true,
  );
  assert.equal(
    isMessageMentioningUser(
      { kind: "chat", senderId: "maya", mentionIdentities: ["jordan"], mentionAll: false },
      "jordan",
      { ignoredIdentities: ["maya"] },
    ),
    false,
  );
  assert.equal(
    isMessageMentioningUser(
      { kind: "chat", senderId: "jordan", mentionIdentities: ["jordan"], mentionAll: true },
      "jordan",
    ),
    false,
  );
  assert.equal(
    isMessageMentioningUser(
      { kind: "chat", senderId: "maya", variant: "pm", mentionAll: true },
      "jordan",
    ),
    false,
  );

  const dmDtoEntry = dtoToChatMessageEntry({
    id: "dm_2",
    seq: 2,
    client_msg_id: "c_2",
    scope: "direct",
    sender_identity: "maya",
    recipient_identity: "jordan",
    body: "hi",
    format: "plain",
    mention_all: true,
    created_at: "2026-12-26T02:00:00Z",
  });
  assert.equal(dmDtoEntry.mentionAll, undefined);
});

test("sanitizeMentionIdentities caps, deduplicates, trims, and rejects control chars", () => {
  const cleaned = sanitizeMentionIdentities(["  alice ", "alice", "", "x\ny", "bob"]);
  assert.deepEqual(cleaned, ["alice", "bob"]);
  const many = Array.from({ length: 80 }, (_, i) => `u${i}`);
  assert.equal(sanitizeMentionIdentities(many).length, 50);
});

test("mention preferences persistence stores ONLY notifyChatMention and ignoredIdentities", () => {
  const storage = new MemoryStorage();
  saveMentionPreferences(
    { notifyChatMention: false, ignoredIdentities: ["sam", "sam", ""] },
    storage,
  );
  assert.deepEqual(Array.from(storage.data.keys()), [MENTION_PREFS_STORAGE_KEY]);
  const raw = JSON.parse(storage.data.get(MENTION_PREFS_STORAGE_KEY)!) as Record<string, unknown>;
  assert.deepEqual(Object.keys(raw).sort(), ["ignoredIdentities", "notifyChatMention"]);
  assert.deepEqual(loadMentionPreferences(storage), {
    notifyChatMention: false,
    ignoredIdentities: ["sam"],
  });
});

test("DM preview/relative formatting and inbox sorting/unread summation", () => {
  assert.equal(formatDirectMessagePreview("   hello \n  world  "), "hello world");
  assert.equal(formatDirectMessagePreview("   ", ["att_0123456789abcdef0123456789abcdef"]), "[Image]");
  const now = new Date("2026-12-26T12:00:00Z");
  assert.equal(formatRelativeDirectTime("2026-12-26T11:59:30Z", now), "now");
  assert.equal(formatRelativeDirectTime("2026-12-26T11:58:00Z", now), "2m");
  assert.equal(formatRelativeDirectTime("2026-12-26T10:00:00Z", now), "2h");
  assert.equal(formatRelativeDirectTime("2026-12-25T10:00:00Z", now), "1d");

  const updated = upsertDirectConversationFromMessage(
    [],
    {
      id: "dm_10",
      channelId: "",
      kind: "chat",
      senderId: "maya",
      senderName: "Maya",
      body: "Ready?",
      sentAtIso: "2026-12-26T11:58:00Z",
      status: "sent",
      variant: "pm",
      seq: 3,
    },
    "maya",
    { localIdentity: "jordan", peerDisplayName: "Maya Lin", incrementUnread: true },
  );
  assert.equal(updated.length, 1);
  assert.equal(updated[0].unread_count, 1);
  assert.equal(sumDirectUnreadCount(updated, {}), 1);
});

test("controller guards stale DM inbox GET, keeps voice alive on Back, and wipes cleanly on disconnect", async () => {
  const rooms: FakeRoom[] = [];
  const transport = new LiveKitWebVoiceTransport({ roomFactory: makeRoomFactory(rooms) });
  const storage = new MemoryStorage();
  let resolveInbox!: (value: Response) => void;
  let inboxFetchStarted = false;

  const controller = new MumboWebClientController({
    transport,
    storage,
    fetchImpl: async (input, init) => {
      const url = String(input);
      if (url.endsWith("/api/v1/server")) {
        return makeJsonResponse({
          name: "Test Server",
          version: "1.0.0",
          protocol_version: "1",
          livekit_url: "ws://127.0.0.1:7880",
          root_channel_id: "ch-1",
          channel_count: 2,
        });
      }
      if (url.endsWith("/api/v1/channels")) {
        return makeJsonResponse({
          channels: [
            { id: "ch-1", parent_id: null, name: "Studio-Lobby", description: "", position: 0, max_users: 0, room_name: "r1", created_at: "2026-12-26T00:00:00Z" },
            { id: "ch-2", parent_id: null, name: "Design-Review", description: "", position: 1, max_users: 0, room_name: "r2", created_at: "2026-12-26T00:00:00Z" },
          ],
        });
      }
      if (url.endsWith("/api/v1/presence")) {
        return makeJsonResponse({ participants: [] });
      }
      if (url.endsWith("/api/v1/channels/ch-1/token")) {
        return makeJsonResponse({
          url: "ws://127.0.0.1:7880",
          token: "join-jwt-jordan",
          channel_id: "ch-1",
          room_name: "r1",
          identity: "jordan",
          display_name: "Jordan",
          expires_at: "2026-12-27T00:00:00Z",
        });
      }
      if (url.includes("/api/v1/direct-messages") && !url.includes("/maya") && init?.method === "GET") {
        inboxFetchStarted = true;
        return new Promise<Response>((resolve) => {
          resolveInbox = resolve;
        });
      }
      if (url.includes("/api/v1/direct-messages/maya") && init?.method === "POST") {
        return makeJsonResponse(
          {
            message: {
              id: "dm_live_1",
              seq: 5,
              client_msg_id: JSON.parse(String(init.body)).client_msg_id,
              scope: "direct",
              sender_identity: "jordan",
              recipient_identity: "maya",
              body: "newer live dm",
              format: "plain",
              created_at: "2026-12-26T12:00:00Z",
            },
            deduplicated: false,
          },
          201,
        );
      }
      if (url.includes("/api/v1/events")) {
        return makeSseResponse([]);
      }
      return makeJsonResponse({ messages: [], has_more: false, streams: [], read_cursors: [], total_readers: 0 });
    },
  });

  controller.setServerUrl("http://127.0.0.1:8080");
  controller.setIdentity("jordan");
  controller.setDisplayName("Jordan");
  await controller.connectToServer();
  await controller.joinChannel("ch-1");
  // Post-join DM inbox refresh is deferred ~250–300 ms (Issue #970).
  await new Promise((r) => setTimeout(r, 340));
  assert.equal(inboxFetchStarted, true);

  // Send a newer optimistic DM while inbox GET is still in flight
  await controller.sendDirectMessage("maya", "newer live dm");
  // Resolve stale inbox GET with older row
  resolveInbox(
    makeJsonResponse({
      conversations: [
        {
          peer_identity: "maya",
          last_message_id: "dm_stale",
          last_message_seq: 1,
          last_message_preview: "stale preview",
          last_message_sender_identity: "maya",
          last_message_at: "2026-12-26T09:00:00Z",
          unread_count: 9,
        },
      ],
    }),
  );
  await new Promise((r) => setTimeout(r, 20));

  const mayaConv = controller.getState().directConversations.find((c) => c.peer_identity === "maya");
  assert.equal(mayaConv?.last_message_preview, "newer live dm", "stale GET must not clobber newer DM row");

  // Open DM & Back to #Studio-Lobby must keep LiveKit voice alive!
  const disconnectsBefore = rooms[0].disconnectCount;
  controller.openDirectMessage("maya", "Maya Lin");
  assert.equal(controller.getState().activeDirectPeer, "maya");
  controller.closeDirectMessage();
  assert.equal(controller.getState().activeDirectPeer, null);
  assert.equal(controller.getState().connectionState.status, "connected");
  assert.equal(rooms[0].disconnectCount, disconnectsBefore);

  // Disconnect wipes all DM & mention unread state cleanly
  await controller.disconnectServer();
  assert.equal(controller.getState().directConversations.length, 0);
  assert.deepEqual(controller.getState().directMessagesByPeer, {});
  assert.equal(controller.getState().activeDirectPeer, null);
  assert.deepEqual(controller.getState().mentionUnreadCountByChannel, {});
  assert.equal(storage.data.size, 0, "DM data must never be persisted to storage");

  controller.dispose();
});
