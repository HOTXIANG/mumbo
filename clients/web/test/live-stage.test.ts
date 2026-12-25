import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

import {
  DualRoomServerLoopbackEngine,
  LiveKitWebVoiceTransport,
  MumboAPIClient,
  MumboEventStreamClient,
  PUBLIC_EVENT_TYPES,
  aggregateVideoQoSReports,
  buildScreenShareCaptureOptions,
  sanitizeLiveStream,
} from "../src/index.ts";
import type {
  Channel,
  ChannelLiveResponse,
  CreateWhipIngressResponse,
  EventSourceFactoryContext,
  EventSourceLike,
  EventSourceListener,
  LiveKitEventHandler,
  LiveKitParticipantLike,
  LiveKitRemoteAudioTrackLike,
  LiveKitRemoteVideoTrackLike,
  LiveKitRoomConnectOptions,
  LiveKitRoomFactory,
  LiveKitRoomLike,
  LiveKitTrackPublicationLike,
  LiveStream,
  PublicEvent,
  RTCStatsReportLike,
  WebAudioContextLike,
  WebAudioGainNodeLike,
} from "../src/index.ts";
import { MumboWebClientController } from "../src/app/client-controller.ts";
import {
  INITIAL_WEB_APP_STATE,
  applyLiveStreamEvent,
  applyPublicEvent,
  formatLiveStreamError,
  getActiveLiveStreams,
  wipeEphemeralWhipSession,
} from "../src/app/state.ts";
import type { StorageLike } from "../src/app/state.ts";

class FakeGainNode implements WebAudioGainNodeLike {
  gain = { value: 1 };
  disconnected = false;
  connect(dest: unknown): unknown {
    return dest;
  }
  disconnect(): void {
    this.disconnected = true;
  }
}

class FakeAudioContext implements WebAudioContextLike {
  gains: FakeGainNode[] = [];
  createGain(): WebAudioGainNodeLike {
    const g = new FakeGainNode();
    this.gains.push(g);
    return g;
  }
}

class FakeRemoteAudioTrack implements LiveKitRemoteAudioTrackLike {
  readonly sid: string;
  readonly kind = "audio";
  source?: string;
  volume = 1;
  plugins: unknown[] = [];

  constructor(sid: string, source?: string) {
    this.sid = sid;
    this.source = source;
  }
  setWebAudioPlugins(plugins: unknown[]): void {
    this.plugins = plugins;
  }
  setVolume(volume: number): void {
    this.volume = volume;
  }
}

class FakeRemoteVideoTrack implements LiveKitRemoteVideoTrackLike {
  readonly sid: string;
  readonly kind = "video";
  source?: string;
  attachedTo: unknown[] = [];
  statsReport?: RTCStatsReportLike;

  constructor(sid: string, source = "screen_share", statsReport?: RTCStatsReportLike) {
    this.sid = sid;
    this.source = source;
    this.statsReport = statsReport;
  }
  attach(el?: HTMLMediaElement): HTMLMediaElement {
    this.attachedTo.push(el);
    return el as HTMLMediaElement;
  }
  detach(el?: HTMLMediaElement): HTMLMediaElement[] {
    this.attachedTo = el ? this.attachedTo.filter((x) => x !== el) : [];
    return [];
  }
  async getRTCStatsReport(): Promise<RTCStatsReportLike | undefined> {
    return this.statsReport;
  }
}

class FakePublication implements LiveKitTrackPublicationLike {
  trackSid: string;
  kind: string;
  source?: string;
  isSubscribed = false;
  track?: FakeRemoteAudioTrack | FakeRemoteVideoTrack;
  subscribeCalls: boolean[] = [];

  constructor(
    trackSid: string,
    kind: string,
    source?: string,
    track?: FakeRemoteAudioTrack | FakeRemoteVideoTrack,
  ) {
    this.trackSid = trackSid;
    this.kind = kind;
    this.source = source;
    this.track = track;
  }
  setSubscribed(subscribed: boolean): void {
    this.isSubscribed = subscribed;
    this.subscribeCalls.push(subscribed);
  }
}

class FakeLiveRoom implements LiveKitRoomLike {
  isRecording = false;
  lastConnectOptions: LiveKitRoomConnectOptions | undefined;
  screenShareCalls: Array<{ enabled: boolean; options?: Record<string, unknown>; publishOptions?: Record<string, unknown> }> = [];
  remoteParticipants = new Map<string, LiveKitParticipantLike>();
  localParticipant = {
    identity: "alice",
    setMicrophoneEnabled: async () => undefined,
    setScreenShareEnabled: async (
      enabled: boolean,
      options?: Record<string, unknown>,
      publishOptions?: Record<string, unknown>,
    ) => {
      this.screenShareCalls.push({ enabled, options, publishOptions });
    },
  };
  private readonly handlers = new Map<string, Set<LiveKitEventHandler>>();

  async connect(_url: string, _token: string, options?: LiveKitRoomConnectOptions): Promise<void> {
    this.lastConnectOptions = options;
  }
  async disconnect(): Promise<void> {}
  on(event: string, handler: LiveKitEventHandler): unknown {
    const set = this.handlers.get(event) ?? new Set<LiveKitEventHandler>();
    set.add(handler);
    this.handlers.set(event, set);
    return this;
  }
  off(event: string, handler: LiveKitEventHandler): unknown {
    this.handlers.get(event)?.delete(handler);
    return this;
  }
  emit(event: string, ...args: unknown[]): void {
    const set = this.handlers.get(event);
    if (!set) return;
    for (const h of set) h(...args);
  }
}

function makeRoomEnv() {
  let lastRoom: FakeLiveRoom | null = null;
  const audioCtx = new FakeAudioContext();
  const factory: LiveKitRoomFactory = {
    createRoom: () => {
      lastRoom = new FakeLiveRoom();
      return lastRoom;
    },
  };
  const transport = new LiveKitWebVoiceTransport({
    roomFactory: factory,
    audioContextFactory: () => audioCtx,
  });
  return { factory, transport, audioCtx, getRoom: () => lastRoom! };
}

class MemoryStorage implements StorageLike {
  data = new Map<string, string>();
  getItem(key: string): string | null {
    return this.data.get(key) ?? null;
  }
  setItem(key: string, value: string): void {
    this.data.set(key, value);
  }
  removeItem(key: string): void {
    this.data.delete(key);
  }
  dump(): string {
    return JSON.stringify(Array.from(this.data.entries()));
  }
}

class FakeEventSource implements EventSourceLike {
  readonly url: string;
  readonly context: EventSourceFactoryContext;
  onopen: ((event: unknown) => void) | null = null;
  onerror: ((event: unknown) => void) | null = null;
  onmessage: EventSourceListener | null = null;
  private readonly listeners = new Map<string, Set<EventSourceListener>>();

  constructor(url: string, context: EventSourceFactoryContext) {
    this.url = url;
    this.context = context;
  }
  addEventListener(type: string, listener: EventSourceListener): void {
    const set = this.listeners.get(type) ?? new Set<EventSourceListener>();
    set.add(listener);
    this.listeners.set(type, set);
  }
  close(): void {}
  emitNamed(type: string, data: string, lastEventId?: string): void {
    for (const fn of this.listeners.get(type) ?? []) {
      fn({ type, data, lastEventId });
    }
  }
}

function makeStream(overrides: Partial<LiveStream> & { stream_id: string }): LiveStream {
  return {
    channel_id: "studio-a",
    room_name: "mumbo-studio-a",
    source: "screen_share",
    participant_identity: "bob",
    title: "Bob · Ableton Live",
    preset: "1080p60",
    status: "live",
    track_sid: `TR_${overrides.stream_id}`,
    has_audio: true,
    has_video: true,
    ...overrides,
  };
}

function makeChannel(overrides: Partial<Channel> & { id: string }): Channel {
  return {
    parent_id: null,
    name: overrides.id,
    description: "",
    position: 0,
    max_users: 0,
    room_name: `mumbo-${overrides.id}`,
    created_at: "2026-12-25T00:00:00Z",
    ...overrides,
  };
}

test("sanitizeLiveStream and SSE client strictly drop unexpected stream_key / whip_url", () => {
  assert.ok(PUBLIC_EVENT_TYPES.includes("live_stream_started"));
  assert.ok(PUBLIC_EVENT_TYPES.includes("live_stream_updated"));
  assert.ok(PUBLIC_EVENT_TYPES.includes("live_stream_ended"));

  const sanitized = sanitizeLiveStream({
    stream_id: "whip-1",
    channel_id: "studio-a",
    room_name: "mumbo-studio-a",
    source: "whip",
    ingress_id: "IN_1",
    participant_identity: "whip-alice",
    status: "live",
    has_audio: true,
    has_video: true,
    stream_key: "SECRET_SHOULD_BE_DROPPED",
    whip_url: "https://whip.demo.local/secret",
    password: "pw",
  });
  assert.ok(sanitized);
  assert.equal("stream_key" in sanitized, false);
  assert.equal("whip_url" in sanitized, false);
  assert.equal("password" in sanitized, false);

  const received: PublicEvent[] = [];
  let es!: FakeEventSource;
  const client = new MumboEventStreamClient({
    baseUrl: "https://mumbo.demo.local",
    types: ["live_stream_started", "live_stream_updated", "live_stream_ended"],
    eventSourceFactory: (url, ctx) => {
      es = new FakeEventSource(url, ctx);
      return es;
    },
    onEvent: (ev) => received.push(ev),
  });
  client.start();
  es.emitNamed(
    "live_stream_started",
    JSON.stringify({
      id: 42,
      timestamp: "2026-12-25T10:00:00Z",
      type: "live_stream_started",
      channel_id: "studio-a",
      live_stream: {
        stream_id: "s1",
        channel_id: "studio-a",
        room_name: "mumbo-studio-a",
        source: "whip",
        participant_identity: "whip-1",
        status: "live",
        has_audio: true,
        has_video: true,
        stream_key: "LEAKED_KEY",
        whip_url: "https://whip.demo.local/w/1",
      },
    }),
    "42",
  );
  assert.equal(received.length, 1);
  assert.equal(received[0].type, "live_stream_started");
  assert.equal("stream_key" in (received[0].live_stream ?? {}), false);
  assert.equal("whip_url" in (received[0].live_stream ?? {}), false);
});

test("MumboAPIClient live stream endpoints enforce no-store, Bearer JWT, and secret redaction", async () => {
  const requests: Array<{ url: string; method: string; auth: string | null; cache?: RequestCache; body?: string }> = [];
  const fetchImpl: typeof fetch = async (input, init) => {
    const headers = new Headers(init?.headers);
    requests.push({
      url: String(input),
      method: init?.method ?? "GET",
      auth: headers.get("authorization"),
      cache: init?.cache,
      body: typeof init?.body === "string" ? init.body : undefined,
    });
    if (init?.method === "GET") {
      const payload: ChannelLiveResponse = {
        channel_id: "studio-a",
        room_name: "mumbo-studio-a",
        e2ee_enabled: false,
        whip_available: true,
        max_concurrent_streams: 2,
        active_count: 1,
        streams: [
          {
            ...makeStream({ stream_id: "s1" }),
            // Simulate unexpected secret field from compromised proxy.
            ...({ stream_key: "STRIP_ME", whip_url: "https://strip.me" } as object),
          },
        ],
      };
      return new Response(JSON.stringify(payload), { status: 200 });
    }
    if (init?.method === "POST") {
      const payload: CreateWhipIngressResponse = {
        ingress_id: "IN_demo_1",
        channel_id: "studio-a",
        room_name: "mumbo-studio-a",
        participant_identity: "whip-alice",
        owner_identity: "alice",
        title: "OBS Set",
        preset: "bypass",
        enable_transcoding: false,
        whip_url: "https://whip.demo.local/w",
        stream_key: "one-time-demo-key",
        has_stream_key: true,
        status: "pending",
        created_at: "2026-12-25T10:00:00Z",
        idle_expires_at: "2026-12-25T10:15:00Z",
      };
      return new Response(JSON.stringify(payload), { status: 201 });
    }
    return new Response(
      JSON.stringify({ ingress_id: "IN_demo_1", channel_id: "studio-a", room_name: "mumbo-studio-a", deleted: true }),
      { status: 200 },
    );
  };

  const api = new MumboAPIClient("https://mumbo.demo.local", fetchImpl);
  const list = await api.listChannelLiveStreams("studio-a", "jwt-abc");
  assert.equal(list.max_concurrent_streams, 2);
  assert.equal(list.streams.length, 1);
  assert.equal("stream_key" in list.streams[0], false);
  assert.equal("whip_url" in list.streams[0], false);
  assert.equal(requests[0].cache, "no-store");
  assert.equal(requests[0].auth, "Bearer jwt-abc");

  const created = await api.createWhipIngress("studio-a", "jwt-abc", { title: "OBS Set", preset: "bypass" });
  assert.equal(created.ingress_id, "IN_demo_1");
  assert.equal(created.stream_key, "one-time-demo-key");
  assert.equal(requests[1].cache, "no-store");
  assert.equal(requests[1].method, "POST");
  assert.equal(JSON.parse(requests[1].body ?? "{}").preset, "bypass");

  const deleted = await api.deleteWhipIngress("studio-a", "jwt-abc", "IN_demo_1");
  assert.equal(deleted.deleted, true);
  assert.equal(requests[2].method, "DELETE");
  assert.equal(requests[2].url, "https://mumbo.demo.local/api/v1/channels/studio-a/live/whip/IN_demo_1");
});

test("applyLiveStreamEvent and applyPublicEvent manage started, updated, ended, and channel_deleted", () => {
  const s1 = makeStream({ stream_id: "s1", status: "buffering" });
  const s2 = makeStream({ stream_id: "s2", source: "whip", status: "live", participant_identity: "whip-bob" });

  let map = applyLiveStreamEvent({}, { id: 1, timestamp: "", type: "live_stream_started", live_stream: s1 });
  map = applyLiveStreamEvent(map, { id: 2, timestamp: "", type: "live_stream_started", live_stream: s2 });
  assert.equal(getActiveLiveStreams(map["studio-a"]).length, 2);

  map = applyLiveStreamEvent(map, {
    id: 3,
    timestamp: "",
    type: "live_stream_updated",
    live_stream: { ...s1, status: "live" },
  });
  assert.equal(map["studio-a"].find((s) => s.stream_id === "s1")?.status, "live");

  map = applyLiveStreamEvent(map, {
    id: 4,
    timestamp: "",
    type: "live_stream_ended",
    live_stream: s1,
  });
  assert.equal(map["studio-a"].length, 1);
  assert.equal(map["studio-a"][0].stream_id, "s2");

  const res = applyPublicEvent(
    [makeChannel({ id: "studio-a" })],
    [],
    { id: 5, timestamp: "", type: "channel_deleted", channel_id: "studio-a" },
    map,
  );
  assert.equal(res.liveStreamsByChannel?.["studio-a"], undefined);
});

test("LiveKitWebVoiceTransport uses autoSubscribe:false, on-demand video, independent stream audio, and screen share presets", async () => {
  const { transport, audioCtx, getRoom } = makeRoomEnv();
  await transport.connect({
    url: "wss://lk.demo.local",
    token: "tok",
    channel_id: "studio-a",
    room_name: "mumbo-studio-a",
    identity: "alice",
    display_name: "Alice",
  });

  const room = getRoom();
  assert.equal(room.lastConnectOptions?.autoSubscribe, false);

  // Voice mic audio auto-subscribes selectively.
  const micPub = new FakePublication("TR_mic_bob", "audio", "microphone", new FakeRemoteAudioTrack("TR_mic_bob", "microphone"));
  room.emit("trackPublished", micPub, { identity: "bob" });
  assert.deepEqual(micPub.subscribeCalls, [true]);

  // Remote screen_share video stays unsubscribed by default (on-demand).
  const videoTrack = new FakeRemoteVideoTrack("TR_vid_bob", "screen_share", {
    values: () =>
      [
        { type: "codec", id: "c1", mimeType: "video/H264" },
        {
          type: "inbound-rtp",
          kind: "video",
          codecId: "c1",
          frameWidth: 1920,
          frameHeight: 1080,
          framesPerSecond: 60,
          bitrateKbps: 4200,
          packetsLost: 2,
          packetsReceived: 498,
          jitter: 0.0023,
          rid: "h",
        },
        { type: "candidate-pair", nominated: true, currentRoundTripTime: 0.014, state: "succeeded" },
      ].values(),
  });
  const videoPub = new FakePublication("TR_vid_bob", "video", "screen_share", videoTrack);
  const streamAudioTrack = new FakeRemoteAudioTrack("TR_sa_bob", "screen_share_audio");
  const streamAudioPub = new FakePublication("TR_sa_bob", "audio", "screen_share_audio", streamAudioTrack);

  room.emit("trackPublished", videoPub, { identity: "bob" });
  room.emit("trackPublished", streamAudioPub, { identity: "bob" });
  assert.deepEqual(videoPub.subscribeCalls, []);
  assert.deepEqual(streamAudioPub.subscribeCalls, []);

  // Unexpected video trackSubscribed while not watching immediately unsubscribes.
  room.emit("trackSubscribed", videoTrack, videoPub, { identity: "bob" });
  assert.deepEqual(videoPub.subscribeCalls, [false]);

  // Explicitly clicking Watch subscribes both video and companion stream audio.
  await transport.setVideoTrackSubscribed("TR_vid_bob", true);
  assert.equal(videoPub.isSubscribed, true);
  assert.equal(streamAudioPub.isSubscribed, true);

  // Deliver tracks and verify stream audio is independent of mic voice mixer.
  room.emit("trackSubscribed", micPub.track, micPub, { identity: "bob" });
  room.emit("trackSubscribed", videoTrack, videoPub, { identity: "bob" });
  room.emit("trackSubscribed", streamAudioTrack, streamAudioPub, { identity: "bob" });

  transport.setParticipantAudioMix("bob", { gain: 0.2, muted: true });
  transport.setStreamAudioMix("TR_sa_bob", { volume: 1.5, muted: false });
  assert.equal(streamAudioTrack.volume, 1.5);
  assert.equal(audioCtx.gains.some((g) => g.gain.value === 1.5), true);

  // Global deafen MUST silence stream audio too.
  await transport.setDeafened(true);
  assert.equal(streamAudioTrack.volume, 0);
  await transport.setDeafened(false);
  assert.equal(streamAudioTrack.volume, 1.5);

  // Video QoS snapshot is sanitized and accurate.
  const qosList = await transport.collectVideoQoS();
  assert.equal(qosList.length, 1);
  assert.equal(qosList[0].width, 1920);
  assert.equal(qosList[0].height, 1080);
  assert.equal(qosList[0].fps, 60);
  assert.equal(qosList[0].codec, "H264");
  assert.equal(qosList[0].layer, "h");
  assert.equal(qosList[0].rtt_ms, 14);
  assert.equal(qosList[0].packet_loss_ratio, 0.004);

  // Screen share presets.
  const p720 = buildScreenShareCaptureOptions({ preset: "720p30", includeAudio: true });
  assert.deepEqual(p720.captureOptions.resolution, { width: 1280, height: 720, frameRate: 30 });
  assert.equal(p720.captureOptions.audio, true);
  assert.equal(p720.captureOptions.selfBrowserSurface, "exclude");

  await transport.setScreenShareEnabled(true, { preset: "1080p60", includeAudio: false });
  assert.equal(transport.getExtendedSnapshot().is_screen_sharing, true);
  assert.equal(room.screenShareCalls.length, 1);
  await transport.setScreenShareEnabled(false);
  assert.equal(transport.getExtendedSnapshot().is_screen_sharing, false);
});

test("Controller enforces autoWatchLive:false default, concurrency cap, E2EE guard, and wipes stream_key on every lifecycle exit", async () => {
  assert.equal(INITIAL_WEB_APP_STATE.autoWatchLive, false);
  const storage = new MemoryStorage();
  const { factory, transport } = makeRoomEnv();
  const SECRET_KEY = "SUPER_ONE_TIME_WHIP_SECRET_987654";

  let whipMode: "ok" | "e2ee" | "limit" = "ok";
  let deleteCalls = 0;

  const fetchImpl: typeof fetch = async (input, init) => {
    const url = String(input);
    const method = init?.method ?? "GET";
    if (url.endsWith("/healthz")) return new Response(JSON.stringify({ status: "ok" }), { status: 200 });
    if (url.endsWith("/api/v1/server")) {
      return new Response(
        JSON.stringify({
          name: "Demo Server",
          version: "1",
          protocol_version: "1",
          livekit_url: "wss://lk.demo.local",
          root_channel_id: "studio-a",
          channel_count: 2,
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/api/v1/channels")) {
      return new Response(
        JSON.stringify({
          channels: [
            makeChannel({ id: "studio-a", name: "Studio A" }),
            makeChannel({ id: "lobby", name: "Lobby", e2ee_enabled: true, e2ee_mode: "sframe_shared_key" }),
          ],
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/api/v1/presence")) {
      return new Response(JSON.stringify({ participants: [] }), { status: 200 });
    }
    if (url.includes("/token")) {
      const ch = url.includes("lobby") ? "lobby" : "studio-a";
      return new Response(
        JSON.stringify({
          url: "wss://lk.demo.local",
          token: `jwt-${ch}`,
          channel_id: ch,
          room_name: `mumbo-${ch}`,
          identity: "alice",
          display_name: "Alice",
          e2ee_enabled: ch === "lobby",
          expires_at: "2026-12-25T12:00:00Z",
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/live")) {
      const ch = url.includes("lobby") ? "lobby" : "studio-a";
      return new Response(
        JSON.stringify({
          channel_id: ch,
          room_name: `mumbo-${ch}`,
          e2ee_enabled: ch === "lobby",
          whip_available: ch !== "lobby",
          max_concurrent_streams: 2,
          active_count: 3,
          streams: [
            makeStream({ stream_id: "s1", channel_id: ch }),
            makeStream({ stream_id: "s2", channel_id: ch, source: "whip", participant_identity: "whip-2" }),
            makeStream({ stream_id: "s3", channel_id: ch, participant_identity: "carol" }),
          ],
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/live/whip") && method === "POST") {
      if (whipMode === "e2ee") {
        return new Response(JSON.stringify({ error: { code: "e2ee_ingress_forbidden", message: "forbidden" } }), { status: 409 });
      }
      if (whipMode === "limit") {
        return new Response(JSON.stringify({ error: { code: "live_stream_limit_reached", message: "limit" } }), { status: 409 });
      }
      return new Response(
        JSON.stringify({
          ingress_id: "IN_secret_1",
          channel_id: "studio-a",
          room_name: "mumbo-studio-a",
          participant_identity: "whip-alice",
          owner_identity: "alice",
          title: "OBS",
          preset: "bypass",
          enable_transcoding: false,
          whip_url: "https://whip.demo.local/w",
          stream_key: SECRET_KEY,
          has_stream_key: true,
          status: "pending",
          created_at: "2026-12-25T10:00:00Z",
          idle_expires_at: "2026-12-25T10:15:00Z",
        }),
        { status: 201 },
      );
    }
    if (url.includes("/live/whip/") && method === "DELETE") {
      deleteCalls += 1;
      return new Response(
        JSON.stringify({ ingress_id: "IN_secret_1", channel_id: "studio-a", room_name: "mumbo-studio-a", deleted: true }),
        { status: 200 },
      );
    }
    return new Response("{}", { status: 200 });
  };

  const ctrl = new MumboWebClientController({
    transport,
    roomFactory: factory,
    fetchImpl,
    storage,
  });

  await ctrl.connectToServer("https://mumbo.demo.local");
  await ctrl.joinChannel("studio-a");
  await ctrl.refreshChannelLive("studio-a");

  // Default on-demand: zero auto-subscribed streams.
  assert.deepEqual(ctrl.getState().subscribedStreamIds, []);

  // Watch 2 streams succeeds; 3rd is capped at max_concurrent_streams (2).
  await ctrl.watchStream("s1");
  await ctrl.watchStream("s2");
  await ctrl.watchStream("s3");
  assert.deepEqual(ctrl.getState().subscribedStreamIds, ["s1", "s2"]);

  // Open Go Live modal, create WHIP, verify secret is NEVER written to storage or toasts.
  ctrl.openGoLiveModal("whip");
  const created = await ctrl.createWhipIngress("OBS", "bypass");
  assert.equal(created.ok, true);
  assert.equal(ctrl.getState().ephemeralWhipSession?.streamKey, SECRET_KEY);
  assert.equal(storage.dump().includes(SECRET_KEY), false);
  assert.equal(JSON.stringify(ctrl.getState().toasts).includes(SECRET_KEY), false);

  // Close modal MUST immediately wipe secret in memory and state.
  const ref = ctrl.getState().ephemeralWhipSession!;
  ctrl.closeGoLiveModal();
  assert.equal(ctrl.getState().ephemeralWhipSession, null);
  assert.equal(ref.streamKey, "");
  assert.equal(ref.whipUrl, "");

  // 409 live_stream_limit_reached surfaces clean inline error.
  ctrl.openGoLiveModal("whip");
  whipMode = "limit";
  const limitRes = await ctrl.createWhipIngress("OBS", "bypass");
  assert.equal(limitRes.ok, false);
  assert.equal(limitRes.code, "live_stream_limit_reached");
  assert.match(limitRes.error ?? "", /maximum number of concurrent/i);

  // Stop WHIP wipes secret and sends DELETE.
  whipMode = "ok";
  await ctrl.createWhipIngress("OBS", "bypass");
  const stopRes = await ctrl.stopWhipIngress("IN_secret_1");
  assert.equal(stopRes.ok, true);
  assert.equal(deleteCalls, 1);
  assert.equal(ctrl.getState().ephemeralWhipSession, null);

  // Leave channel wipes secret too.
  await ctrl.createWhipIngress("OBS", "bypass");
  assert.ok(ctrl.getState().ephemeralWhipSession);
  await ctrl.leaveChannel();
  assert.equal(ctrl.getState().ephemeralWhipSession, null);

  // E2EE channel blocks WHIP proactively with clear guidance.
  await ctrl.joinChannel("lobby");
  ctrl.openGoLiveModal("whip");
  const e2eeRes = await ctrl.createWhipIngress("OBS", "bypass");
  assert.equal(e2eeRes.ok, false);
  assert.equal(e2eeRes.code, "e2ee_ingress_forbidden");
  assert.match(formatLiveStreamError("e2ee_ingress_forbidden"), /Quick Share/i);

  assert.equal(wipeEphemeralWhipSession({ ingressId: "a", channelId: "b", title: "", preset: "bypass", whipUrl: "u", streamKey: "k", idleExpiresAt: "" }), null);
  ctrl.dispose();
});

test("aggregateVideoQoSReports never exposes candidate IPs, ports, or TURN URLs", () => {
  const snap = aggregateVideoQoSReports([
    {
      values: () =>
        [
          { type: "local-candidate", address: "203.0.113.9", port: 54321, url: "turn:turn.secret" },
          { type: "codec", id: "v1", mimeType: "video/VP8" },
          { type: "inbound-rtp", kind: "video", codecId: "v1", frameWidth: 1280, frameHeight: 720, framesPerSecond: 30, packetsLost: 1, packetsReceived: 99 },
        ].values(),
    },
  ]);
  const serialized = JSON.stringify(snap);
  assert.equal(serialized.includes("203.0.113.9"), false);
  assert.equal(serialized.includes("54321"), false);
  assert.equal(serialized.includes("turn.secret"), false);
  assert.equal(snap.codec, "VP8");
});

test("App.tsx preserves minimal #474 titlebar with strictly one Leave button and Go Live outside toolbar-pill-group", () => {
  const appSource = readFileSync(new URL("../src/app/App.tsx", import.meta.url), "utf8");
  const pillMatch = appSource.match(/class="toolbar-pill-group"[\s\S]*?<\/div>/);
  assert.ok(pillMatch, "Expected .toolbar-pill-group in App.tsx");
  assert.equal(pillMatch[0].includes("Go Live"), false);
  const leaveCount = (appSource.match(/aria-label="Leave voice channel"/g) ?? []).length;
  assert.equal(leaveCount, 1);
  assert.ok(appSource.includes("toolbar-more-menu"));
  assert.ok(appSource.includes("Go Live / Share Screen"));
});

test("Controller wipes ephemeralWhipSession on same-server reconnect and unexpected disconnect", async () => {
  const { factory, transport, getRoom } = makeRoomEnv();
  const fetchImpl: typeof fetch = async (input) => {
    const url = String(input);
    if (url.endsWith("/healthz")) return new Response(JSON.stringify({ status: "ok" }), { status: 200 });
    if (url.endsWith("/api/v1/server")) {
      return new Response(
        JSON.stringify({
          name: "Demo Server",
          version: "1",
          protocol_version: "1",
          livekit_url: "wss://lk.demo.local",
          root_channel_id: "studio-a",
          channel_count: 1,
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/api/v1/channels")) {
      return new Response(JSON.stringify({ channels: [makeChannel({ id: "studio-a", name: "Studio A" })] }), { status: 200 });
    }
    if (url.endsWith("/api/v1/presence")) {
      return new Response(JSON.stringify({ participants: [] }), { status: 200 });
    }
    if (url.includes("/token")) {
      return new Response(
        JSON.stringify({
          url: "wss://lk.demo.local",
          token: "jwt-1",
          channel_id: "studio-a",
          room_name: "mumbo-studio-a",
          identity: "alice",
          display_name: "Alice",
          expires_at: "2026-12-25T12:00:00Z",
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/live")) {
      return new Response(
        JSON.stringify({
          channel_id: "studio-a",
          room_name: "mumbo-studio-a",
          e2ee_enabled: false,
          whip_available: true,
          max_concurrent_streams: 2,
          active_count: 0,
          streams: [],
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/live/whip")) {
      return new Response(
        JSON.stringify({
          ingress_id: "IN_x",
          channel_id: "studio-a",
          room_name: "mumbo-studio-a",
          participant_identity: "whip-alice",
          owner_identity: "alice",
          title: "OBS",
          preset: "bypass",
          enable_transcoding: false,
          whip_url: "https://whip.demo.local/w",
          stream_key: "ephemeral-secret-key",
          has_stream_key: true,
          status: "pending",
          created_at: "2026-12-25T10:00:00Z",
          idle_expires_at: "2026-12-25T10:15:00Z",
        }),
        { status: 201 },
      );
    }
    return new Response("{}", { status: 200 });
  };

  const ctrl = new MumboWebClientController({ transport, roomFactory: factory, fetchImpl });
  await ctrl.connectToServer("https://mumbo.demo.local");
  await ctrl.joinChannel("studio-a");
  ctrl.openGoLiveModal("whip");
  await ctrl.createWhipIngress("OBS", "bypass");
  assert.ok(ctrl.getState().ephemeralWhipSession);

  // Unexpected room disconnect wipes secret.
  getRoom().emit("disconnected", "server_shutdown");
  assert.equal(ctrl.getState().ephemeralWhipSession, null);

  // Same-server reconnect wipes secret too.
  await ctrl.joinChannel("studio-a");
  ctrl.openGoLiveModal("whip");
  await ctrl.createWhipIngress("OBS", "bypass");
  assert.ok(ctrl.getState().ephemeralWhipSession);
  await ctrl.joinChannel("studio-a");
  assert.equal(ctrl.getState().ephemeralWhipSession, null);

  ctrl.dispose();
});

test("Regression: loopback subRoom auto-subscribes, direct server switch wipes WHIP/live state, and detach clears WHIP maps", async () => {
  // 1. Verify DualRoomServerLoopbackEngine explicitly passes autoSubscribe: true to subRoom.
  const createdRooms: FakeLiveRoom[] = [];
  const loopback = new DualRoomServerLoopbackEngine({
    createRoom: () => {
      const r = new FakeLiveRoom();
      createdRooms.push(r);
      return r;
    },
  });
  await loopback.start(
    {
      session_id: "lb-1",
      url: "wss://lk.demo.local",
      room_name: "lb-room",
      publisher_token: "pub-tok",
      subscriber_token: "sub-tok",
      publisher_identity: "alice-pub",
      subscriber_identity: "alice-sub",
      audio_profile: "voice",
      token_ttl_seconds: 300,
      expires_at: "2026-12-25T12:00:00Z",
    },
    0.8,
    false,
  );
  assert.equal(createdRooms.length, 2);
  assert.equal(createdRooms[0].lastConnectOptions?.autoSubscribe, false);
  assert.equal(createdRooms[1].lastConnectOptions?.autoSubscribe, true);
  await loopback.stop();

  // 2. Verify livekit-browser.ts defaults connectOptions.autoSubscribe to true.
  const browserAdapterSrc = readFileSync(
    new URL("../src/app/livekit-browser.ts", import.meta.url),
    "utf8",
  );
  assert.match(browserAdapterSrc, /autoSubscribe:\s*connectOptions\?\.autoSubscribe\s*\?\?\s*true/);

  // 3. Verify direct connectToServer(newUrl) switch wipes ephemeralWhipSession & live state.
  const { factory, transport } = makeRoomEnv();
  const fetchImpl: typeof fetch = async (input) => {
    const url = String(input);
    if (url.endsWith("/healthz")) return new Response(JSON.stringify({ status: "ok" }), { status: 200 });
    if (url.endsWith("/api/v1/server")) {
      const isSecond = url.includes("second.demo.local");
      return new Response(
        JSON.stringify({
          name: isSecond ? "Second Server" : "First Server",
          version: "1",
          protocol_version: "1",
          livekit_url: "wss://lk.demo.local",
          root_channel_id: "studio-a",
          channel_count: 1,
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/api/v1/channels")) {
      return new Response(
        JSON.stringify({ channels: [makeChannel({ id: "studio-a", name: "Studio A" })] }),
        { status: 200 },
      );
    }
    if (url.endsWith("/api/v1/presence")) {
      return new Response(JSON.stringify({ participants: [] }), { status: 200 });
    }
    if (url.includes("/token")) {
      return new Response(
        JSON.stringify({
          url: "wss://lk.demo.local",
          token: "jwt-1",
          channel_id: "studio-a",
          room_name: "mumbo-studio-a",
          identity: "alice",
          display_name: "Alice",
          expires_at: "2026-12-25T12:00:00Z",
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/live")) {
      const isSecond = url.includes("second.demo.local");
      return new Response(
        JSON.stringify({
          channel_id: "studio-a",
          room_name: "mumbo-studio-a",
          e2ee_enabled: false,
          whip_available: true,
          max_concurrent_streams: 2,
          active_count: isSecond ? 0 : 1,
          streams: isSecond ? [] : [makeStream({ stream_id: "s-first" })],
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/live/whip")) {
      return new Response(
        JSON.stringify({
          ingress_id: "IN_srv1",
          channel_id: "studio-a",
          room_name: "mumbo-studio-a",
          participant_identity: "whip-alice",
          owner_identity: "alice",
          title: "OBS",
          preset: "bypass",
          enable_transcoding: false,
          whip_url: "https://whip.first.local/w",
          stream_key: "first-server-secret",
          has_stream_key: true,
          status: "pending",
          created_at: "2026-12-25T10:00:00Z",
          idle_expires_at: "2026-12-25T10:15:00Z",
        }),
        { status: 201 },
      );
    }
    return new Response("{}", { status: 200 });
  };

  const ctrl = new MumboWebClientController({ transport, roomFactory: factory, fetchImpl });
  try {
    await ctrl.connectToServer("https://first.demo.local");
    await ctrl.joinChannel("studio-a");
    await ctrl.refreshChannelLive("studio-a");
    await ctrl.watchStream("s-first");
    ctrl.openGoLiveModal("whip");
    await ctrl.createWhipIngress("OBS", "bypass");
    const prevRef = ctrl.getState().ephemeralWhipSession!;
    assert.equal(prevRef.streamKey, "first-server-secret");
    assert.deepEqual(ctrl.getState().subscribedStreamIds, ["s-first"]);

    // Direct server switch without calling disconnectServer().
    await ctrl.connectToServer("https://second.demo.local");
    assert.equal(ctrl.getState().ephemeralWhipSession, null);
    assert.equal(prevRef.streamKey, "");
    assert.equal(prevRef.whipUrl, "");
    assert.deepEqual(ctrl.getState().subscribedStreamIds, []);
    assert.equal(ctrl.getState().watchedStreamId, null);
    assert.equal(ctrl.getState().goLiveModalOpen, false);
    assert.deepEqual(ctrl.getState().liveStreamsByChannel["studio-a"] ?? [], []);
  } finally {
    ctrl.dispose();
  }

  // 4. Verify detachActiveRoom clears whipParticipantIdentities and streamAudioMixByKey.
  const env = makeRoomEnv();
  await env.transport.connect({
    url: "wss://lk.demo.local",
    token: "tok",
    channel_id: "studio-a",
    room_name: "mumbo-studio-a",
    identity: "alice",
    display_name: "Alice",
  });
  env.transport.setWhipParticipantIdentities(["whip-1"]);
  env.transport.setStreamAudioMix("whip-1", { volume: 0.35, muted: true });
  assert.deepEqual(env.transport.getStreamAudioMix("whip-1"), { volume: 0.35, muted: true });
  await env.transport.disconnect();
  assert.deepEqual(env.transport.getStreamAudioMix("whip-1"), { volume: 1, muted: false });
});

test("Regression: late createWhipIngress sends cleanup DELETE only to origin server API client on direct server switch", async () => {
  const { factory, transport } = makeRoomEnv();
  const allRequests: Array<{ method: string; url: string; auth: string | null }> = [];
  const deleteRequests: Array<{ url: string; auth: string | null }> = [];
  let resolveCreate!: (res: Response) => void;
  const createPromise = new Promise<Response>((resolve) => {
    resolveCreate = resolve;
  });

  const fetchImpl: typeof fetch = async (input, init) => {
    const url = String(input);
    const method = init?.method ?? "GET";
    const headers = new Headers(init?.headers);
    const auth = headers.get("authorization");
    allRequests.push({ method, url, auth });
    if (method === "DELETE" && url.includes("/live/whip/")) {
      deleteRequests.push({ url, auth });
      return new Response(
        JSON.stringify({ ingress_id: "IN_late", channel_id: "studio-a", room_name: "mumbo-studio-a", deleted: true }),
        { status: 200 },
      );
    }
    if (url.endsWith("/healthz")) return new Response(JSON.stringify({ status: "ok" }), { status: 200 });
    if (url.endsWith("/api/v1/server")) {
      return new Response(
        JSON.stringify({
          name: url.includes("second.demo.local") ? "Second" : "First",
          version: "1",
          protocol_version: "1",
          livekit_url: "wss://lk.demo.local",
          root_channel_id: "studio-a",
          channel_count: 1,
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/api/v1/channels")) {
      return new Response(JSON.stringify({ channels: [makeChannel({ id: "studio-a", name: "Studio A" })] }), { status: 200 });
    }
    if (url.endsWith("/api/v1/presence")) {
      return new Response(JSON.stringify({ participants: [] }), { status: 200 });
    }
    if (url.includes("/token")) {
      return new Response(
        JSON.stringify({
          url: "wss://lk.demo.local",
          token: "origin-jwt-secret",
          channel_id: "studio-a",
          room_name: "mumbo-studio-a",
          identity: "alice",
          display_name: "Alice",
          expires_at: "2026-12-25T12:00:00Z",
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/live")) {
      return new Response(
        JSON.stringify({
          channel_id: "studio-a",
          room_name: "mumbo-studio-a",
          e2ee_enabled: false,
          whip_available: true,
          max_concurrent_streams: 2,
          active_count: 0,
          streams: [],
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/live/whip") && method === "POST") {
      return createPromise;
    }
    return new Response("{}", { status: 200 });
  };

  const ctrl = new MumboWebClientController({ transport, roomFactory: factory, fetchImpl });
  try {
    await ctrl.connectToServer("https://first.demo.local");
    await ctrl.joinChannel("studio-a");
    ctrl.openGoLiveModal("whip");

    // Start WHIP creation on first.demo.local and leave it pending.
    const inflight = ctrl.createWhipIngress("OBS", "bypass");

    // Switch directly to second.demo.local while POST /live/whip is still in flight.
    await ctrl.connectToServer("https://second.demo.local");
    assert.equal(ctrl.getState().joinedChannelId, null);
    assert.equal(ctrl.getState().joinedRoomName, null);

    // Now resolve the stale POST /live/whip response from first.demo.local.
    resolveCreate(
      new Response(
        JSON.stringify({
          ingress_id: "IN_late",
          channel_id: "studio-a",
          room_name: "mumbo-studio-a",
          participant_identity: "whip-alice",
          owner_identity: "alice",
          title: "OBS",
          preset: "bypass",
          enable_transcoding: false,
          whip_url: "https://whip.first.local/w",
          stream_key: "late-secret-key",
          has_stream_key: true,
          status: "pending",
          created_at: "2026-12-25T10:00:00Z",
          idle_expires_at: "2026-12-25T10:15:00Z",
        }),
        { status: 201 },
      ),
    );
    const result = await inflight;
    assert.equal(result.ok, false);
    assert.equal(ctrl.getState().ephemeralWhipSession, null);

    // Flush microtasks for fire-and-forget DELETE and refreshChannelLive.
    await Promise.resolve();
    await Promise.resolve();

    assert.equal(deleteRequests.length, 1);
    assert.equal(deleteRequests[0].url, "https://first.demo.local/api/v1/channels/studio-a/live/whip/IN_late");
    assert.equal(deleteRequests[0].auth, "Bearer origin-jwt-secret");
    // NO request of any method (GET/POST/DELETE) to second.demo.local may carry the origin JWT.
    const leaked = allRequests.filter(
      (r) => r.url.includes("second.demo.local") && (r.auth?.includes("origin-jwt-secret") ?? false),
    );
    assert.deepEqual(leaked, []);
    const secondLiveGets = allRequests.filter(
      (r) => r.method === "GET" && r.url === "https://second.demo.local/api/v1/channels/studio-a/live",
    );
    assert.equal(secondLiveGets.length, 1);
    assert.equal(secondLiveGets[0].auth, null);
  } finally {
    ctrl.dispose();
  }
});

test("Regression: direct server switch mid-stopWhipIngress and mid-resetWhipIngress never leaks origin JWT", async () => {
  const { factory, transport } = makeRoomEnv();
  const allRequests: Array<{ method: string; url: string; auth: string | null }> = [];
  let resolveDelete!: (res: Response) => void;
  let deletePromise: Promise<Response> | null = null;
  let createCount = 0;

  const fetchImpl: typeof fetch = async (input, init) => {
    const url = String(input);
    const method = init?.method ?? "GET";
    const headers = new Headers(init?.headers);
    const auth = headers.get("authorization");
    allRequests.push({ method, url, auth });
    if (url.endsWith("/healthz")) return new Response(JSON.stringify({ status: "ok" }), { status: 200 });
    if (url.endsWith("/api/v1/server")) {
      return new Response(
        JSON.stringify({
          name: url.includes("second.demo.local") ? "Second" : "First",
          version: "1",
          protocol_version: "1",
          livekit_url: "wss://lk.demo.local",
          root_channel_id: "studio-a",
          channel_count: 1,
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/api/v1/channels")) {
      return new Response(JSON.stringify({ channels: [makeChannel({ id: "studio-a", name: "Studio A" })] }), { status: 200 });
    }
    if (url.endsWith("/api/v1/presence")) {
      return new Response(JSON.stringify({ participants: [] }), { status: 200 });
    }
    if (url.includes("/token")) {
      return new Response(
        JSON.stringify({
          url: "wss://lk.demo.local",
          token: "origin-jwt-secret",
          channel_id: "studio-a",
          room_name: "mumbo-studio-a",
          identity: "alice",
          display_name: "Alice",
          expires_at: "2026-12-25T12:00:00Z",
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/live")) {
      return new Response(
        JSON.stringify({
          channel_id: "studio-a",
          room_name: "mumbo-studio-a",
          e2ee_enabled: false,
          whip_available: true,
          max_concurrent_streams: 2,
          active_count: 0,
          streams: [],
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/live/whip") && method === "POST") {
      createCount += 1;
      return new Response(
        JSON.stringify({
          ingress_id: `IN_s_${createCount}`,
          channel_id: "studio-a",
          room_name: "mumbo-studio-a",
          participant_identity: "whip-alice",
          owner_identity: "alice",
          title: "OBS",
          preset: "bypass",
          enable_transcoding: false,
          whip_url: "https://whip.first.local/w",
          stream_key: "origin-whip-key",
          has_stream_key: true,
          status: "pending",
          created_at: "2026-12-25T10:00:00Z",
          idle_expires_at: "2026-12-25T10:15:00Z",
        }),
        { status: 201 },
      );
    }
    if (url.includes("/live/whip/") && method === "DELETE") {
      if (deletePromise) return deletePromise;
      return new Response(
        JSON.stringify({ ingress_id: "IN_s_1", channel_id: "studio-a", room_name: "mumbo-studio-a", deleted: true }),
        { status: 200 },
      );
    }
    return new Response("{}", { status: 200 });
  };

  const ctrl = new MumboWebClientController({ transport, roomFactory: factory, fetchImpl });
  try {
    // (a) Direct switch mid-stopWhipIngress.
    await ctrl.connectToServer("https://first.demo.local");
    await ctrl.joinChannel("studio-a");
    ctrl.openGoLiveModal("whip");
    await ctrl.createWhipIngress("OBS", "bypass");
    deletePromise = new Promise<Response>((resolve) => {
      resolveDelete = resolve;
    });
    const stopInflight = ctrl.stopWhipIngress("IN_s_1");
    await ctrl.connectToServer("https://second.demo.local");
    resolveDelete(
      new Response(
        JSON.stringify({ ingress_id: "IN_s_1", channel_id: "studio-a", room_name: "mumbo-studio-a", deleted: true }),
        { status: 200 },
      ),
    );
    await stopInflight;
    await Promise.resolve();
    const leakedAfterStop = allRequests.filter(
      (r) => r.url.includes("second.demo.local") && (r.auth?.includes("origin-jwt-secret") ?? false),
    );
    assert.deepEqual(leakedAfterStop, []);
    // Post-await refreshChannelLive from stopWhipIngress must NOT hit second.demo.local again.
    const secondLiveGetsAfterStop = allRequests.filter(
      (r) => r.method === "GET" && r.url === "https://second.demo.local/api/v1/channels/studio-a/live",
    );
    assert.equal(secondLiveGetsAfterStop.length, 1);

    // (b) Direct switch mid-resetWhipIngress must NOT POST createWhipIngress to second.demo.local.
    allRequests.length = 0;
    deletePromise = null;
    await ctrl.connectToServer("https://first.demo.local");
    await ctrl.joinChannel("studio-a");
    ctrl.openGoLiveModal("whip");
    await ctrl.createWhipIngress("OBS", "bypass");
    const countBeforeReset = createCount;
    deletePromise = new Promise<Response>((resolve) => {
      resolveDelete = resolve;
    });
    const resetInflight = ctrl.resetWhipIngress("OBS", "bypass");
    await ctrl.connectToServer("https://second.demo.local");
    resolveDelete(
      new Response(
        JSON.stringify({ ingress_id: `IN_s_${countBeforeReset}`, channel_id: "studio-a", room_name: "mumbo-studio-a", deleted: true }),
        { status: 200 },
      ),
    );
    const resetResult = await resetInflight;
    assert.equal(resetResult.ok, false);
    assert.equal(createCount, countBeforeReset);
    const leakedAfterReset = allRequests.filter(
      (r) => r.url.includes("second.demo.local") && (r.auth?.includes("origin-jwt-secret") ?? false),
    );
    assert.deepEqual(leakedAfterReset, []);
    assert.equal(
      allRequests.some((r) => r.method === "POST" && r.url.includes("second.demo.local") && r.url.includes("/live/whip")),
      false,
    );
    assert.equal(
      allRequests.some(
        (r) => r.method === "DELETE" && r.url.includes("first.demo.local") && r.auth === "Bearer origin-jwt-secret",
      ),
      true,
    );
  } finally {
    ctrl.dispose();
  }
});
