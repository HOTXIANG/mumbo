import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

import {
  LiveKitWebVoiceTransport,
  MumboAPIClient,
  MumboAPIError,
  extractMediaOrigin,
  isStreamNotSplitError,
  redactMediaErrorMessage,
  redactMediaUrl,
} from "../src/index.ts";
import type {
  Channel,
  LiveKitEventHandler,
  LiveKitRoomConnectOptions,
  LiveKitRoomFactory,
  LiveKitRoomLike,
  LiveKitTrackPublicationLike,
  LiveStream,
  SplitStreamRoomState,
} from "../src/index.ts";
import { MumboWebClientController } from "../src/app/client-controller.ts";
import {
  formatMediaNodeHealthLabel,
  formatMediaNodeOptionLabel,
  formatSplitNodeBadgeLabel,
} from "../src/app/state.ts";

const TEST_DIR = dirname(fileURLToPath(import.meta.url));
const WEB_ROOT = join(TEST_DIR, "..");

const SYNTHETIC_JWT_VOICE = "eyJhbGciOiJIUzI1NiJ9.eyJyb29tIjoibXVtYm8tc3RhZ2UifQ.voiceSig_12345";
const SYNTHETIC_JWT_LIVE = "eyJhbGciOiJIUzI1NiJ9.eyJyb29tIjoibXVtYm8tbGl2ZS1zdGFnZSJ9.liveSig_67890";
const SYNTHETIC_ADMIN_TOKEN = "eyJhbGciOiJIUzI1NiJ9.eyJyb2xlIjoiYWRtaW4ifQ.adminSig_abcde";

class MockRoom implements LiveKitRoomLike {
  readonly id: number;
  isRecording = false;
  connectCalls: Array<{ url: string; token: string; options?: LiveKitRoomConnectOptions }> = [];
  disconnectCalls = 0;
  micCalls: Array<boolean> = [];
  screenShareCalls: Array<boolean> = [];
  eventsLog: string[];
  remoteParticipants = new Map<
    string,
    {
      identity: string;
      audioTrackPublications?: Map<string, LiveKitTrackPublicationLike>;
      videoTrackPublications?: Map<string, LiveKitTrackPublicationLike>;
    }
  >();
  localParticipant = {
    identity: "alice",
    setMicrophoneEnabled: async (enabled: boolean) => {
      this.micCalls.push(enabled);
    },
    setScreenShareEnabled: async (enabled: boolean) => {
      this.screenShareCalls.push(enabled);
    },
  };
  private readonly handlers = new Map<string, Set<LiveKitEventHandler>>();
  onConnectImpl?: (url: string, token: string, options?: LiveKitRoomConnectOptions) => Promise<void>;
  onDisconnectImpl?: (stopTracks?: boolean) => Promise<void>;

  constructor(id: number, eventsLog: string[]) {
    this.id = id;
    this.eventsLog = eventsLog;
  }

  async prepareConnection(url: string): Promise<void> {
    this.eventsLog.push(`room${this.id}:prepare:${extractMediaOrigin(url) ?? url}`);
  }

  async connect(url: string, token: string, options?: LiveKitRoomConnectOptions): Promise<void> {
    this.connectCalls.push({ url, token, options });
    this.eventsLog.push(`room${this.id}:connect:${extractMediaOrigin(url) ?? url}`);
    if (this.onConnectImpl) {
      await this.onConnectImpl(url, token, options);
    }
  }

  async disconnect(stopTracks?: boolean): Promise<void> {
    this.disconnectCalls += 1;
    this.eventsLog.push(`room${this.id}:disconnect:${String(Boolean(stopTracks))}`);
    if (this.onDisconnectImpl) {
      await this.onDisconnectImpl(stopTracks);
    }
  }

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
    for (const handler of set) handler(...args);
  }
}

function makeRoomFactory() {
  const rooms: MockRoom[] = [];
  const eventsLog: string[] = [];
  const factory: LiveKitRoomFactory = {
    createRoom() {
      const room = new MockRoom(rooms.length + 1, eventsLog);
      rooms.push(room);
      return room;
    },
  };
  return { factory, rooms, eventsLog };
}

function makeJsonResponse(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}

test("extractMediaOrigin, redactMediaUrl, redactMediaErrorMessage, and badge formatting helpers", () => {
  assert.equal(extractMediaOrigin("wss://VOICE.example.invalid:443/rtc?token=secret"), "wss://voice.example.invalid");
  assert.equal(extractMediaOrigin("wss://egress.example.invalid:7880/rtc"), "wss://egress.example.invalid:7880");
  assert.equal(extractMediaOrigin("ws://127.0.0.1:80/ws"), "ws://127.0.0.1");
  assert.equal(extractMediaOrigin("not-a-url"), null);

  assert.equal(
    redactMediaUrl("wss://user:pass@egress-eu.example.invalid:7880/rtc?access_token=abc#frag"),
    "wss://egress-eu.example.invalid:7880/rtc",
  );

  const redacted = redactMediaErrorMessage(
    `Failed connecting wss://egress-eu.example.invalid/rtc?token=${SYNTHETIC_JWT_LIVE} Bearer ${SYNTHETIC_JWT_VOICE}`,
    [SYNTHETIC_JWT_LIVE],
  );
  assert.equal(redacted.includes(SYNTHETIC_JWT_LIVE), false);
  assert.equal(redacted.includes(SYNTHETIC_JWT_VOICE), false);
  assert.equal(redacted.includes("token="), false);
  assert.ok(redacted.includes("wss://egress-eu.example.invalid/rtc"));

  assert.equal(formatSplitNodeBadgeLabel("eu-central"), "Stream · eu-central");
  assert.equal(formatSplitNodeBadgeLabel("  "), "Split Live");
  assert.equal(formatSplitNodeBadgeLabel(null), "Split Live");
  assert.equal(formatMediaNodeHealthLabel("healthy"), "Healthy");
  assert.equal(formatMediaNodeHealthLabel("degraded"), "Degraded");
  assert.equal(formatMediaNodeHealthLabel("unhealthy"), "Unhealthy");
  assert.equal(formatMediaNodeHealthLabel("unknown"), "Unknown");
  assert.equal(formatMediaNodeOptionLabel({ name: "EU Central Egress", region: "eu-central" }), "EU Central Egress · eu-central");
  assert.equal(formatMediaNodeOptionLabel({ name: "Default", region: "" }), "Default");
});

test("MumboAPIClient supports legacy single-node defaults, requestLiveStreamToken, 409 stream_not_split, and secret redaction", async () => {
  const requests: Array<{ url: string; method: string; auth: string | null; cache: string | undefined; body: string | null }> = [];
  const fakeFetch: typeof fetch = async (input, init) => {
    const url = String(input);
    const headers = new Headers(init?.headers);
    requests.push({
      url,
      method: init?.method ?? "GET",
      auth: headers.get("Authorization"),
      cache: init?.cache,
      body: typeof init?.body === "string" ? init.body : null,
    });

    if (url.endsWith("/api/v1/channels/lobby/token")) {
      // Legacy server omits all node metadata fields.
      return makeJsonResponse({
        url: "wss://default.example.invalid",
        token: SYNTHETIC_JWT_VOICE,
        channel_id: "lobby",
        room_name: "mumbo-lobby",
        identity: "alice",
        display_name: "Alice",
        expires_at: "2026-12-27T12:00:00Z",
      });
    }
    if (url.endsWith("/api/v1/channels/stage/live")) {
      return makeJsonResponse({
        channel_id: "stage",
        room_name: "mumbo-live-stage",
        voice_node_id: "us-west",
        stream_node_id: "eu-central",
        stream_node_region: "eu-central",
        stream_split: true,
        e2ee_enabled: false,
        whip_available: true,
        max_concurrent_streams: 2,
        active_count: 0,
        streams: [],
      });
    }
    if (url.endsWith("/api/v1/channels/stage/live/token")) {
      return makeJsonResponse({
        url: "wss://egress-eu.example.invalid",
        token: SYNTHETIC_JWT_LIVE,
        channel_id: "stage",
        room_name: "mumbo-live-stage",
        stream_node_id: "eu-central",
        stream_node_region: "eu-central",
        role: "viewer",
        identity: "alice",
        display_name: "Alice",
        expires_at: "2026-12-27T12:00:00Z",
        token_ttl_seconds: 3600,
      });
    }
    if (url.endsWith("/api/v1/channels/lobby/live/token")) {
      return makeJsonResponse(
        {
          error: {
            code: "stream_not_split",
            message: `Not split (leaked token=${SYNTHETIC_JWT_VOICE})`,
          },
        },
        409,
      );
    }
    if (url.endsWith("/api/v1/admin/nodes")) {
      return makeJsonResponse({
        items: [
          {
            id: "us-west",
            name: "US West Voice",
            region: "us-west",
            ws_url: "wss://us-west.example.invalid/rtc?key=secret",
            api_key: "SHOULD_BE_OMITTED",
            api_secret: "SHOULD_BE_OMITTED",
            capabilities: ["voice", "stream"],
            enabled: true,
            is_default: true,
            health_status: "healthy",
          },
        ],
      });
    }
    if (url.endsWith("/api/v1/admin/channels/stage") && init?.method === "PATCH") {
      return makeJsonResponse({
        id: "stage",
        parent_id: "root",
        name: "Broadcast Stage",
        description: "",
        position: 0,
        max_users: 50,
        room_name: "mumbo-stage",
        voice_node_id: "us-west",
        stream_node_id: "eu-central",
        created_at: "2026-12-27T00:00:00Z",
      });
    }
    return makeJsonResponse({ error: { code: "not_found", message: "not found" } }, 404);
  };

  const api = new MumboAPIClient("https://control.example.invalid", fakeFetch);

  const legacyJoin = await api.requestJoinToken("lobby", { identity: "alice", display_name: "Alice" });
  assert.equal(legacyJoin.stream_split, false);
  assert.equal(legacyJoin.voice_node_id, undefined);

  const liveRes = await api.listChannelLiveStreams("stage", SYNTHETIC_JWT_VOICE);
  assert.equal(liveRes.stream_split, true);
  assert.equal(liveRes.voice_node_id, "us-west");
  assert.equal(liveRes.stream_node_id, "eu-central");
  assert.equal(liveRes.stream_node_region, "eu-central");

  const liveToken = await api.requestLiveStreamToken("stage", { role: "viewer" }, SYNTHETIC_JWT_VOICE);
  assert.equal(liveToken.stream_node_id, "eu-central");
  assert.equal(liveToken.room_name, "mumbo-live-stage");
  const liveTokenReq = requests.find((r) => r.url.endsWith("/api/v1/channels/stage/live/token"));
  assert.equal(liveTokenReq?.method, "POST");
  assert.equal(liveTokenReq?.auth, `Bearer ${SYNTHETIC_JWT_VOICE}`);
  assert.equal(liveTokenReq?.cache, "no-store");
  assert.equal(liveTokenReq?.body, JSON.stringify({ role: "viewer" }));

  // 409 stream_not_split detection and JWT redaction
  let caughtErr: unknown;
  try {
    await api.requestLiveStreamToken("lobby", { role: "viewer" }, SYNTHETIC_JWT_VOICE);
  } catch (err) {
    caughtErr = err;
  }
  assert.equal(isStreamNotSplitError(caughtErr), true);
  assert.ok(caughtErr instanceof MumboAPIError);
  assert.equal(caughtErr.message.includes(SYNTHETIC_JWT_VOICE), false);

  // Admin nodes response omits raw credentials & redacts ws_url query string
  const nodes = await api.listMediaNodes(SYNTHETIC_ADMIN_TOKEN);
  assert.equal(nodes.length, 1);
  assert.equal(nodes[0]?.ws_url, "wss://us-west.example.invalid/rtc");
  assert.equal("api_secret" in (nodes[0] as unknown as Record<string, unknown>), false);
  assert.equal("api_key" in (nodes[0] as unknown as Record<string, unknown>), false);

  const updated = await api.adminUpdateChannel(
    "stage",
    { voice_node_id: "us-west", stream_node_id: "eu-central" },
    SYNTHETIC_ADMIN_TOKEN,
  );
  assert.equal(updated.stream_node_id, "eu-central");
});

test("LiveKitWebVoiceTransport dual-room isolates Node B with autoSubscribe:false, zero mic capture, cold cross-node switch, and error propagation", async () => {
  const { factory, rooms, eventsLog } = makeRoomFactory();
  const transport = new LiveKitWebVoiceTransport({ roomFactory: factory });
  const splitStates: SplitStreamRoomState[] = [];
  transport.subscribeSplitStreamState((s) => splitStates.push(s));

  await transport.connect({
    url: "wss://voice-us.example.invalid",
    token: SYNTHETIC_JWT_VOICE,
    channel_id: "stage",
    room_name: "mumbo-stage",
    identity: "alice",
    display_name: "Alice",
    stream_split: true,
  });
  const voiceRoom = rooms[0]!;
  assert.equal(transport.getActiveVoiceOrigin(), "wss://voice-us.example.invalid");
  assert.equal(transport.canWarmSwitchToOrigin("wss://voice-us.example.invalid"), true);
  assert.equal(transport.canWarmSwitchToOrigin("wss://voice-eu.example.invalid"), false);
  assert.equal(transport.isStreamRoomSplit(), false);

  // Connect isolated secondary stream room on Node B.
  await transport.connectStreamRoom({
    url: "wss://egress-eu.example.invalid",
    token: SYNTHETIC_JWT_LIVE,
    channel_id: "stage",
    room_name: "mumbo-live-stage",
    stream_node_id: "eu-central",
    stream_node_region: "eu-central",
    role: "broadcaster",
  });
  const streamRoom = rooms[1]!;
  assert.equal(transport.isStreamRoomSplit(), true);
  assert.equal(transport.getActiveStreamOrigin(), "wss://egress-eu.example.invalid");
  assert.deepEqual(streamRoom.connectCalls[0]?.options, { autoSubscribe: false });

  // Zero microphone capture on Node B across mute/unmute/deafen & screen share!
  await transport.setMuted(false);
  await transport.setMuted(true);
  await transport.setDeafened(true);
  await transport.setDeafened(false);
  await transport.setScreenShareEnabled(true, { preset: "1080p60", includeAudio: true });
  await transport.setScreenShareEnabled(false);

  assert.equal(streamRoom.micCalls.length, 0, "Node B stream room must never call setMicrophoneEnabled");
  assert.ok(voiceRoom.micCalls.length > 0, "Primary voice room owns microphone capture");
  assert.deepEqual(streamRoom.screenShareCalls, [true, false], "Split screen share must publish on Node B");
  assert.deepEqual(voiceRoom.screenShareCalls, [], "Primary voice room must not publish split screen share");

  // Video subscribe routes only companion stream audio in the same room scope.
  let streamVideoSub = false;
  let streamAudioSub = false;
  let primaryAudioSub = false;
  const videoPub: LiveKitTrackPublicationLike = {
    trackSid: "TR_V1",
    kind: "video",
    source: "screen_share",
    isSubscribed: false,
    setSubscribed: async (sub) => {
      streamVideoSub = sub;
    },
  };
  const streamAudioPub: LiveKitTrackPublicationLike = {
    trackSid: "TR_SA1",
    kind: "audio",
    source: "screen_share_audio",
    isSubscribed: false,
    setSubscribed: async (sub) => {
      streamAudioSub = sub;
    },
  };
  const primaryAudioPub: LiveKitTrackPublicationLike = {
    trackSid: "TR_PA1",
    kind: "audio",
    source: "screen_share_audio",
    isSubscribed: false,
    setSubscribed: async (sub) => {
      primaryAudioSub = sub;
    },
  };
  voiceRoom.emit("trackPublished", primaryAudioPub, { identity: "bob" });
  streamRoom.emit("trackPublished", videoPub, { identity: "bob" });
  streamRoom.emit("trackPublished", streamAudioPub, { identity: "bob" });

  await transport.setVideoTrackSubscribed("TR_V1", true);
  assert.equal(streamVideoSub, true);
  assert.equal(streamAudioSub, true);
  assert.equal(primaryAudioSub, false, "Primary room audio must not be touched by Node B video subscribe");

  // Mid-session Node B disconnect propagates failed state & redacted error while Node A Voice stays connected!
  streamRoom.emit(
    "disconnected",
    `Lost wss://egress-eu.example.invalid/rtc?token=${SYNTHETIC_JWT_LIVE}`,
  );
  const latestSplit = transport.getSplitStreamRoomState();
  assert.equal(latestSplit.status, "failed");
  assert.equal(latestSplit.error_message?.includes(SYNTHETIC_JWT_LIVE), false);
  assert.ok(latestSplit.error_message?.includes("wss://egress-eu.example.invalid/rtc"));
  assert.equal(transport.getSnapshot().connection_state.status, "connected");
  assert.equal(transport.isStreamRoomSplit(), false);

  // Reconnect Node B and verify cross-node cold teardown on channel switch.
  await transport.connectStreamRoom({
    url: "wss://egress-eu.example.invalid",
    token: SYNTHETIC_JWT_LIVE,
    channel_id: "stage",
    room_name: "mumbo-live-stage",
    stream_node_id: "eu-central",
    stream_node_region: "eu-central",
    role: "viewer",
  });
  const streamRoom2 = rooms[2]!;
  eventsLog.length = 0;

  let oldVoiceDisconnected = false;
  voiceRoom.onDisconnectImpl = async () => {
    await Promise.resolve();
    oldVoiceDisconnected = true;
  };
  await transport.connect({
    url: "wss://voice-ap.example.invalid",
    token: SYNTHETIC_JWT_VOICE,
    channel_id: "ap-room",
    room_name: "mumbo-ap-room",
    identity: "alice",
    display_name: "Alice",
  });
  const newVoiceRoom = rooms[3]!;
  assert.equal(oldVoiceDisconnected, true);
  assert.equal(streamRoom2.disconnectCalls, 1);
  assert.equal(transport.isStreamRoomSplit(), false);
  assert.equal(transport.getActiveVoiceOrigin(), "wss://voice-ap.example.invalid");

  const disconnectIdx = eventsLog.indexOf("room1:disconnect:true");
  const connectIdx = eventsLog.indexOf("room4:connect:wss://voice-ap.example.invalid");
  assert.ok(disconnectIdx >= 0 && connectIdx > disconnectIdx, "Cross-node switch must finish old room disconnect before connecting new origin");
  assert.equal(newVoiceRoom.connectCalls.length, 1);

  await transport.disconnect();
  assert.equal(transport.getActiveVoiceOrigin(), null);
  assert.equal(transport.getActiveStreamOrigin(), null);
  assert.equal(transport.isStreamRoomSplit(), false);
});

test("MumboWebClientController orchestrates split watch, 409 fallback, mid-session retry, and stale-await guard", async () => {
  const { factory, rooms } = makeRoomFactory();
  const transport = new LiveKitWebVoiceTransport({ roomFactory: factory });
  let liveTokenMode: "ok" | "not_split" | "delay" | "fail" = "ok";
  let resolveDelayedToken: ((res: Response) => void) | undefined;
  let delayedTokenCreated!: () => void;
  const waitForDelayedToken = new Promise<void>((resolve) => {
    delayedTokenCreated = resolve;
  });
  let lastRequestedRole: string | null = null;

  const sampleChannel: Channel = {
    id: "stage",
    parent_id: null,
    name: "Broadcast Stage",
    description: "",
    position: 0,
    max_users: 50,
    room_name: "mumbo-stage",
    voice_node_id: "us-west",
    voice_node_region: "us-west",
    stream_node_id: "eu-central",
    stream_node_region: "eu-central",
    stream_split: true,
    created_at: "2026-12-27T00:00:00Z",
  };
  const sampleStream: LiveStream = {
    stream_id: "st-1",
    channel_id: "stage",
    room_name: "mumbo-live-stage",
    source: "whip",
    participant_identity: "obs-host",
    title: "Keynote Feed (OBS)",
    preset: "1080p60",
    status: "live",
    has_audio: true,
    has_video: true,
  };

  const fetchMock: typeof fetch = async (input, init) => {
    const url = String(input);
    if (url.endsWith("/healthz")) return makeJsonResponse({ status: "ok" });
    if (url.endsWith("/api/v1/server")) {
      return makeJsonResponse({
        name: "Multi-Node Test",
        version: "0.1.0",
        protocol_version: "1",
        livekit_url: "wss://voice-us.example.invalid",
        root_channel_id: "stage",
        channel_count: 1,
      });
    }
    if (url.endsWith("/api/v1/channels")) {
      return makeJsonResponse({ channels: [sampleChannel] });
    }
    if (url.endsWith("/api/v1/presence")) {
      return makeJsonResponse({ participants: [] });
    }
    if (url.endsWith("/api/v1/channels/stage/token")) {
      return makeJsonResponse({
        url: "wss://voice-us.example.invalid",
        token: SYNTHETIC_JWT_VOICE,
        channel_id: "stage",
        room_name: "mumbo-stage",
        identity: "alice",
        display_name: "Alice",
        voice_node_id: "us-west",
        voice_node_region: "us-west",
        stream_node_id: "eu-central",
        stream_node_region: "eu-central",
        stream_split: true,
        live_room_name: "mumbo-live-stage",
        expires_at: "2026-12-27T12:00:00Z",
      });
    }
    if (url.endsWith("/api/v1/channels/stage/live")) {
      return makeJsonResponse({
        channel_id: "stage",
        room_name: "mumbo-live-stage",
        voice_node_id: "us-west",
        stream_node_id: "eu-central",
        stream_node_region: "eu-central",
        stream_split: true,
        e2ee_enabled: false,
        whip_available: true,
        max_concurrent_streams: 2,
        active_count: 1,
        streams: [sampleStream],
      });
    }
    if (url.endsWith("/api/v1/channels/stage/live/token")) {
      const parsed = typeof init?.body === "string" ? (JSON.parse(init.body) as { role?: string }) : {};
      lastRequestedRole = parsed.role ?? "viewer";
      if (liveTokenMode === "not_split") {
        return makeJsonResponse(
          { error: { code: "stream_not_split", message: "single node" } },
          409,
        );
      }
      if (liveTokenMode === "fail") {
        return makeJsonResponse(
          {
            error: {
              code: "node_unavailable",
              message: `Connection to wss://egress-eu.example.invalid?token=${SYNTHETIC_JWT_LIVE} timed out`,
            },
          },
          503,
        );
      }
      if (liveTokenMode === "delay") {
        return new Promise<Response>((resolve) => {
          resolveDelayedToken = resolve;
          delayedTokenCreated();
        });
      }
      return makeJsonResponse({
        url: "wss://egress-eu.example.invalid",
        token: SYNTHETIC_JWT_LIVE,
        channel_id: "stage",
        room_name: "mumbo-live-stage",
        stream_node_id: "eu-central",
        stream_node_region: "eu-central",
        role: lastRequestedRole,
        identity: "alice",
        display_name: "Alice",
        expires_at: "2026-12-27T12:00:00Z",
      });
    }
    return makeJsonResponse({ error: { code: "not_found", message: "not found" } }, 404);
  };

  const controller = new MumboWebClientController({
    transport,
    roomFactory: factory,
    fetchImpl: fetchMock,
  });
  controller.setDisplayName("Alice");
  controller.setIdentity("alice");
  await controller.connectToServer("https://control.example.invalid");
  await controller.joinChannel("stage");
  await controller.refreshChannelLive("stage");

  assert.equal(controller.getState().isStreamRoomSplit, true);
  assert.equal(controller.getState().activeVoiceNodeRegion, "us-west");
  assert.equal(controller.getState().activeStreamNodeRegion, "eu-central");
  assert.equal(controller.getState().activeLiveRoomName, "mumbo-live-stage");

  // 1) Watch stream mints viewer token & connects Node B.
  await controller.watchStream("st-1");
  assert.equal(lastRequestedRole, "viewer");
  assert.equal(controller.getState().splitStreamStatus, "connected");
  assert.equal(transport.isStreamRoomSplit(), true);

  // 2) Mid-session Node B disconnect propagates to UI state, and retry recovers cleanly.
  const nodeBRoom = rooms[rooms.length - 1]!;
  nodeBRoom.emit("disconnected", `Timed out wss://egress-eu.example.invalid?token=${SYNTHETIC_JWT_LIVE}`);
  assert.equal(controller.getState().splitStreamStatus, "failed");
  assert.equal(controller.getState().joinedChannelId, "stage");
  assert.equal(controller.getState().connectionState.status, "connected");
  assert.equal(controller.getState().splitStreamError?.includes(SYNTHETIC_JWT_LIVE), false);

  const recovered = await controller.retrySplitStreamConnection();
  assert.equal(recovered, true);
  assert.equal(controller.getState().splitStreamStatus, "connected");
  assert.equal(controller.getState().splitStreamError, null);

  // 3) Stopping watch tears down Node B when no screen share is active.
  await controller.stopWatchingStream("st-1");
  assert.equal(transport.isStreamRoomSplit(), false);
  assert.equal(controller.getState().splitStreamStatus, "disconnected");

  // 4) Screen share upgrades to broadcaster token.
  const shared = await controller.startScreenShare("1080p60", true);
  assert.equal(shared, true);
  assert.equal(lastRequestedRole, "broadcaster");
  assert.equal(controller.getState().splitStreamStatus, "connected");
  await controller.stopScreenShare();
  assert.equal(transport.isStreamRoomSplit(), false);

  // 5) Delayed await guard: leaving channel mid-token fetch must NOT resurrect split state.
  liveTokenMode = "delay";
  const pendingWatch = controller.watchStream("st-1");
  await waitForDelayedToken;
  await controller.leaveChannel();
  assert.ok(resolveDelayedToken);
  resolveDelayedToken(
    makeJsonResponse({
      url: "wss://egress-eu.example.invalid",
      token: SYNTHETIC_JWT_LIVE,
      channel_id: "stage",
      room_name: "mumbo-live-stage",
      stream_node_id: "eu-central",
      stream_node_region: "eu-central",
      role: "viewer",
      identity: "alice",
      display_name: "Alice",
      expires_at: "2026-12-27T12:00:00Z",
    }),
  );
  await pendingWatch;
  assert.equal(controller.getState().joinedChannelId, null);
  assert.equal(controller.getState().isStreamRoomSplit, false);
  assert.equal(controller.getState().splitStreamStatus, "disconnected");
  assert.equal(transport.isStreamRoomSplit(), false);

  // 6) 409 stream_not_split clears split state cleanly with zero error banner.
  liveTokenMode = "not_split";
  await controller.joinChannel("stage");
  await controller.watchStream("st-1");
  assert.equal(controller.getState().isStreamRoomSplit, false);
  assert.equal(controller.getState().splitStreamStatus, "disconnected");
  assert.equal(controller.getState().splitStreamError, null);
  assert.equal(controller.getState().connectionState.status, "connected");

  // 7) Preempted ensureSplitStreamConnection must NOT tear down the newer generation's room
  //    and stale callers must bail without subscribing/toasting.
  const staleTokenReady = new Promise<void>((resolve) => {
    delayedTokenCreated = resolve;
  });
  resolveDelayedToken = undefined;
  liveTokenMode = "delay";
  await controller.joinChannel("stage");
  const firstWatch = controller.watchStream("st-1");
  await staleTokenReady;
  const firstResolver = resolveDelayedToken as ((res: Response) => void) | undefined;
  assert.ok(firstResolver);

  // Switch to instant OK and preempt with a newer broadcaster connection on the same channel.
  liveTokenMode = "ok";
  const preemptShare = controller.startScreenShare("1080p60", true);
  assert.equal(await preemptShare, true);
  const activeStreamRoom = rooms[rooms.length - 1]!;
  const disconnectsBeforeStaleResolve = activeStreamRoom.disconnectCalls;
  const toastsBeforeStaleResolve = controller.getState().toasts.length;

  // Now resolve the stale first watch token response — it must NOT disconnect activeStreamRoom.
  firstResolver(
    makeJsonResponse({
      url: "wss://egress-eu.example.invalid",
      token: SYNTHETIC_JWT_LIVE,
      channel_id: "stage",
      room_name: "mumbo-live-stage",
      stream_node_id: "eu-central",
      stream_node_region: "eu-central",
      role: "viewer",
      identity: "alice",
      display_name: "Alice",
      expires_at: "2026-12-27T12:00:00Z",
    }),
  );
  await firstWatch;
  assert.equal(activeStreamRoom.disconnectCalls, disconnectsBeforeStaleResolve);
  assert.equal(transport.isStreamRoomSplit(), true);
  assert.equal(controller.getState().splitStreamStatus, "connected");
  assert.equal(controller.getState().toasts.length, toastsBeforeStaleResolve);

  // 8) Zero raw JWT leakage anywhere in serialized view state.
  const serialized = JSON.stringify(controller.getState());
  assert.equal(serialized.includes(SYNTHETIC_JWT_VOICE), false);
  assert.equal(serialized.includes(SYNTHETIC_JWT_LIVE), false);

  controller.dispose();
});

test("static UI hygiene: zero dangerouslySetInnerHTML and zero per-row backdrop-filter for split badges", () => {
  const files = [
    "src/app/LiveStageView.tsx",
    "src/app/ChannelNodeSettingsModal.tsx",
    "src/app/ChannelTreePane.tsx",
    "src/app/GoLiveModal.tsx",
  ];
  for (const rel of files) {
    const src = readFileSync(join(WEB_ROOT, rel), "utf8");
    assert.equal(src.includes("dangerouslySetInnerHTML"), false, `${rel} must not use dangerouslySetInnerHTML`);
  }

  const css = readFileSync(join(WEB_ROOT, "src/styles/theme.css"), "utf8");
  const badgeStart = css.indexOf(".split-node-badge {");
  assert.ok(badgeStart >= 0, "Expected .split-node-badge rule in theme.css");
  const badgeEnd = css.indexOf("}", badgeStart);
  const badgeBody = css.slice(badgeStart, badgeEnd);
  assert.equal(/backdrop-filter\s*:/i.test(badgeBody), false, ".split-node-badge must stay scroll-safe with zero live backdrop-filter");
  assert.equal(css.includes("--surface-elevated"), false, "theme.css must not reference undefined --surface-elevated");
});
