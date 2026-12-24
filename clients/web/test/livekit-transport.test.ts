import assert from "node:assert/strict";
import { test } from "node:test";

import {
  DEFAULT_LIVEKIT_ROOM_OPTIONS,
  LiveKitWebVoiceTransport,
  MUMBO_REALTIME_TOPICS,
  MUMBO_STREAM_LIMITS,
  MumboWebClientMCPBridge,
  aggregateRtcStatsReports,
  buildLiveKitRoomOptions,
  isDuplicateIdentityReason,
  mapLiveKitConnectionQuality,
  validateE2EEConfig,
} from "../src/index.ts";
import type {
  ExternalE2EEKeyProviderLike,
  LiveKitEventHandler,
  LiveKitRemoteAudioTrackLike,
  LiveKitRoomFactory,
  LiveKitRoomLike,
  LiveKitRoomOptions,
  RTCStatsReportLike,
  WebAudioContextLike,
  WebAudioGainNodeLike,
  WebAudioNodeLike,
  WebAudioPannerNodeLike,
} from "../src/index.ts";

class FakeGainNode implements WebAudioGainNodeLike {
  gain = { value: 1 };
  connectedTo: unknown[] = [];
  disconnectCalls = 0;

  connect(destination: unknown): unknown {
    this.connectedTo.push(destination);
    return destination;
  }

  disconnect(): void {
    this.disconnectCalls += 1;
  }
}

class FakePannerNode implements WebAudioPannerNodeLike {
  pan = { value: 0 };
  connectedTo: unknown[] = [];
  disconnectCalls = 0;

  connect(destination: unknown): unknown {
    this.connectedTo.push(destination);
    return destination;
  }

  disconnect(): void {
    this.disconnectCalls += 1;
  }
}

class FakeAudioContext implements WebAudioContextLike {
  gains: FakeGainNode[] = [];
  panners: FakePannerNode[] = [];

  createGain(): WebAudioGainNodeLike {
    const node = new FakeGainNode();
    this.gains.push(node);
    return node;
  }

  createStereoPanner(): WebAudioPannerNodeLike {
    const node = new FakePannerNode();
    this.panners.push(node);
    return node;
  }
}

class FakeRemoteAudioTrack implements LiveKitRemoteAudioTrackLike {
  readonly sid: string;
  readonly kind = "audio";
  plugins: WebAudioNodeLike[] = [];
  statsReport?: RTCStatsReportLike;

  constructor(sid: string, statsReport?: RTCStatsReportLike) {
    this.sid = sid;
    this.statsReport = statsReport;
  }

  setWebAudioPlugins(plugins: WebAudioNodeLike[]): void {
    this.plugins = plugins;
  }

  async getRTCStatsReport(): Promise<RTCStatsReportLike | undefined> {
    return this.statsReport;
  }
}

class FakeKeyProvider implements ExternalE2EEKeyProviderLike {
  calls: Array<{ key: string | ArrayBuffer | ArrayBufferView; identity?: string; keyIndex?: number }> = [];

  async setKey(
    key: string | ArrayBuffer | ArrayBufferView,
    participantIdentity?: string,
    keyIndex?: number,
  ): Promise<void> {
    this.calls.push({ key, identity: participantIdentity, keyIndex });
  }
}

class FakeRoom implements LiveKitRoomLike {
  isRecording = false;
  e2eeEnabled = false;
  connectCalls: Array<{ url: string; token: string }> = [];
  disconnectCalls = 0;
  sentTexts: Array<{ text: string; topic: string; destinationIdentities?: string[] }> = [];
  sentFiles: Array<{ file: unknown; topic: string; destinationIdentities?: string[] }> = [];
  textHandlers = new Map<string, (reader: { readAll(): Promise<string> }, info: { identity: string }) => void | Promise<void>>();
  byteHandlers = new Map<string, (reader: { readAll(): Promise<Uint8Array[]> }, info: { identity: string }) => void | Promise<void>>();
  micEnabledCalls: boolean[] = [];

  private readonly handlers = new Map<string, Set<LiveKitEventHandler>>();

  readonly localParticipant = {
    identity: "alice",
    audioTrackPublications: new Map(),
    setMicrophoneEnabled: async (enabled: boolean) => {
      this.micEnabledCalls.push(enabled);
    },
    sendText: async (text: string, options: { topic: string; destinationIdentities?: string[] }) => {
      this.sentTexts.push({ text, topic: options.topic, destinationIdentities: options.destinationIdentities });
    },
    sendFile: async (file: unknown, options: { topic: string; destinationIdentities?: string[] }) => {
      this.sentFiles.push({ file, topic: options.topic, destinationIdentities: options.destinationIdentities });
    },
  };

  async connect(url: string, token: string): Promise<void> {
    this.connectCalls.push({ url, token });
    this.emit("connected");
  }

  async disconnect(): Promise<void> {
    this.disconnectCalls += 1;
  }

  async setE2EEEnabled(enabled: boolean): Promise<void> {
    this.e2eeEnabled = enabled;
  }

  on(event: string, handler: LiveKitEventHandler): void {
    const bucket = this.handlers.get(event) ?? new Set<LiveKitEventHandler>();
    bucket.add(handler);
    this.handlers.set(event, bucket);
  }

  off(event: string, handler: LiveKitEventHandler): void {
    this.handlers.get(event)?.delete(handler);
  }

  emit(event: string, ...args: unknown[]): void {
    const bucket = this.handlers.get(event);
    if (!bucket) return;
    for (const handler of bucket) {
      handler(...args);
    }
  }

  registerTextStreamHandler(
    topic: string,
    handler: (reader: { readAll(): Promise<string> }, info: { identity: string }) => void | Promise<void>,
  ): void {
    this.textHandlers.set(topic, handler);
  }

  unregisterTextStreamHandler(topic: string): void {
    this.textHandlers.delete(topic);
  }

  registerByteStreamHandler(
    topic: string,
    handler: (reader: { readAll(): Promise<Uint8Array[]> }, info: { identity: string }) => void | Promise<void>,
  ): void {
    this.byteHandlers.set(topic, handler);
  }

  unregisterByteStreamHandler(topic: string): void {
    this.byteHandlers.delete(topic);
  }
}

function makeStatsReport(entries: Record<string, unknown>[]): RTCStatsReportLike {
  return {
    values: () => entries.values(),
  };
}

test("buildLiveKitRoomOptions enables Mumbo recommended SDK flags by default", () => {
  const opts = buildLiveKitRoomOptions();
  assert.deepEqual(opts, DEFAULT_LIVEKIT_ROOM_OPTIONS);
  assert.equal(opts.singlePeerConnection, true);
  assert.equal(opts.adaptiveStream, true);
  assert.equal(opts.dynacast, true);
  assert.equal(opts.webAudioMix, true);
});

test("validateE2EEConfig enforces PBKDF2 for string and HKDF for binary keys without leaking secrets", () => {
  const disabled = validateE2EEConfig({ mode: "none" });
  assert.equal(disabled.enabled, false);
  assert.equal(disabled.keyDerivation, null);

  const strMeta = validateE2EEConfig({ mode: "sframe_shared_key", key: "top-secret-passphrase" });
  assert.equal(strMeta.enabled, true);
  assert.equal(strMeta.keyDerivation, "pbkdf2");

  const binMeta = validateE2EEConfig({ mode: "sframe_ratchet", key: new Uint8Array([1, 2, 3, 4]) });
  assert.equal(binMeta.enabled, true);
  assert.equal(binMeta.keyDerivation, "hkdf");

  // Mismatch throws without echoing secret.
  assert.throws(
    () => validateE2EEConfig({ mode: "sframe_shared_key", key: "super-secret-value", keyDerivation: "hkdf" }),
    (err: unknown) => {
      assert.ok(err instanceof Error);
      assert.match(err.message, /pbkdf2/i);
      assert.ok(!err.message.includes("super-secret-value"));
      return true;
    },
  );
  assert.throws(
    () => validateE2EEConfig({ mode: "sframe_shared_key", key: new ArrayBuffer(16), keyDerivation: "pbkdf2" }),
    /hkdf/i,
  );
  assert.throws(() => validateE2EEConfig({ mode: "sframe_shared_key", key: "" }), /empty/);
  assert.throws(() => validateE2EEConfig({ mode: "sframe_shared_key", key: new Uint8Array(0) }), /empty/);
  assert.throws(
    () => validateE2EEConfig({ mode: "sframe_shared_key", key: "ok", ratchetWindowSize: -1 }),
    /ratchetWindowSize/,
  );
});

test("LiveKitWebVoiceTransport manages room lifecycle, E2EE worker, DUPLICATE_IDENTITY, and WebAudio cleanup", async () => {
  let capturedOptions: LiveKitRoomOptions | null = null;
  let fakeRoom: FakeRoom | null = null;
  const fakeKeyProvider = new FakeKeyProvider();
  const fakeWorker = { kind: "mock-e2ee-worker" };
  const fakeAudioCtx = new FakeAudioContext();

  const factory: LiveKitRoomFactory = {
    createRoom: (options) => {
      capturedOptions = options;
      fakeRoom = new FakeRoom();
      return fakeRoom;
    },
    createKeyProvider: () => fakeKeyProvider,
    createE2EEWorker: () => fakeWorker,
  };

  const transport = new LiveKitWebVoiceTransport({
    roomFactory: factory,
    audioContextFactory: () => fakeAudioCtx,
    enableSpatialAudio: true,
    e2ee: {
      mode: "sframe_shared_key",
      key: "room-passphrase",
    },
  });

  await transport.connect({
    url: "wss://lk.example.com",
    token: "short-lived-jwt",
    channel_id: "gen",
    room_name: "mumbo-gen",
    identity: "alice",
    display_name: "Alice",
  });

  assert.ok(capturedOptions);
  assert.equal((capturedOptions as LiveKitRoomOptions).singlePeerConnection, true);
  assert.equal((capturedOptions as LiveKitRoomOptions).adaptiveStream, true);
  assert.equal((capturedOptions as LiveKitRoomOptions).dynacast, true);
  assert.equal((capturedOptions as LiveKitRoomOptions).webAudioMix, true);
  assert.equal((capturedOptions as LiveKitRoomOptions).encryption?.worker, fakeWorker);
  assert.equal(fakeKeyProvider.calls.length, 1);
  assert.equal(fakeRoom!.e2eeEnabled, true);
  assert.equal(transport.getExtendedSnapshot().e2ee_key_derivation, "pbkdf2");

  // Recording status, active speakers, and quality changes.
  fakeRoom!.emit("recordingStatusChanged", true);
  fakeRoom!.emit("activeSpeakersChanged", [{ identity: "bob" }]);
  fakeRoom!.emit("connectionQualityChanged", "lost", { identity: "alice" });
  const ext = transport.getExtendedSnapshot();
  assert.equal(ext.is_recording, true);
  assert.deepEqual(ext.active_speaker_identities, ["bob"]);
  assert.equal(ext.connection_quality, "lost");

  // Subscribe two remote audio tracks -> verify GainNode + PannerNode mounted.
  const track1 = new FakeRemoteAudioTrack("TR_1");
  const track2 = new FakeRemoteAudioTrack("TR_2");
  fakeRoom!.emit("trackSubscribed", track1, { trackSid: "TR_1" }, { identity: "bob" });
  fakeRoom!.emit("trackSubscribed", track2, { trackSid: "TR_2" }, { identity: "carol" });
  assert.equal(track1.plugins.length, 2);
  assert.equal(track2.plugins.length, 2);
  assert.equal(transport.mixerInstance.activeCount, 2);

  // Per-user gain & pan clamping.
  transport.setParticipantAudioMix("bob", { gain: 3.5, pan: -2.0 });
  assert.equal(fakeAudioCtx.gains[0].gain.value, 2);
  assert.equal(fakeAudioCtx.panners[0].pan.value, -1);

  // Unsubscribe track1 -> explicit .disconnect() on both nodes.
  fakeRoom!.emit("trackUnsubscribed", track1, { trackSid: "TR_1" });
  assert.equal(fakeAudioCtx.gains[0].disconnectCalls, 1);
  assert.equal(fakeAudioCtx.panners[0].disconnectCalls, 1);
  assert.equal(track1.plugins.length, 0);
  assert.equal(transport.mixerInstance.activeCount, 1);

  // DUPLICATE_IDENTITY disconnect cleans up track2 and blocks auto-reconnect.
  assert.equal(isDuplicateIdentityReason(2), true);
  assert.equal(isDuplicateIdentityReason("DUPLICATE_IDENTITY"), true);
  fakeRoom!.emit("disconnected", "DUPLICATE_IDENTITY");
  assert.equal(fakeAudioCtx.gains[1].disconnectCalls, 1);
  assert.equal(fakeAudioCtx.panners[1].disconnectCalls, 1);
  assert.equal(transport.mixerInstance.activeCount, 0);
  assert.equal(transport.duplicateIdentityDetected, true);
  assert.equal(transport.shouldReconnect(), false);
  assert.equal(transport.getSnapshot().connection_state.status, "failed");
});

test("aggregateRtcStatsReports feeds sanitized QoS snapshot into MumboWebClientMCPBridge", async () => {
  assert.equal(mapLiveKitConnectionQuality("excellent"), "excellent");
  assert.equal(mapLiveKitConnectionQuality("lost"), "lost");
  assert.equal(mapLiveKitConnectionQuality(2), "excellent");
  assert.equal(mapLiveKitConnectionQuality(3), "lost");

  const report = makeStatsReport([
    { id: "c1", type: "codec", mimeType: "audio/opus" },
    { id: "lc1", type: "local-candidate", candidateType: "relay", protocol: "udp", ip: "203.0.113.10" },
    { id: "rc1", type: "remote-candidate", candidateType: "host", protocol: "udp", ip: "198.51.100.20" },
    {
      id: "cp1",
      type: "candidate-pair",
      nominated: true,
      state: "succeeded",
      currentRoundTripTime: 0.042,
      localCandidateId: "lc1",
      remoteCandidateId: "rc1",
    },
    {
      id: "in1",
      type: "inbound-rtp",
      kind: "audio",
      codecId: "c1",
      jitter: 0.008,
      packetsLost: 2,
      packetsReceived: 98,
      targetBitrate: 48_000,
    },
  ]);

  const bridge = new MumboWebClientMCPBridge();
  const fakeRoom = new FakeRoom();
  const transport = new LiveKitWebVoiceTransport({
    roomFactory: { createRoom: () => fakeRoom },
    audioContextFactory: () => new FakeAudioContext(),
    onQoSUpdate: (qos) => bridge.setMediaQoS(qos),
    now: () => new Date("2026-12-24T12:00:00.000Z"),
  });

  await transport.connect({
    url: "wss://lk.example.com",
    token: "tok",
    channel_id: "gen",
    room_name: "mumbo-gen",
    identity: "alice",
    display_name: "Alice",
  });
  fakeRoom.emit("trackSubscribed", new FakeRemoteAudioTrack("TR_QOS", report), { trackSid: "TR_QOS" }, { identity: "bob" });
  fakeRoom.emit("connectionQualityChanged", "excellent", { identity: "alice" });

  const qos = await transport.collectMediaQoS();
  assert.equal(qos.connection_quality, "excellent");
  assert.equal(qos.rtt_ms, 42);
  assert.equal(qos.jitter_ms, 8);
  assert.equal(qos.packet_loss_ratio, 0.02);
  assert.equal(qos.bitrate_kbps, 48);
  assert.equal(qos.audio_codec, "opus");
  assert.equal(qos.transport_type, "turn");
  assert.equal(qos.ice_state, "connected");
  assert.equal(qos.updated_at, "2026-12-24T12:00:00.000Z");

  // Verify no IP addresses leaked into serialized QoS.
  const serialized = JSON.stringify(qos);
  assert.ok(!serialized.includes("203.0.113.10"));
  assert.ok(!serialized.includes("198.51.100.20"));

  const res = bridge.handleRequest({
    jsonrpc: "2.0",
    id: 1,
    method: "tools/call",
    params: { name: "get_media_qos", arguments: {} },
  });
  const structured = (res?.result as { structuredContent: { available: boolean; qos: { rtt_ms: number } } })
    .structuredContent;
  assert.equal(structured.available, true);
  assert.equal(structured.qos.rtt_ms, 42);

  // Also test standalone aggregate helper directly on empty reports.
  const empty = aggregateRtcStatsReports([undefined]);
  assert.equal(empty.rtt_ms, null);
  assert.equal(empty.connection_quality, "unknown");
});

test("LiveKitWebVoiceTransport validates and dispatches TextStreams and ByteStreams", async () => {
  const fakeRoom = new FakeRoom();
  const transport = new LiveKitWebVoiceTransport({
    roomFactory: { createRoom: () => fakeRoom },
    audioContextFactory: () => new FakeAudioContext(),
  });

  await transport.connect({
    url: "wss://lk.example.com",
    token: "tok",
    channel_id: "gen",
    room_name: "mumbo-gen",
    identity: "alice",
    display_name: "Alice",
  });

  // Invalid topic rejected (reserved lk.rpc prefix).
  await assert.rejects(() => transport.sendText("lk.rpc.secret", "hi"), /invalid Mumbo topic/);

  // Oversized text rejected.
  await assert.rejects(
    () => transport.sendText(MUMBO_REALTIME_TOPICS.textChat, "a".repeat(MUMBO_STREAM_LIMITS.maxTextBytes + 1)),
    /maxTextBytes/,
  );

  await transport.sendChatMessage({
    version: 1,
    id: "m1",
    topic: MUMBO_REALTIME_TOPICS.textChat,
    body: "hello livekit",
    operation: "create",
    generated: false,
    sent_at: "2026-12-24T12:00:00Z",
  });
  assert.equal(fakeRoom.sentTexts.length, 1);
  assert.equal(fakeRoom.sentTexts[0].topic, MUMBO_REALTIME_TOPICS.textChat);

  const unregisterText = transport.registerTextStreamHandler(MUMBO_REALTIME_TOPICS.textChat, async () => {});
  assert.equal(fakeRoom.textHandlers.size, 1);
  unregisterText();
  assert.equal(fakeRoom.textHandlers.size, 0);

  // Byte stream size validation + send + register/unregister.
  await assert.rejects(
    () =>
      transport.sendFile(MUMBO_REALTIME_TOPICS.bytesAttachment, {
        size: MUMBO_STREAM_LIMITS.maxByteStreamBytes + 1,
      }),
    /maxByteStreamBytes/,
  );
  await transport.sendFile(MUMBO_REALTIME_TOPICS.bytesAttachment, new Uint8Array([1, 2, 3]));
  assert.equal(fakeRoom.sentFiles.length, 1);

  const unregisterByte = transport.registerByteStreamHandler(MUMBO_REALTIME_TOPICS.bytesAttachment, async () => {});
  assert.equal(fakeRoom.byteHandlers.size, 1);
  unregisterByte();
  assert.equal(fakeRoom.byteHandlers.size, 0);
});
