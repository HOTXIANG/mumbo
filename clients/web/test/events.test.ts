import assert from "node:assert/strict";
import { test } from "node:test";

import {
  MumboEventStreamClient,
  buildEventsStreamUrl,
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
