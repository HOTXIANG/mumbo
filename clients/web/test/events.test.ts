import assert from "node:assert/strict";
import { test } from "node:test";

import {
  MumboEventStreamClient,
  SseLineParser,
  buildEventsStreamUrl,
  sanitizeReadCursorPayload,
  sanitizeTypingUpdatedPayload,
  shouldAdvancePublicEventID,
} from "../src/events.ts";
import type {
  EventSourceFactoryContext,
  EventSourceLike,
  EventSourceListener,
  LagEventPayload,
  MumboEventStreamState,
  PublicEvent,
} from "../src/events.ts";

class FakeEventSource implements EventSourceLike {
  readonly url: string;
  readonly context: EventSourceFactoryContext;
  onopen: ((event: unknown) => void) | null = null;
  onerror: ((event: unknown) => void) | null = null;
  onmessage: ((event: { data: string; lastEventId?: string; type?: string }) => void) | null = null;
  closed = false;

  private readonly listeners = new Map<string, Set<EventSourceListener>>();

  constructor(url: string, context: EventSourceFactoryContext) {
    this.url = url;
    this.context = context;
  }

  addEventListener(type: string, listener: EventSourceListener): void {
    const bucket = this.listeners.get(type) ?? new Set<EventSourceListener>();
    bucket.add(listener);
    this.listeners.set(type, bucket);
  }

  removeEventListener(type: string, listener: EventSourceListener): void {
    this.listeners.get(type)?.delete(listener);
  }

  close(): void {
    this.closed = true;
  }

  emitOpen(): void {
    this.onopen?.({});
  }

  emitError(): void {
    this.onerror?.({});
  }

  emitNamed(type: string, data: string, lastEventId?: string): void {
    const bucket = this.listeners.get(type);
    if (!bucket) return;
    for (const listener of bucket) {
      listener({ type, data, lastEventId });
    }
  }
}

test("buildEventsStreamUrl validates scheme, credentials, and event types", () => {
  assert.equal(
    buildEventsStreamUrl("https://mumbo.example.com/"),
    "https://mumbo.example.com/api/v1/events",
  );
  assert.equal(
    buildEventsStreamUrl("http://127.0.0.1:8080/sub/", {
      types: ["channel_created", "presence_updated", "channel_created"],
    }),
    "http://127.0.0.1:8080/sub/api/v1/events?types=channel_created%2Cpresence_updated",
  );

  assert.throws(() => buildEventsStreamUrl("ws://127.0.0.1:8080"), /http or https/);
  assert.throws(() => buildEventsStreamUrl("https://user:pass@mumbo.example.com"), /credentials/);
  assert.throws(
    () => buildEventsStreamUrl("https://mumbo.example.com", { types: ["invalid" as "channel_created"] }),
    /unsupported event type/,
  );
});

test("MumboEventStreamClient consumes channel/presence/lag events and tracks Last-Event-ID", () => {
  const created: FakeEventSource[] = [];
  const allEvents: PublicEvent[] = [];
  const channelEvents: PublicEvent[] = [];
  const presenceEvents: PublicEvent[] = [];
  const lagEvents: LagEventPayload[] = [];
  const states: MumboEventStreamState[] = [];
  const errors: Error[] = [];

  const client = new MumboEventStreamClient({
    baseUrl: "https://mumbo.example.com",
    types: ["channel_created", "channel_updated", "channel_deleted", "presence_updated"],
    eventSourceFactory: (url, ctx) => {
      const es = new FakeEventSource(url, ctx);
      created.push(es);
      return es;
    },
    onStateChange: (s) => states.push(s),
    onError: (e) => errors.push(e),
  });

  client.subscribe((ev) => allEvents.push(ev));
  client.subscribeChannelEvents((ev) => channelEvents.push(ev));
  client.subscribePresenceEvents((ev) => presenceEvents.push(ev));
  client.subscribeLag((lag) => lagEvents.push(lag));

  client.start();
  assert.equal(created.length, 1);
  assert.equal(client.getState(), "connecting");

  const es = created[0];
  es.emitOpen();
  assert.equal(client.getState(), "open");

  es.emitNamed(
    "channel_created",
    JSON.stringify({
      id: 10,
      timestamp: "2026-12-24T12:00:00Z",
      type: "channel_created",
      channel_id: "gen",
      channel: { id: "gen", name: "General", room_name: "mumbo-gen" },
    }),
    "10",
  );
  es.emitNamed(
    "presence_updated",
    JSON.stringify({
      id: 12,
      timestamp: "2026-12-24T12:00:05Z",
      type: "presence_updated",
      channel_id: "gen",
      participants: [{ identity: "alice", display_name: "Alice" }],
    }),
    "12",
  );
  es.emitNamed(
    "lag",
    JSON.stringify({ dropped: 3, reason: "slow_consumer", last_event_id: "15" }),
  );
  // Malformed frame reports error without closing stream.
  es.emitNamed("channel_updated", "{not-json");

  assert.equal(allEvents.length, 2);
  assert.equal(channelEvents.length, 1);
  assert.equal(presenceEvents.length, 1);
  assert.equal(lagEvents.length, 1);
  assert.equal(lagEvents[0].dropped, 3);
  assert.equal(client.getLastEventId(), "15");
  assert.equal(errors.length, 1);
  assert.equal(client.getState(), "open");

  client.stop();
  assert.equal(es.closed, true);
  assert.equal(client.getState(), "closed");
  assert.deepEqual(states, ["connecting", "open", "closed"]);
});

test("MumboEventStreamClient reconnects with bounded exponential backoff and passes lastEventId", () => {
  const created: FakeEventSource[] = [];
  const scheduled: Array<{ delayMs: number; fn: () => void }> = [];
  let timerSeq = 1;
  const errors: Error[] = [];

  const client = new MumboEventStreamClient({
    baseUrl: "http://127.0.0.1:8080",
    lastEventId: "4",
    reconnectPolicy: {
      initialDelayMs: 100,
      maxDelayMs: 250,
      multiplier: 2,
      jitterRatio: 0,
      maxAttempts: 2,
    },
    eventSourceFactory: (url, ctx) => {
      const es = new FakeEventSource(url, ctx);
      created.push(es);
      return es;
    },
    setTimeoutFn: (fn, delayMs) => {
      scheduled.push({ delayMs, fn });
      return timerSeq++;
    },
    clearTimeoutFn: () => {},
    onError: (e) => errors.push(e),
  });

  client.start();
  assert.equal(created.length, 1);
  assert.equal(created[0].context.lastEventId, "4");

  created[0].emitNamed(
    "channel_deleted",
    JSON.stringify({ id: 7, timestamp: "2026-12-24T12:01:00Z", type: "channel_deleted", channel_id: "old" }),
    "7",
  );
  created[0].emitError();
  assert.equal(client.getState(), "reconnecting");
  assert.equal(scheduled.length, 1);
  assert.equal(scheduled[0].delayMs, 100);

  scheduled[0].fn();
  assert.equal(created.length, 2);
  assert.equal(created[1].context.lastEventId, "7");

  created[1].emitError();
  assert.equal(scheduled.length, 2);
  assert.equal(scheduled[1].delayMs, 200);

  scheduled[1].fn();
  assert.equal(created.length, 3);
  created[2].emitError();

  // Max attempts reached -> closed.
  assert.equal(client.getState(), "closed");
  assert.equal(errors.length, 1);
  assert.match(errors[0].message, /max attempts exceeded/);
});

test("MumboEventStreamClient uses header-only Bearer fetch streaming, parses message_created/read_cursor_updated, and preserves lastEventId when id is omitted", async () => {
  const requests: Array<{ url: string; headers: Headers; signal: AbortSignal | null | undefined }> = [];
  const controllers: ReadableStreamDefaultController<Uint8Array>[] = [];
  const encoder = new TextEncoder();

  const fakeFetch: typeof fetch = async (input, init) => {
    const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    const headers = new Headers(init?.headers);
    requests.push({ url, headers, signal: init?.signal });
    const body = new ReadableStream<Uint8Array>({
      start(controller) {
        controllers.push(controller);
      },
    });
    return new Response(body, {
      status: 200,
      headers: { "Content-Type": "text/event-stream" },
    });
  };

  const received: PublicEvent[] = [];
  const messageEvents: PublicEvent[] = [];
  const cursorEvents: PublicEvent[] = [];
  const errors: Error[] = [];

  const client = new MumboEventStreamClient({
    baseUrl: "https://mumbo.example.com",
    bearerToken: "jwt-secret-header-only",
    fetchImpl: fakeFetch,
    reconnectPolicy: { initialDelayMs: 50, maxDelayMs: 50, multiplier: 1, jitterRatio: 0, maxAttempts: 3 },
    onEvent: (e) => received.push(e),
    onError: (e) => errors.push(e),
  });
  client.subscribeMessageEvents((e) => messageEvents.push(e));
  client.subscribeReadCursorEvents((e) => cursorEvents.push(e));

  client.start();
  await new Promise((r) => setTimeout(r, 10));

  assert.equal(requests.length, 1);
  assert.equal(requests[0].url, "https://mumbo.example.com/api/v1/events");
  assert.equal(requests[0].url.includes("token"), false, "SSE URL must NEVER carry query-string tokens");
  assert.equal(requests[0].url.includes("jwt-secret-header-only"), false);
  assert.equal(requests[0].headers.get("authorization"), "Bearer jwt-secret-header-only");
  assert.equal(requests[0].headers.get("accept"), "text/event-stream");

  // Push message_created with id: 42
  controllers[0].enqueue(
    encoder.encode(
      `id: 42\nevent: message_created\ndata: ${JSON.stringify({
        id: 42,
        timestamp: "2026-12-26T00:00:00Z",
        type: "message_created",
        channel_id: "lobby",
        message: {
          id: "msg_42",
          seq: 10,
          client_msg_id: "uuid-42",
          scope: "channel",
          channel_id: "lobby",
          sender_identity: "maya",
          sender_display_name: "Maya",
          body: "Hello from macOS!",
          format: "plain",
          created_at: "2026-12-26T00:00:00Z",
        },
      })}\n\n`,
    ),
  );

  // Push DM read_cursor_updated WITHOUT id: line (wire omits id:, JSON id is 0)
  controllers[0].enqueue(
    encoder.encode(
      `event: read_cursor_updated\ndata: ${JSON.stringify({
        id: 0,
        timestamp: "2026-12-26T00:00:05Z",
        type: "read_cursor_updated",
        identity: "maya",
        read_cursor: {
          scope: "direct",
          identity: "maya",
          peer_identity: "alice",
          last_read_message_id: "dm_7",
          last_read_seq: 7,
          unread_count: 99,
          updated_at: "2026-12-26T00:00:05Z",
        },
      })}\n\n`,
    ),
  );

  // Push forbidden secret key -> rejected cleanly without closing stream
  controllers[0].enqueue(
    encoder.encode(
      `event: read_cursor_updated\ndata: ${JSON.stringify({
        id: 0,
        timestamp: "2026-12-26T00:00:06Z",
        type: "read_cursor_updated",
        read_cursor: {
          scope: "channel",
          identity: "maya",
          channel_id: "lobby",
          last_read_message_id: "msg_42",
          token: "should-reject",
          updated_at: "2026-12-26T00:00:06Z",
        },
      })}\n\n`,
    ),
  );

  await new Promise((r) => setTimeout(r, 15));

  assert.equal(messageEvents.length, 1);
  assert.equal(messageEvents[0].message?.body, "Hello from macOS!");
  assert.equal(cursorEvents.length, 1);
  assert.equal("unread_count" in (cursorEvents[0].read_cursor ?? {}), false, "unread_count must be omitted from read_cursor_updated");
  assert.equal(client.getLastEventId(), "42", "Missing id: line on DM frame must preserve lastEventId");
  assert.equal(errors.length, 1);
  assert.match(errors[0].message, /forbidden key/);

  // Rotating token immediately aborts previous stream and sends new Bearer header + Last-Event-ID
  client.setBearerToken("jwt-rotated-v2");
  await new Promise((r) => setTimeout(r, 10));
  assert.equal(requests[0].signal?.aborted, true);
  assert.equal(requests.length, 2);
  assert.equal(requests[1].headers.get("authorization"), "Bearer jwt-rotated-v2");
  assert.equal(requests[1].headers.get("last-event-id"), "42");
  assert.equal(requests[1].url.includes("jwt-rotated-v2"), false);

  // stop() immediately aborts active stream and clears Bearer token
  client.stop();
  assert.equal(requests[1].signal?.aborted, true);
  assert.equal(client.getBearerTokenPresent(), false);
  assert.equal(client.getState(), "closed");

  // Direct parser check for CRLF chunk boundaries
  const parser = new SseLineParser();
  assert.deepEqual(parser.push("event: ping\r"), []);
  assert.deepEqual(parser.push("\ndata: {\"a\":1}\r\n\r\n"), [{ event: "ping", data: "{\"a\":1}" }]);

  assert.throws(
    () =>
      sanitizeReadCursorPayload({
        scope: "channel",
        identity: "alice",
        channel_id: "lobby",
        last_read_message_id: "m1",
        secret: "nope",
        updated_at: "2026-12-26T00:00:00Z",
      }),
    /forbidden key/,
  );

  // Enriched optional profile metadata passes through cleanly without unread_count.
  const enriched = sanitizeReadCursorPayload({
    scope: "channel",
    identity: "maya",
    channel_id: "lobby",
    last_read_message_id: "m9",
    last_read_seq: 9,
    updated_at: "2026-12-26T17:42:00Z",
    unread_count: 99,
    display_name: "  Maya Chen  ",
    has_avatar: true,
    avatar_etag: "  etag-abc123  ",
  });
  assert.deepEqual(enriched, {
    scope: "channel",
    identity: "maya",
    channel_id: "lobby",
    last_read_message_id: "m9",
    last_read_seq: 9,
    updated_at: "2026-12-26T17:42:00Z",
    display_name: "Maya Chen",
    has_avatar: true,
    avatar_etag: "etag-abc123",
  });
  assert.equal("unread_count" in (enriched ?? {}), false);

  // Explicitly false has_avatar drops avatar_etag.
  const clearedAvatar = sanitizeReadCursorPayload({
    scope: "direct",
    identity: "maya",
    peer_identity: "alice",
    last_read_message_id: "dm_9",
    updated_at: "2026-12-26T17:43:00Z",
    has_avatar: false,
    avatar_etag: "stale-etag",
  });
  assert.equal(clearedAvatar?.has_avatar, false);
  assert.equal("avatar_etag" in (clearedAvatar ?? {}), false);
  assert.equal("unread_count" in (clearedAvatar ?? {}), false);
});

test("sanitizeTypingUpdatedPayload and shouldAdvancePublicEventID protect replay cursor and reject secrets", async () => {
  assert.throws(
    () =>
      sanitizeTypingUpdatedPayload({
        scope: "channel",
        identity: "alice",
        channel_id: "lobby",
        is_typing: true,
        updated_at: "2026-12-26T12:00:00Z",
        token: "leak",
      }),
    /forbidden key/,
  );

  assert.equal(
    sanitizeTypingUpdatedPayload({
      scope: "unknown",
      identity: "alice",
      channel_id: "lobby",
      is_typing: true,
      updated_at: "2026-12-26T12:00:00Z",
    }),
    null,
  );

  assert.equal(
    sanitizeTypingUpdatedPayload({
      scope: "channel",
      identity: "alice",
      is_typing: true,
      updated_at: "2026-12-26T12:00:00Z",
    }),
    null,
  );

  assert.equal(
    sanitizeTypingUpdatedPayload({
      scope: "direct",
      identity: "alice",
      is_typing: true,
      updated_at: "2026-12-26T12:00:00Z",
    }),
    null,
  );

  const sanitized = sanitizeTypingUpdatedPayload({
    scope: "direct",
    identity: "  bob  ",
    peer_identity: "  alice  ",
    is_typing: true,
    expires_at: "  2026-12-26T12:00:06Z  ",
    updated_at: "2026-12-26T12:00:00Z",
    display_name: "  Bob  ",
    has_avatar: false,
    avatar_etag: "should-be-dropped",
  });
  assert.deepEqual(sanitized, {
    scope: "direct",
    identity: "bob",
    peer_identity: "alice",
    is_typing: true,
    expires_at: "2026-12-26T12:00:06Z",
    updated_at: "2026-12-26T12:00:00Z",
    display_name: "Bob",
    has_avatar: false,
  });

  // Never advance public SSE cursor for typing_updated (channel OR direct), even with proxy-injected id:.
  assert.equal(
    shouldAdvancePublicEventID({ id: 99, type: "typing_updated" }, "99"),
    false,
  );
  assert.equal(
    shouldAdvancePublicEventID({ id: 0, type: "typing_updated" }, null),
    false,
  );
  assert.equal(
    shouldAdvancePublicEventID({ id: 42, type: "channel_updated" }, "42"),
    true,
  );

  // Verify MumboEventStreamClient keeps lastEventId intact across typing_updated frames.
  const created: FakeEventSource[] = [];
  const received: PublicEvent[] = [];
  const client = new MumboEventStreamClient({
    baseUrl: "https://mumbo.example.com",
    eventSourceFactory: (url, ctx) => {
      const es = new FakeEventSource(url, ctx);
      created.push(es);
      return es;
    },
  });
  client.subscribeTypingEvents((ev) => received.push(ev));
  client.start();
  const es = created[0];
  es.emitOpen();

  es.emitNamed(
    "channel_updated",
    JSON.stringify({
      id: 17,
      timestamp: "2026-12-26T12:00:00Z",
      type: "channel_updated",
      channel: {
        id: "lobby",
        parent_id: null,
        name: "Lobby",
        description: "",
        position: 0,
        max_users: 0,
        room_name: "mumbo-lobby",
        created_at: "2026-12-26T11:00:00Z",
      },
    }),
    "17",
  );
  assert.equal(client.getLastEventId(), "17");

  es.emitNamed(
    "typing_updated",
    JSON.stringify({
      id: 0,
      timestamp: "2026-12-26T12:00:01Z",
      type: "typing_updated",
      channel_id: "lobby",
      typing: {
        scope: "channel",
        identity: "bob",
        channel_id: "lobby",
        is_typing: true,
        updated_at: "2026-12-26T12:00:01Z",
        display_name: "Bob",
      },
    }),
    "999",
  );
  es.emitNamed(
    "typing_updated",
    JSON.stringify({
      id: 0,
      timestamp: "2026-12-26T12:00:02Z",
      type: "typing_updated",
      channel_id: "should-strip",
      room_name: "should-strip",
      typing: {
        scope: "direct",
        identity: "bob",
        peer_identity: "alice",
        is_typing: true,
        updated_at: "2026-12-26T12:00:02Z",
      },
    }),
  );

  assert.equal(client.getLastEventId(), "17");
  assert.equal(received.length, 2);
  assert.equal(received[0].id, 0);
  assert.equal(received[0].typing?.scope, "channel");
  assert.equal(received[1].id, 0);
  assert.equal(received[1].typing?.scope, "direct");
  assert.equal(received[1].channel_id, undefined);
  assert.equal(received[1].room_name, undefined);
  client.stop();
});
