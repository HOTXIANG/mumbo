import assert from "node:assert/strict";
import { test } from "node:test";

import {
  DEFAULT_RECONNECT_POLICY,
  MumboWebSessionController,
  buildMumboInviteUrl,
  computeReconnectDelayMs,
  parseInviteUrl,
  parseMumboInviteUrl,
} from "../src/session.ts";
import type {
  WebVoiceJoinParams,
  WebVoiceSessionSnapshot,
  WebVoiceTransport,
} from "../src/session.ts";

class FakeWebVoiceTransport implements WebVoiceTransport {
  connectCalls: WebVoiceJoinParams[] = [];
  disconnectCalls = 0;
  muteCalls: boolean[] = [];
  deafenCalls: boolean[] = [];
  failNextConnectWith: Error | null = null;

  private readonly listeners = new Set<(snapshot: WebVoiceSessionSnapshot) => void>();
  private snapshot: WebVoiceSessionSnapshot = {
    connection_state: { status: "disconnected" },
    channel_id: null,
    room_name: null,
    identity: null,
    display_name: null,
    is_muted: false,
    is_deafened: false,
    transmit_mode: "vad",
    is_ptt_pressed: false,
  };

  async connect(params: WebVoiceJoinParams): Promise<void> {
    this.connectCalls.push(params);
    this.snapshot = {
      ...this.snapshot,
      connection_state: { status: "connecting", room_name: params.room_name },
      channel_id: params.channel_id,
      room_name: params.room_name,
      identity: params.identity,
      display_name: params.display_name,
    };
    this.emit();

    if (this.failNextConnectWith) {
      const err = this.failNextConnectWith;
      this.failNextConnectWith = null;
      this.snapshot = {
        ...this.snapshot,
        connection_state: { status: "failed", message: err.message },
      };
      this.emit();
      throw err;
    }

    this.snapshot = {
      ...this.snapshot,
      connection_state: { status: "connected", room_name: params.room_name },
    };
    this.emit();
  }

  async disconnect(): Promise<void> {
    this.disconnectCalls += 1;
    this.snapshot = {
      ...this.snapshot,
      connection_state: { status: "disconnected" },
      channel_id: null,
      room_name: null,
    };
    this.emit();
  }

  async setMuted(muted: boolean): Promise<void> {
    this.muteCalls.push(muted);
    this.snapshot = { ...this.snapshot, is_muted: muted };
    this.emit();
  }

  async setDeafened(deafened: boolean): Promise<void> {
    this.deafenCalls.push(deafened);
    this.snapshot = {
      ...this.snapshot,
      is_deafened: deafened,
      is_muted: deafened ? true : this.snapshot.is_muted,
    };
    this.emit();
  }

  getSnapshot(): WebVoiceSessionSnapshot {
    return {
      ...this.snapshot,
      connection_state: { ...this.snapshot.connection_state },
    };
  }

  subscribe(listener: (snapshot: WebVoiceSessionSnapshot) => void): () => void {
    this.listeners.add(listener);
    return () => {
      this.listeners.delete(listener);
    };
  }

  emitExternalDisconnect(): void {
    this.snapshot = {
      ...this.snapshot,
      connection_state: { status: "disconnected" },
      channel_id: null,
      room_name: null,
    };
    this.emit();
  }

  emitSnapshot(snapshot: WebVoiceSessionSnapshot): void {
    this.snapshot = {
      ...snapshot,
      connection_state: { ...snapshot.connection_state },
    };
    this.emit();
  }

  private emit(): void {
    const snap = this.getSnapshot();
    for (const listener of this.listeners) {
      listener(snap);
    }
  }
}

const SAMPLE_JOIN: WebVoiceJoinParams = {
  url: "ws://127.0.0.1:7880",
  token: "super-secret-livekit-token-12345",
  channel_id: "gen",
  room_name: "mumbo-gen",
  identity: "alice",
  display_name: "Alice",
};

test("MumboWebSessionController manages connect, failure redaction, and disconnect lifecycle", async () => {
  const transport = new FakeWebVoiceTransport();
  const controller = new MumboWebSessionController(transport);
  const statuses: string[] = [];
  const emittedSnapshots: string[] = [];
  controller.subscribe((snap) => {
    statuses.push(snap.connection_state.status);
    emittedSnapshots.push(JSON.stringify(snap));
  });

  assert.equal(controller.getSnapshot().connection_state.status, "disconnected");

  const connected = await controller.connect(SAMPLE_JOIN);
  assert.deepEqual(connected.connection_state, { status: "connected", room_name: "mumbo-gen" });
  assert.equal(connected.channel_id, "gen");
  assert.equal(connected.identity, "alice");
  assert.ok(!JSON.stringify(connected).includes(SAMPLE_JOIN.token));

  const disconnected = await controller.disconnect();
  assert.deepEqual(disconnected.connection_state, { status: "disconnected" });
  assert.equal(disconnected.channel_id, null);
  assert.equal(disconnected.room_name, null);
  assert.equal(transport.disconnectCalls, 1);

  const jwtLike = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhbGljZSJ9.c2lnbmF0dXJl";
  transport.failNextConnectWith = new Error(
    `handshake rejected for raw ${SAMPLE_JOIN.token} and Bearer ${jwtLike}`,
  );
  await assert.rejects(
    () => controller.connect(SAMPLE_JOIN),
    (err: unknown) => {
      assert.ok(err instanceof Error);
      assert.ok(!err.message.includes(SAMPLE_JOIN.token));
      assert.ok(!err.message.includes(jwtLike));
      assert.ok(err.message.includes("[REDACTED]"));
      return true;
    },
  );

  for (const serialized of emittedSnapshots) {
    assert.ok(!serialized.includes(SAMPLE_JOIN.token));
    assert.ok(!serialized.includes(jwtLike));
  }

  const failed = controller.getSnapshot();
  assert.equal(failed.connection_state.status, "failed");
  if (failed.connection_state.status === "failed") {
    assert.ok(!failed.connection_state.message.includes(SAMPLE_JOIN.token));
    assert.ok(!failed.connection_state.message.includes(jwtLike));
  }
  assert.ok(statuses.includes("connecting"));
  assert.ok(statuses.includes("connected"));
  assert.ok(statuses.includes("failed"));
  assert.ok(statuses.includes("disconnected"));

  await controller.disconnect();
  assert.equal(controller.getSnapshot().connection_state.status, "disconnected");
  controller.dispose();
});

test("MumboWebSessionController enforces deafened => muted and preserves prior mute intent", async () => {
  const transport = new FakeWebVoiceTransport();
  const controller = new MumboWebSessionController(transport);

  // Unmuted -> deafen -> un-deafen restores unmuted state.
  let snap = await controller.setDeafened(true);
  assert.equal(snap.is_deafened, true);
  assert.equal(snap.is_muted, true);
  assert.equal(transport.getSnapshot().is_muted, true);

  snap = await controller.setDeafened(false);
  assert.equal(snap.is_deafened, false);
  assert.equal(snap.is_muted, false);
  assert.equal(transport.getSnapshot().is_muted, false);

  // Muted -> deafen -> un-deafen preserves muted state.
  await controller.setMuted(true);
  snap = await controller.setDeafened(true);
  assert.equal(snap.is_deafened, true);
  assert.equal(snap.is_muted, true);

  snap = await controller.setDeafened(false);
  assert.equal(snap.is_deafened, false);
  assert.equal(snap.is_muted, true);

  // Attempting to unmute while deafened keeps effective mute enforced.
  await controller.setDeafened(true);
  snap = await controller.setMuted(false);
  assert.equal(snap.is_deafened, true);
  assert.equal(snap.is_muted, true);
  assert.equal(transport.getSnapshot().is_muted, true);

  controller.dispose();
});

test("MumboWebSessionController gates mic state across VAD and PTT transitions", async () => {
  const transport = new FakeWebVoiceTransport();
  const controller = new MumboWebSessionController(transport);

  // Switching to PTT mutes immediately while released.
  let snap = await controller.setTransmitMode("ptt");
  assert.equal(snap.transmit_mode, "ptt");
  assert.equal(snap.is_ptt_pressed, false);
  assert.equal(snap.is_muted, true);

  // Holding PTT opens mic; releasing re-mutes.
  snap = await controller.setPttPressed(true);
  assert.equal(snap.is_ptt_pressed, true);
  assert.equal(snap.is_muted, false);

  snap = await controller.setPttPressed(false);
  assert.equal(snap.is_ptt_pressed, false);
  assert.equal(snap.is_muted, true);

  // Deafening overrides pressed PTT.
  await controller.setDeafened(true);
  snap = await controller.setPttPressed(true);
  assert.equal(snap.is_muted, true);

  // Un-deafening while PTT is still held opens mic.
  snap = await controller.setDeafened(false);
  assert.equal(snap.is_muted, false);

  // Pre-connect PTT gating is synced onto transport on connect.
  await controller.setPttPressed(false);
  await controller.connect(SAMPLE_JOIN);
  assert.equal(transport.getSnapshot().is_muted, true);

  // Switching back to VAD clears pressed flag and restores unmuted intent.
  await controller.setPttPressed(true);
  snap = await controller.setTransmitMode("vad");
  assert.equal(snap.transmit_mode, "vad");
  assert.equal(snap.is_ptt_pressed, false);
  assert.equal(snap.is_muted, false);

  // Self-muted users remain muted even when holding PTT.
  await controller.setMuted(true);
  await controller.setTransmitMode("ptt");
  snap = await controller.setPttPressed(true);
  assert.equal(snap.is_muted, true);

  controller.dispose();
});

test("MumboWebSessionController isolates stale connect, disconnect, and subscribe races", async () => {
  class ControlledTransport implements WebVoiceTransport {
    private readonly listeners = new Set<(snapshot: WebVoiceSessionSnapshot) => void>();
    private snapshot: WebVoiceSessionSnapshot = {
      connection_state: { status: "disconnected" },
      channel_id: null,
      room_name: null,
      identity: null,
      display_name: null,
      is_muted: false,
      is_deafened: false,
      transmit_mode: "vad",
      is_ptt_pressed: false,
    };
    connectHandler: (params: WebVoiceJoinParams) => Promise<void> = async () => {};
    disconnectHandler: () => Promise<void> = async () => {};
    deafenHandler: (deafened: boolean) => Promise<void> = async () => {};
    muteCalls: boolean[] = [];

    async connect(params: WebVoiceJoinParams): Promise<void> {
      await this.connectHandler(params);
    }

    async disconnect(): Promise<void> {
      await this.disconnectHandler();
    }

    async setMuted(muted: boolean): Promise<void> {
      this.muteCalls.push(muted);
      this.snapshot = { ...this.snapshot, is_muted: muted };
    }

    async setDeafened(deafened: boolean): Promise<void> {
      await this.deafenHandler(deafened);
      this.snapshot = { ...this.snapshot, is_deafened: deafened };
    }

    getSnapshot(): WebVoiceSessionSnapshot {
      return {
        ...this.snapshot,
        connection_state: { ...this.snapshot.connection_state },
      };
    }

    subscribe(listener: (snapshot: WebVoiceSessionSnapshot) => void): () => void {
      this.listeners.add(listener);
      return () => {
        this.listeners.delete(listener);
      };
    }

    emitRaw(snapshot: WebVoiceSessionSnapshot): void {
      this.snapshot = {
        ...snapshot,
        connection_state: { ...snapshot.connection_state },
      };
      for (const listener of this.listeners) {
        listener(this.getSnapshot());
      }
    }
  }

  const transport = new ControlledTransport();
  const controller = new MumboWebSessionController(transport);

  // 1) Stale disconnect() resolving after newer connect(room-b) must not clobber room-b.
  let resolveStaleDisconnect!: () => void;
  transport.disconnectHandler = () =>
    new Promise<void>((resolve) => {
      resolveStaleDisconnect = resolve;
    });
  const staleDisconnect = controller.disconnect();
  transport.connectHandler = async (params) => {
    transport.emitRaw({
      ...transport.getSnapshot(),
      connection_state: { status: "connected", room_name: params.room_name },
      channel_id: params.channel_id,
      room_name: params.room_name,
    });
  };
  await controller.connect({ ...SAMPLE_JOIN, channel_id: "b", room_name: "room-b" });
  assert.deepEqual(controller.getSnapshot().connection_state, {
    status: "connected",
    room_name: "room-b",
  });
  transport.emitRaw({
    ...transport.getSnapshot(),
    connection_state: { status: "disconnected" },
    channel_id: null,
    room_name: null,
  });
  resolveStaleDisconnect();
  await staleDisconnect;
  assert.deepEqual(controller.getSnapshot().connection_state, {
    status: "connected",
    room_name: "room-b",
  });
  assert.equal(controller.getSnapshot().room_name, "room-b");

  // 2) Stale subscribe `failed` and `connected` events for room-a must be ignored.
  transport.emitRaw({
    ...transport.getSnapshot(),
    connection_state: { status: "failed", message: "stale room-a failure" },
    channel_id: "a",
    room_name: "room-a",
  });
  transport.emitRaw({
    ...transport.getSnapshot(),
    connection_state: { status: "connected", room_name: "room-a" },
    channel_id: "a",
    room_name: "room-a",
  });
  assert.deepEqual(controller.getSnapshot().connection_state, {
    status: "connected",
    room_name: "room-b",
  });

  // 3) Stale connect(room-a) pending while room-b connects ignores untagged failed snapshot.
  let rejectStaleConnect!: (err: Error) => void;
  transport.connectHandler = (params) => {
    if (params.room_name === "room-a") {
      return new Promise<void>((_resolve, reject) => {
        rejectStaleConnect = reject;
      });
    }
    transport.emitRaw({
      ...transport.getSnapshot(),
      connection_state: { status: "connected", room_name: params.room_name },
      channel_id: params.channel_id,
      room_name: params.room_name,
    });
    return Promise.resolve();
  };
  const staleConnect = controller.connect({ ...SAMPLE_JOIN, channel_id: "a", room_name: "room-a" });
  await controller.connect({ ...SAMPLE_JOIN, channel_id: "b", room_name: "room-b" });
  transport.emitRaw({
    ...transport.getSnapshot(),
    connection_state: { status: "failed", message: "stale untagged error" },
    channel_id: null,
    room_name: null,
  });
  rejectStaleConnect(new Error("late room-a failure"));
  await assert.rejects(() => staleConnect, /late room-a failure/);
  assert.deepEqual(controller.getSnapshot().connection_state, {
    status: "connected",
    room_name: "room-b",
  });

  // 4) connect() recomputes effective mute after awaiting setDeafened().
  transport.deafenHandler = async () => {};
  await controller.setTransmitMode("vad");
  await controller.setMuted(false);
  await controller.setDeafened(true);
  let flippedOnce = false;
  transport.deafenHandler = async (deafened) => {
    if (deafened && !flippedOnce) {
      flippedOnce = true;
      await controller.setDeafened(false);
    }
  };
  transport.muteCalls = [];
  transport.connectHandler = async (params) => {
    transport.emitRaw({
      ...transport.getSnapshot(),
      is_deafened: false,
      is_muted: true,
      connection_state: { status: "connected", room_name: params.room_name },
      channel_id: params.channel_id,
      room_name: params.room_name,
    });
  };
  const connected = await controller.connect({ ...SAMPLE_JOIN, channel_id: "c", room_name: "room-c" });
  assert.deepEqual(connected.connection_state, { status: "connected", room_name: "room-c" });
  // Initial deafen/mute sync runs asynchronously after connected emission.
  for (let i = 0; i < 6; i += 1) {
    await Promise.resolve();
  }
  assert.equal(flippedOnce, true);
  assert.equal(controller.getSnapshot().is_deafened, false);
  assert.equal(controller.getSnapshot().is_muted, false);
  assert.equal(transport.getSnapshot().is_muted, false);

  controller.dispose();
});

test("MumboWebSessionController redacts extended secret keys and edge-case JWT formats", async () => {
  const transport = new FakeWebVoiceTransport();
  const controller = new MumboWebSessionController(transport);
  const emitted: string[] = [];
  controller.subscribe((snap) => emitted.push(JSON.stringify(snap)));

  const emptySigJwt = "eyJhbGci.eyJzdWI.";
  const trailingDashJwt = "eyJhbGci.eyJzdWI.abc-";
  transport.failNextConnectWith = new Error(
    `err access_token=acc999 api_secret=sec999 client_secret=cs999 secret=s999 jwt=${emptySigJwt} other=${trailingDashJwt}`,
  );
  await assert.rejects(
    () => controller.connect(SAMPLE_JOIN),
    (err: unknown) => {
      assert.ok(err instanceof Error);
      for (const leaked of ["acc999", "sec999", "cs999", "s999", emptySigJwt, trailingDashJwt]) {
        assert.ok(!err.message.includes(leaked), `unexpected leak of ${leaked} in: ${err.message}`);
      }
      return true;
    },
  );

  // Also check async subscribe snapshot redaction without an in-flight connect().
  transport.emitSnapshot({
    ...transport.getSnapshot(),
    connection_state: {
      status: "failed",
      message: "api_secret=mysecret123 access_token=acc123 password=pw123 api_key=ak123",
    },
  });

  const combined = emitted.join("\n");
  for (const leaked of [
    "acc999",
    "sec999",
    "cs999",
    "s999",
    emptySigJwt,
    trailingDashJwt,
    "mysecret123",
    "acc123",
    "pw123",
    "ak123",
  ]) {
    assert.ok(!combined.includes(leaked), `unexpected leak of ${leaked} in subscribe snapshots`);
  }
  controller.dispose();
});

test("MumboWebSessionController syncs external disconnect from transport subscribe", async () => {
  const transport = new FakeWebVoiceTransport();
  const controller = new MumboWebSessionController(transport);
  await controller.connect(SAMPLE_JOIN);
  assert.equal(controller.getSnapshot().connection_state.status, "connected");

  transport.emitExternalDisconnect();
  const snap = controller.getSnapshot();
  assert.deepEqual(snap.connection_state, { status: "disconnected" });
  assert.equal(snap.channel_id, null);
  assert.equal(snap.room_name, null);
  controller.dispose();
});

test("computeReconnectDelayMs enforces exponential growth, cap, jitter bounds, and maxAttempts", () => {
  assert.equal(DEFAULT_RECONNECT_POLICY.initialDelayMs, 500);
  assert.equal(DEFAULT_RECONNECT_POLICY.maxDelayMs, 30_000);
  assert.equal(DEFAULT_RECONNECT_POLICY.multiplier, 2);
  assert.equal(DEFAULT_RECONNECT_POLICY.jitterRatio, 0.2);
  assert.equal(DEFAULT_RECONNECT_POLICY.maxAttempts, 10);

  // Neutral jitter (sample = 0.5) yields exact exponential delays up to maxDelayMs.
  assert.equal(computeReconnectDelayMs(0, DEFAULT_RECONNECT_POLICY, () => 0.5), 500);
  assert.equal(computeReconnectDelayMs(1, DEFAULT_RECONNECT_POLICY, () => 0.5), 1000);
  assert.equal(computeReconnectDelayMs(2, DEFAULT_RECONNECT_POLICY, () => 0.5), 2000);
  assert.equal(computeReconnectDelayMs(6, DEFAULT_RECONNECT_POLICY, () => 0.5), 30_000);
  assert.equal(computeReconnectDelayMs(9, DEFAULT_RECONNECT_POLICY, () => 0.5), 30_000);

  // Jitter bounds.
  assert.equal(computeReconnectDelayMs(0, DEFAULT_RECONNECT_POLICY, () => 0), 400);
  assert.equal(computeReconnectDelayMs(0, DEFAULT_RECONNECT_POLICY, () => 1), 600);
  assert.equal(computeReconnectDelayMs(6, DEFAULT_RECONNECT_POLICY, () => 0), 24_000);
  assert.equal(computeReconnectDelayMs(6, DEFAULT_RECONNECT_POLICY, () => 1), 30_000);

  // Zero jitter ratio skips jitter completely.
  assert.equal(
    computeReconnectDelayMs(2, { ...DEFAULT_RECONNECT_POLICY, jitterRatio: 0 }, () => 1),
    2000,
  );

  // Cutoff once attempt >= maxAttempts.
  assert.equal(computeReconnectDelayMs(10, DEFAULT_RECONNECT_POLICY, () => 0.5), null);
  assert.equal(computeReconnectDelayMs(42, DEFAULT_RECONNECT_POLICY, () => 0.5), null);

  // Input validation.
  assert.throws(() => computeReconnectDelayMs(-1), RangeError);
  assert.throws(() => computeReconnectDelayMs(1.5), RangeError);
  assert.throws(() => computeReconnectDelayMs(0, { maxDelayMs: 100 }), RangeError);
  assert.throws(() => computeReconnectDelayMs(0, { jitterRatio: 1.5 }), RangeError);
  assert.throws(() => computeReconnectDelayMs(0, { multiplier: 0.5 }), RangeError);
  assert.throws(() => computeReconnectDelayMs(0, DEFAULT_RECONNECT_POLICY, () => Number.NaN), RangeError);
});

test("parseMumboInviteUrl and buildMumboInviteUrl roundtrip and reject unsafe links", () => {
  const built = buildMumboInviteUrl("https://app.mumbo.example/join", {
    server: "https://voice.mumbo.example///",
    channel: " general ",
    name: " General Voice ",
  });
  const parsed = parseMumboInviteUrl(built);
  assert.deepEqual(parsed, {
    server: "https://voice.mumbo.example",
    channel: "general",
    name: "General Voice",
  });

  // Trailing slash normalization with base path prefix and omitted optional name.
  const withoutName = buildMumboInviteUrl("http://127.0.0.1:8080/", {
    server: "http://127.0.0.1:9000/mumbo/",
    channel: "lobby",
  });
  assert.deepEqual(parseMumboInviteUrl(withoutName), {
    server: "http://127.0.0.1:9000/mumbo",
    channel: "lobby",
  });

  // Reject unsafe schemes, credentials, missing fields, and token parameters.
  const rejected = [
    "",
    "not-a-url",
    "javascript:alert(1)",
    "https://app.mumbo.example/?server=javascript:alert(1)&channel=gen",
    "https://app.mumbo.example/?server=ws://127.0.0.1:7880&channel=gen",
    "https://app.mumbo.example/?server=wss://voice.example.com&channel=gen",
    "https://user:pass@app.mumbo.example/?server=https://voice.example.com&channel=gen",
    "https://@app.mumbo.example/?server=https://voice.example.com&channel=gen",
    "https://app.mumbo.example/?server=https://user:pass@voice.example.com&channel=gen",
    "https://app.mumbo.example/?server=https://@voice.example.com&channel=gen",
    "https://app.mumbo.example/?server=https://voice.example.com&channel=gen&token=jwt123",
    "https://app.mumbo.example/?server=https://voice.example.com&channel=gen&TOKEN=jwt123",
    "https://app.mumbo.example/?server=https://voice.example.com&channel=gen#token=jwt123",
    "https://app.mumbo.example/?server=https://voice.example.com&channel=gen#/join?token=jwt123",
    "https://app.mumbo.example/?server=https://voice.example.com&channel=gen#/join?foo=1&TOKEN=jwt123",
    "https://app.mumbo.example/?server=https://voice.example.com&channel=gen#/join;token=jwt123",
    "https://app.mumbo.example/?server=https://voice.example.com&channel=gen#/join?a=1;api_secret=xyz",
    "https://app.mumbo.example/?server=https://voice.example.com&channel=gen#/join?%74oken=jwt123",
    "https://app.mumbo.example/?server=https://voice.example.com&channel=gen&foo=1;token=jwt123",
    "https://app.mumbo.example/?server=https://voice.example.com?token=jwt123&channel=gen",
    "https://app.mumbo.example/?server=https://voice.example.com",
    "https://app.mumbo.example/?channel=gen",
    "https://app.mumbo.example/?server=https://voice.example.com&channel=%20%20",
    "https://app.mumbo.example/?server=https://a.example&server=https://b.example&channel=gen",
  ];
  for (const url of rejected) {
    assert.equal(parseMumboInviteUrl(url), null, `expected rejection for: ${url}`);
  }

  // Builder rejects unsafe inputs.
  assert.throws(() =>
    buildMumboInviteUrl("javascript:alert(1)", { server: "https://voice.example.com", channel: "gen" }),
  );
  assert.throws(() =>
    buildMumboInviteUrl("https://app.mumbo.example/?token=abc", {
      server: "https://voice.example.com",
      channel: "gen",
    }),
  );
  assert.throws(
    () =>
      buildMumboInviteUrl("https://app.mumbo.example/#/join?token=supersecretjwt", {
        server: "https://voice.example.com",
        channel: "gen",
      }),
    (err: unknown) => {
      assert.ok(err instanceof Error);
      assert.ok(!err.message.includes("supersecretjwt"));
      return true;
    },
  );
  // Benign hash-router paths without forbidden params remain allowed.
  const benignHash = buildMumboInviteUrl("https://app.mumbo.example/#/join?view=compact", {
    server: "https://voice.example.com",
    channel: "gen",
  });
  assert.deepEqual(parseMumboInviteUrl(benignHash), {
    server: "https://voice.example.com",
    channel: "gen",
  });
  assert.throws(() =>
    buildMumboInviteUrl("https://app.mumbo.example/", {
      server: "https://user:pass@voice.example.com",
      channel: "gen",
    }),
  );
  assert.throws(() =>
    buildMumboInviteUrl("https://app.mumbo.example/", {
      server: "https://voice.example.com",
      channel: "   ",
    }),
  );
});

test("parseInviteUrl passes dual-track golden deep link vectors and secret rejections", () => {
  assert.equal(parseInviteUrl, parseMumboInviteUrl);

  const validVectors: Array<{
    input: string;
    expected: { server: string; channel: string; invite?: string; name?: string };
  }> = [
    {
      input:
        "mumbo://join?server=https%3A%2F%2Fvoice.mumbo.example%3A443%2F&channel=team&invite=inv-123",
      expected: { server: "https://voice.mumbo.example", channel: "team", invite: "inv-123" },
    },
    {
      input:
        "mumbo://join?server=https://Mumbo.Example.com:8443/proxy/&channel_id=ops&invite=alpha9",
      expected: {
        server: "https://mumbo.example.com:8443/proxy",
        channel: "ops",
        invite: "alpha9",
      },
    },
    {
      input: "https://voice.mumbo.example/join?channel=general&invite=code-42",
      expected: { server: "https://voice.mumbo.example", channel: "general", invite: "code-42" },
    },
    {
      input: "https://Mumbo.Example.com:443/join/?channel_id=lobby&display_name=Alice",
      expected: { server: "https://mumbo.example.com", channel: "lobby", name: "Alice" },
    },
    {
      input: "https://voice.mumbo.example:8443/team/join?channel=raid&invite=r7",
      expected: { server: "https://voice.mumbo.example:8443/team", channel: "raid", invite: "r7" },
    },
    {
      input: "http://127.0.0.1:8080/join?channel=root",
      expected: { server: "http://127.0.0.1:8080", channel: "root" },
    },
    {
      input: "https://voice.mumbo.example/join?channel=primary&channel_id=legacy",
      expected: { server: "https://voice.mumbo.example", channel: "primary" },
    },
  ];

  for (const vector of validVectors) {
    assert.deepEqual(
      parseInviteUrl(vector.input),
      vector.expected,
      `vector mismatch for ${vector.input}`,
    );
  }

  const sentinelSecret = "super-secret-value-9f8e7d6c";
  const sentinelJwt = "eyJhbGciOiJIUzI1NiJ9.secret-payload-body.signature-xyz";
  const rejectedVectors = [
    `mumbo://join?server=https://voice.mumbo.example&channel=team&password=${sentinelSecret}`,
    `mumbo://join?server=https://voice.mumbo.example&channel=team&token=${sentinelJwt}`,
    `mumbo://join?server=https://voice.mumbo.example&channel=team&jwt=${sentinelJwt}`,
    `mumbo://join?server=https://voice.mumbo.example&channel=team&secret=${sentinelSecret}`,
    `https://voice.mumbo.example/join?channel=team&password=${sentinelSecret}`,
    `https://voice.mumbo.example/join?channel=team&token=${sentinelJwt}`,
    `https://voice.mumbo.example/join?channel=team#jwt=${sentinelJwt}`,
    `https://voice.mumbo.example/join?channel=team#/join?%73ecret=${sentinelSecret}`,
    `https://voice.mumbo.example/join?channel=team&refresh_token=${sentinelSecret}`,
    `https://voice.mumbo.example/join?channel=team&api_secret=${sentinelSecret}`,
    `https://voice.mumbo.example/join?channel=team&id_token=${sentinelJwt}`,
    `https://voice.mumbo.example/join?channel=team&client_secret=${sentinelSecret}`,
    `mumbo://user:${sentinelSecret}@voice.mumbo.example/join?channel=team`,
    `https://user:${sentinelSecret}@voice.mumbo.example/join?channel=team`,
    "https://@voice.mumbo.example/join?channel=team",
    `mumbo://join?server=https://user:${sentinelSecret}@voice.mumbo.example&channel=team`,
    "mumbo://join",
    "https://voice.mumbo.example/other?channel=team",
  ];

  for (const raw of rejectedVectors) {
    assert.equal(parseInviteUrl(raw), null, `expected rejection for ${raw}`);
  }
});

test("MumboWebSessionController emits connected before mic publish resolves and surfaces redacted async errors safely", async () => {
  let resolveMic!: () => void;
  let rejectMic!: (err: Error) => void;
  let micAttempt = 0;
  const mediaErrors: string[] = [];

  class AsyncMicTransport implements WebVoiceTransport {
    private snap: WebVoiceSessionSnapshot = {
      connection_state: { status: "disconnected" },
      channel_id: null,
      room_name: null,
      identity: null,
      display_name: null,
      is_muted: true,
      is_deafened: false,
      transmit_mode: "vad",
      is_ptt_pressed: false,
    };

    async connect(params: WebVoiceJoinParams): Promise<void> {
      this.snap = {
        ...this.snap,
        connection_state: { status: "connected", room_name: params.room_name },
        channel_id: params.channel_id,
        room_name: params.room_name,
        identity: params.identity,
        display_name: params.display_name,
        is_muted: true,
      };
    }

    async disconnect(): Promise<void> {
      this.snap = {
        ...this.snap,
        connection_state: { status: "disconnected" },
        channel_id: null,
        room_name: null,
      };
    }

    async setMuted(muted: boolean): Promise<void> {
      micAttempt += 1;
      if (micAttempt === 1) {
        return new Promise<void>((resolve, reject) => {
          resolveMic = resolve;
          rejectMic = reject;
        });
      }
      this.snap = { ...this.snap, is_muted: muted };
    }

    async setDeafened(deafened: boolean): Promise<void> {
      this.snap = { ...this.snap, is_deafened: deafened };
    }

    getSnapshot(): WebVoiceSessionSnapshot {
      return { ...this.snap, connection_state: { ...this.snap.connection_state } };
    }
  }

  const transport = new AsyncMicTransport();
  const controller = new MumboWebSessionController(transport, {
    onMediaPublishError: (msg) => mediaErrors.push(msg),
  });

  // 1) connect() resolves to connected immediately while setMuted(false) is still pending.
  const snap = await controller.connect(SAMPLE_JOIN);
  assert.deepEqual(snap.connection_state, { status: "connected", room_name: "mumbo-gen" });
  assert.equal(micAttempt, 1);

  // Rejecting mic publish surfaces a redacted error and keeps room connected (muted = true).
  rejectMic(new Error(`NotAllowedError: denied for ${SAMPLE_JOIN.token}`));
  for (let i = 0; i < 6; i += 1) {
    await Promise.resolve();
  }
  assert.deepEqual(controller.getSnapshot().connection_state, {
    status: "connected",
    room_name: "mumbo-gen",
  });
  assert.equal(controller.getSnapshot().is_muted, true);
  assert.equal(mediaErrors.length, 1);
  assert.ok(!mediaErrors[0].includes(SAMPLE_JOIN.token));
  assert.ok(mediaErrors[0].includes("[REDACTED]"));

  // 2) Stale async mic error after disconnect must not trigger callback or overwrite state.
  micAttempt = 0;
  await controller.connect(SAMPLE_JOIN);
  await controller.disconnect();
  rejectMic(new Error("stale mic error"));
  for (let i = 0; i < 6; i += 1) {
    await Promise.resolve();
  }
  assert.equal(mediaErrors.length, 1);
  assert.deepEqual(controller.getSnapshot().connection_state, { status: "disconnected" });

  // Clean reference check for resolveMic.
  resolveMic?.();
  controller.dispose();
});
