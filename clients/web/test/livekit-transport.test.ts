import assert from "node:assert/strict";
import { test } from "node:test";

import {
  DEFAULT_LIVEKIT_ROOM_OPTIONS,
  DEFAULT_VOICE_BITRATE_BPS,
  LiveKitWebVoiceTransport,
  MAX_OPUS_BITRATE_BPS,
  MIN_OPUS_BITRATE_BPS,
  MUMBO_REALTIME_TOPICS,
  MUMBO_STREAM_LIMITS,
  MumboWebClientMCPBridge,
  SUPPORTED_BITRATE_TIERS_BPS,
  aggregateRtcStatsReports,
  buildAudioCaptureDefaults,
  buildAudioPublishDefaults,
  buildLiveKitRoomOptions,
  clampBitrateBps,
  createPostVADAGCState,
  effectivePostVADAGCEnabled,
  formatBitrateTierLabel,
  isDuplicateIdentityReason,
  mapLiveKitConnectionQuality,
  processPostVADAGCFrame,
  softLimitSample,
  validateE2EEConfig,
  validateLiveKitPrewarmUrl,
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

  prepareConnection?: (url: string, token?: string) => Promise<void>;

  async connect(url: string, token: string, _options?: { autoSubscribe?: boolean }): Promise<void> {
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

test("audio quality helpers default to 128 kbps, disable pre-VAD AGC unconditionally, and configure Hi-Res Audio", async () => {
  assert.equal(DEFAULT_VOICE_BITRATE_BPS, 128_000);
  assert.equal(MIN_OPUS_BITRATE_BPS, 12_000);
  assert.equal(MAX_OPUS_BITRATE_BPS, 510_000);
  assert.deepEqual(SUPPORTED_BITRATE_TIERS_BPS, [
    32_000, 64_000, 96_000, 128_000, 192_000, 256_000, 320_000, 510_000,
  ]);
  assert.equal(clampBitrateBps(1_000), MIN_OPUS_BITRATE_BPS);
  assert.equal(clampBitrateBps(999_000), MAX_OPUS_BITRATE_BPS);
  assert.equal(clampBitrateBps(Number.NaN), DEFAULT_VOICE_BITRATE_BPS);
  assert.equal(formatBitrateTierLabel(128_000), "128 kbps (Default)");
  assert.equal(formatBitrateTierLabel(256_000), "256 kbps");

  // Even if caller attempts to enable pre-VAD capture AGC, buildLiveKitRoomOptions forces it false.
  const forcedOpts = buildLiveKitRoomOptions({
    audioCaptureDefaults: { autoGainControl: true, echoCancellation: false },
  });
  assert.equal(forcedOpts.audioCaptureDefaults?.autoGainControl, false);
  assert.equal(forcedOpts.audioCaptureDefaults?.echoCancellation, false);

  // Default voice capture & publish options.
  const voiceCapture = buildAudioCaptureDefaults({}, "usb-mic-1");
  assert.equal(voiceCapture.autoGainControl, false);
  assert.equal(voiceCapture.echoCancellation, true);
  assert.equal(voiceCapture.noiseSuppression, true);
  assert.equal(voiceCapture.sampleRate, 48_000);
  assert.equal(voiceCapture.channelCount, 1);
  assert.deepEqual(voiceCapture.deviceId, { exact: "usb-mic-1" });

  const voicePublish = buildAudioPublishDefaults();
  assert.equal(voicePublish.dtx, true);
  assert.equal(voicePublish.red, true);
  assert.equal(voicePublish.stereo, false);
  assert.equal(voicePublish.forceStereo, false);
  assert.equal(voicePublish.sampleRateHz, 48_000);
  assert.equal(voicePublish.audioPreset.maxBitrate, 128_000);
  assert.equal(voicePublish.postVadAgcEnabled, true);
  assert.equal(effectivePostVADAGCEnabled({ hiResAudioEnabled: false, autoGainControlEnabled: true }), true);
  assert.equal(effectivePostVADAGCEnabled({ hiResAudioEnabled: true, autoGainControlEnabled: true }), false);

  // Hi-Res Audio mode: DTX off, RED on, stereo on, 48 kHz, voice AEC/NS/AGC bypassed.
  const hiResCapture = buildAudioCaptureDefaults({ hiResAudioEnabled: true });
  assert.equal(hiResCapture.autoGainControl, false);
  assert.equal(hiResCapture.echoCancellation, false);
  assert.equal(hiResCapture.noiseSuppression, false);
  assert.equal(hiResCapture.channelCount, 2);
  assert.equal(hiResCapture.sampleRate, 48_000);

  const hiResPublish = buildAudioPublishDefaults({
    targetBitrateBps: 320_000,
    hiResAudioEnabled: true,
    autoGainControlEnabled: true,
  });
  assert.equal(hiResPublish.dtx, false);
  assert.equal(hiResPublish.red, true);
  assert.equal(hiResPublish.stereo, true);
  assert.equal(hiResPublish.forceStereo, true);
  assert.equal(hiResPublish.inBandFEC, true);
  assert.equal(hiResPublish.sampleRateHz, 48_000);
  assert.equal(hiResPublish.voiceProcessingBypassed, true);
  assert.equal(hiResPublish.postVadAgcEnabled, false);
  assert.equal(hiResPublish.audioPreset.maxBitrate, 320_000);

  // Respects lower policy ceiling.
  const cappedPublish = buildAudioPublishDefaults({
    targetBitrateBps: 256_000,
    policyCeilingBps: 64_000,
  });
  assert.equal(cappedPublish.audioPreset.maxBitrate, 64_000);

  // Dynamic setAudioQuality republishes active unmuted microphone track.
  const fakeRoom = new FakeRoom();
  const micCalls: Array<{ enabled: boolean; capture?: Record<string, unknown>; publish?: Record<string, unknown> }> = [];
  fakeRoom.localParticipant.setMicrophoneEnabled = async (
    enabled: boolean,
    captureOptions?: Record<string, unknown>,
    publishOptions?: Record<string, unknown>,
  ) => {
    micCalls.push({ enabled, capture: captureOptions, publish: publishOptions });
  };
  let roomOpts: LiveKitRoomOptions | null = null;
  const transport = new LiveKitWebVoiceTransport({
    roomFactory: {
      createRoom: (opts) => {
        roomOpts = opts;
        return fakeRoom;
      },
    },
  });
  await transport.connect({
    url: "wss://lk.example.com",
    token: "tok",
    channel_id: "gen",
    room_name: "mumbo-gen",
    identity: "alice",
    display_name: "Alice",
  });
  assert.equal(roomOpts!.audioCaptureDefaults?.autoGainControl, false);
  assert.equal((roomOpts!.audioPublishDefaults as { audioPreset: { maxBitrate: number } }).audioPreset.maxBitrate, 128_000);

  await transport.setAudioQuality({ hiResAudioEnabled: true, targetBitrateBps: 256_000 });
  assert.equal(micCalls.length, 2);
  assert.equal(micCalls[0].enabled, false);
  assert.equal(micCalls[1].enabled, true);
  assert.equal(micCalls[1].capture?.autoGainControl, false);
  assert.equal(micCalls[1].capture?.echoCancellation, false);
  assert.equal(micCalls[1].publish?.dtx, false);
  assert.equal(micCalls[1].publish?.stereo, true);
});

test("processPostVADAGCFrame averages speech only, freezes during closed-gate silence, bounds gain, and soft-limits peaks", () => {
  // Soft-knee limiter stays strictly within [-1, 1] and passes linear signals untouched.
  assert.equal(softLimitSample(0.5), 0.5);
  assert.ok(softLimitSample(2.5) > 0.85 && softLimitSample(2.5) <= 1.0);
  assert.ok(softLimitSample(-2.5) < -0.85 && softLimitSample(-2.5) >= -1.0);
  assert.equal(softLimitSample(Number.NaN), 0);

  // Quiet speech boosts gain smoothly toward targetRMS without exceeding maxGain (4.0).
  const quietSpeech = new Float32Array(480).fill(0.03);
  let state = createPostVADAGCState();
  for (let i = 0; i < 60; i += 1) {
    const res = processPostVADAGCFrame({
      samples: quietSpeech,
      sampleRateHz: 48_000,
      gateOpen: true,
      enabled: true,
      state,
    });
    state = res.state;
    assert.equal(res.active, true);
    assert.ok(res.appliedGain >= 0.25 && res.appliedGain <= 4.0);
  }
  assert.ok(state.currentGain > 2.5, `expected quiet speech gain boost, got ${state.currentGain}`);
  assert.ok(state.currentGain <= 4.0);

  // Closed-gate silence completely freezes envelopeRMS and currentGain and zeroes output.
  const frozenEnv = state.envelopeRMS;
  const frozenGain = state.currentGain;
  const silence = new Float32Array(480).fill(0.0005); // ~ -66 dBFS
  for (let i = 0; i < 100; i += 1) {
    const res = processPostVADAGCFrame({
      samples: silence,
      sampleRateHz: 48_000,
      gateOpen: false,
      enabled: true,
      state,
    });
    state = res.state;
    assert.equal(res.active, false);
    assert.equal(res.outputRMS, 0);
    assert.equal(state.envelopeRMS, frozenEnv);
    assert.equal(state.currentGain, frozenGain);
  }

  // Loud speech attenuates gain down toward minGain (0.25) and keeps samples <= 1.0.
  const loudSpeech = new Float32Array(480).fill(0.9);
  for (let i = 0; i < 80; i += 1) {
    const res = processPostVADAGCFrame({
      samples: loudSpeech,
      sampleRateHz: 48_000,
      gateOpen: true,
      enabled: true,
      state,
    });
    state = res.state;
    assert.ok(res.appliedGain >= 0.25 && res.appliedGain <= 4.0);
    for (const s of res.output) {
      assert.ok(Math.abs(s) <= 1.0);
    }
  }
  assert.ok(state.currentGain < 0.5, `expected loud speech attenuation, got ${state.currentGain}`);

  // Disabled AGC resets state and passes audio through untouched.
  const disabled = processPostVADAGCFrame({
    samples: new Float32Array([0.2, -0.2, Number.NaN]),
    gateOpen: true,
    enabled: false,
    state,
  });
  assert.equal(disabled.active, false);
  assert.equal(disabled.appliedGain, 1.0);
  assert.equal(disabled.state.initialized, false);
  assert.equal(disabled.state.currentGain, 1.0);
  assert.equal(disabled.output[2], 0);
});

test("LiveKitWebVoiceTransport overlaps room connect without blocking on slow old-room disconnect and isolates stale events", async () => {
  const rooms: FakeRoom[] = [];
  let resolveOldDisconnect!: () => void;
  let rejectOldDisconnect: ((err: Error) => void) | undefined;

  const factory: LiveKitRoomFactory = {
    createRoom: () => {
      const room = new FakeRoom();
      rooms.push(room);
      return room;
    },
  };

  const transport = new LiveKitWebVoiceTransport({ roomFactory: factory });
  const phases: Array<{ phase: string | undefined; target: string | null | undefined; channel: string | null }> = [];
  transport.subscribeExtended((ext) => {
    phases.push({
      phase: ext.switch_phase,
      target: ext.switch_target_channel_id,
      channel: ext.channel_id,
    });
  });

  // Connect room A first.
  await transport.connect({
    url: "wss://lk.example.com",
    token: "tok-room-a-secret",
    channel_id: "ch-a",
    room_name: "mumbo-a",
    identity: "alice",
    display_name: "Alice",
  });
  assert.equal(rooms.length, 1);
  assert.equal(transport.getExtendedSnapshot().switch_phase, "ready");
  assert.equal(transport.getExtendedSnapshot().switch_target_channel_id, null);

  // Make room A disconnect stall and later reject.
  const roomA = rooms[0];
  let roomADisconnectStarted = false;
  roomA.disconnect = () =>
    new Promise<void>((resolve, reject) => {
      roomADisconnectStarted = true;
      resolveOldDisconnect = resolve;
      rejectOldDisconnect = reject;
    });

  // Switch to room B: must NOT block waiting for room A disconnect.
  await transport.connect({
    url: "wss://lk.example.com",
    token: "tok-room-b-secret",
    channel_id: "ch-b",
    room_name: "mumbo-b",
    identity: "alice",
    display_name: "Alice",
  });

  assert.equal(roomADisconnectStarted, true);
  assert.equal(rooms.length, 2);
  assert.equal(transport.getSnapshot().channel_id, "ch-b");
  assert.equal(transport.getSnapshot().room_name, "mumbo-b");
  assert.equal(transport.getSnapshot().connection_state.status, "connected");
  assert.equal(transport.getExtendedSnapshot().switch_phase, "ready");
  assert.ok(phases.some((p) => p.phase === "connecting_media" && p.target === "ch-b"));

  // Late events from detached room A must NOT mutate active room B snapshot.
  roomA.emit("recordingStatusChanged", true);
  roomA.emit("activeSpeakersChanged", [{ identity: "stale-speaker" }]);
  roomA.emit("connectionQualityChanged", "lost", { identity: "alice" });
  roomA.emit("disconnected", 2); // DUPLICATE_IDENTITY on old room
  const afterStale = transport.getExtendedSnapshot();
  assert.equal(afterStale.connection_state.status, "connected");
  assert.equal(afterStale.channel_id, "ch-b");
  assert.equal(afterStale.room_name, "mumbo-b");
  assert.equal(afterStale.is_recording, false);
  assert.equal(afterStale.connection_quality, "unknown");
  assert.deepEqual(afterStale.active_speaker_identities, []);
  assert.equal(afterStale.duplicate_identity_kicked, false);

  // Rejecting old room A teardown must be swallowed cleanly.
  rejectOldDisconnect?.(new Error("old room teardown boom"));
  await Promise.resolve();
  resolveOldDisconnect?.();

  // Explicit disconnect() MUST await room B teardown synchronously and clear switch state.
  const roomB = rooms[1];
  let roomBDisconnected = false;
  roomB.disconnect = async () => {
    await new Promise((r) => setTimeout(r, 15));
    roomBDisconnected = true;
  };
  await transport.disconnect();
  assert.equal(roomBDisconnected, true);
  assert.equal(transport.getSnapshot().connection_state.status, "disconnected");
  assert.equal(transport.getSnapshot().channel_id, null);
  assert.equal(transport.getExtendedSnapshot().switch_phase, "idle");
  assert.equal(transport.getExtendedSnapshot().switch_target_channel_id, null);
});

test("LiveKitWebVoiceTransport isolates E2EE keyProvider per room and never reuses across switches or failures", async () => {
  const createdProviders: FakeKeyProvider[] = [];
  const capturedOptions: LiveKitRoomOptions[] = [];
  const rooms: FakeRoom[] = [];
  let shouldFailConnect = false;

  const factory: LiveKitRoomFactory = {
    createRoom: (options) => {
      capturedOptions.push(options);
      const room = new FakeRoom();
      const origConnect = room.connect.bind(room);
      room.connect = async (url, token) => {
        if (shouldFailConnect) {
          throw new Error("media handshake failed");
        }
        return origConnect(url, token);
      };
      rooms.push(room);
      return room;
    },
    createKeyProvider: () => {
      const kp = new FakeKeyProvider();
      createdProviders.push(kp);
      return kp;
    },
    createE2EEWorker: () => ({ kind: "mock-e2ee-worker" }),
  };

  const transport = new LiveKitWebVoiceTransport({
    roomFactory: factory,
    e2ee: {
      mode: "sframe_shared_key",
      key: "shared-secret-key",
    },
  });

  await transport.connect({
    url: "wss://lk.example.com",
    token: "tok-1",
    channel_id: "ch-1",
    room_name: "mumbo-1",
    identity: "alice",
    display_name: "Alice",
  });
  await transport.connect({
    url: "wss://lk.example.com",
    token: "tok-2",
    channel_id: "ch-2",
    room_name: "mumbo-2",
    identity: "alice",
    display_name: "Alice",
  });

  assert.equal(createdProviders.length, 2);
  assert.notEqual(createdProviders[0], createdProviders[1]);
  assert.notEqual(
    capturedOptions[0].encryption?.keyProvider,
    capturedOptions[1].encryption?.keyProvider,
  );
  assert.equal(createdProviders[0].calls.length, 1);
  assert.equal(createdProviders[1].calls.length, 1);

  // Failing connect must drop the keyProvider and expose switch_phase: "failed".
  shouldFailConnect = true;
  await assert.rejects(
    transport.connect({
      url: "wss://lk.example.com",
      token: "tok-3",
      channel_id: "ch-3",
      room_name: "mumbo-3",
      identity: "alice",
      display_name: "Alice",
    }),
    /media handshake failed/,
  );
  assert.equal(createdProviders.length, 3);
  assert.equal(transport.getExtendedSnapshot().switch_phase, "failed");
  assert.equal(transport.getExtendedSnapshot().switch_target_channel_id, "ch-3");
  assert.equal(transport.getExtendedSnapshot().e2ee_enabled, false);

  // Binary key buffer must be zeroized and e2eeMeta reset on explicit disconnect().
  const rawKeyBytes = new Uint8Array([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16]);
  shouldFailConnect = false;
  const binTransport = new LiveKitWebVoiceTransport({
    roomFactory: factory,
    e2ee: {
      mode: "sframe_shared_key",
      key: rawKeyBytes,
    },
  });
  await binTransport.connect({
    url: "wss://lk.example.com",
    token: "tok-bin",
    channel_id: "ch-bin",
    room_name: "mumbo-bin",
    identity: "alice",
    display_name: "Alice",
  });
  assert.equal(binTransport.getExtendedSnapshot().e2ee_enabled, true);
  assert.equal(rawKeyBytes.some((b) => b !== 0), true);

  await binTransport.disconnect();
  assert.equal(binTransport.getExtendedSnapshot().e2ee_enabled, false);
  assert.equal(binTransport.getExtendedSnapshot().e2ee_key_derivation, null);
  assert.equal(rawKeyBytes.every((b) => b === 0), true);

  // Raw ArrayBuffer must also be zeroized on explicit disconnect().
  const rawBuf = new ArrayBuffer(16);
  const rawBufView = new Uint8Array(rawBuf);
  rawBufView.fill(0xab);
  const bufTransport = new LiveKitWebVoiceTransport({
    roomFactory: factory,
    e2ee: {
      mode: "sframe_shared_key",
      key: rawBuf,
    },
  });
  await bufTransport.connect({
    url: "wss://lk.example.com",
    token: "tok-buf",
    channel_id: "ch-buf",
    room_name: "mumbo-buf",
    identity: "alice",
    display_name: "Alice",
  });
  assert.equal(bufTransport.getExtendedSnapshot().e2ee_enabled, true);
  await bufTransport.disconnect();
  assert.equal(bufTransport.getExtendedSnapshot().e2ee_enabled, false);
  assert.equal(bufTransport.getExtendedSnapshot().e2ee_key_derivation, null);
  assert.equal(rawBufView.every((b) => b === 0), true);

  // Missing keyProvider/worker throw path must reset e2ee_enabled and keyDerivation.
  const noWorkerTransport = new LiveKitWebVoiceTransport({
    roomFactory: {
      createRoom: () => new FakeRoom(),
    },
    e2ee: {
      mode: "sframe_shared_key",
      key: "missing-worker-secret",
    },
  });
  await assert.rejects(
    noWorkerTransport.connect({
      url: "wss://lk.example.com",
      token: "tok-no-worker",
      channel_id: "ch-nw",
      room_name: "mumbo-nw",
      identity: "alice",
      display_name: "Alice",
    }),
    /ExternalE2EEKeyProvider/,
  );
  assert.equal(noWorkerTransport.getExtendedSnapshot().e2ee_enabled, false);
  assert.equal(noWorkerTransport.getExtendedSnapshot().e2ee_key_derivation, null);
  assert.equal(noWorkerTransport.getExtendedSnapshot().switch_phase, "failed");
});

test("validateLiveKitPrewarmUrl and prepareConnection enforce fail-closed URL validation and swallow errors", async () => {
  assert.equal(validateLiveKitPrewarmUrl("wss://lk.example.com"), "wss://lk.example.com");
  assert.equal(validateLiveKitPrewarmUrl("ws://127.0.0.1:7880"), "ws://127.0.0.1:7880");
  assert.equal(validateLiveKitPrewarmUrl("https://lk.example.com"), "https://lk.example.com");
  assert.equal(validateLiveKitPrewarmUrl("http://localhost:7880"), "http://localhost:7880");
  assert.equal(validateLiveKitPrewarmUrl("wss://user:pass@lk.example.com"), null);
  assert.equal(validateLiveKitPrewarmUrl("wss://token@lk.example.com"), null);
  assert.equal(validateLiveKitPrewarmUrl("wss://@lk.example.com"), null);
  assert.equal(validateLiveKitPrewarmUrl("ftp://lk.example.com"), null);
  assert.equal(validateLiveKitPrewarmUrl("javascript:alert(1)"), null);
  assert.equal(validateLiveKitPrewarmUrl("file:///etc/passwd"), null);
  assert.equal(validateLiveKitPrewarmUrl(""), null);
  assert.equal(validateLiveKitPrewarmUrl("wss://lk.example.com\r\nInjected: 1"), null);

  const prewarmCalls: Array<{ url: string; token?: string }> = [];
  let shouldThrow = false;
  const room = new FakeRoom();
  room.prepareConnection = async (url: string, token?: string) => {
    prewarmCalls.push({ url, token });
    if (shouldThrow) {
      throw new Error("prewarm boom token=secret-tok");
    }
  };
  let createCount = 0;
  const transport = new LiveKitWebVoiceTransport({
    roomFactory: {
      createRoom: () => {
        createCount += 1;
        return room;
      },
    },
  });

  // Invalid URLs fail closed before room creation.
  await transport.prepareConnection("wss://user:secret@lk.example.com?q=secret");
  await transport.prepareConnection("ftp://lk.example.com");
  assert.equal(createCount, 0);
  assert.equal(prewarmCalls.length, 0);

  // Valid URL pre-warms and stores numeric prewarmMs only.
  await transport.prepareConnection("wss://lk.example.com", "tok-prewarm");
  assert.equal(createCount, 1);
  assert.deepEqual(prewarmCalls, [{ url: "wss://lk.example.com", token: "tok-prewarm" }]);
  const timing = transport.getLastTimingSnapshot();
  assert.equal(typeof timing.prewarmMs, "number");
  assert.ok(!JSON.stringify(timing).includes("tok-prewarm"));
  assert.ok(!JSON.stringify(timing).includes("lk.example.com"));

  // Pre-warm failure never throws.
  shouldThrow = true;
  await transport.prepareConnection("wss://lk.example.com");
  assert.equal(prewarmCalls.length, 2);
});

test("LiveKitWebVoiceTransport binds pre-registered text stream handlers, records timing, and subscribes voice audio selectively", async () => {
  const rooms: FakeRoom[] = [];
  const connectOptionsSeen: Array<{ autoSubscribe?: boolean } | undefined> = [];
  const transport = new LiveKitWebVoiceTransport({
    roomFactory: {
      createRoom: () => {
        const r = new FakeRoom();
        const origConnect = r.connect.bind(r);
        r.connect = async (url: string, token: string, opts?: { autoSubscribe?: boolean }) => {
          connectOptionsSeen.push(opts);
          await origConnect(url, token, opts);
        };
        rooms.push(r);
        return r;
      },
    },
  });

  // Register handler before connect().
  const unregister = transport.registerTextStreamHandler(MUMBO_REALTIME_TOPICS.textChat, async () => {});

  await transport.connect({
    url: "wss://lk.example.com",
    token: "tok-1",
    channel_id: "ch-1",
    room_name: "mumbo-1",
    identity: "alice",
    display_name: "Alice",
  });
  assert.equal(connectOptionsSeen[0]?.autoSubscribe, false);
  assert.equal(rooms[0].textHandlers.has(MUMBO_REALTIME_TOPICS.textChat), true);

  // Voice audio publication auto-subscribes immediately; video publication stays unsubscribed.
  let audioSubscribed = 0;
  let videoSubscribed = 0;
  rooms[0].emit(
    "trackPublished",
    {
      trackSid: "TR_AUD_1",
      kind: "audio",
      source: "microphone",
      isSubscribed: false,
      setSubscribed: async (sub: boolean) => {
        if (sub) audioSubscribed += 1;
      },
    },
    { identity: "bob" },
  );
  rooms[0].emit(
    "trackPublished",
    {
      trackSid: "TR_VID_1",
      kind: "video",
      source: "screen_share",
      isSubscribed: false,
      setSubscribed: async (sub: boolean) => {
        if (sub) videoSubscribed += 1;
      },
    },
    { identity: "bob" },
  );
  await Promise.resolve();
  assert.equal(audioSubscribed, 1);
  assert.equal(videoSubscribed, 0);

  await transport.setMuted(false);
  const timing = transport.getLastTimingSnapshot();
  assert.equal(typeof timing.roomConnectMs, "number");
  assert.equal(typeof timing.micPublishMs, "number");

  // Unregister cleans up handler on active room.
  unregister();
  assert.equal(rooms[0].textHandlers.has(MUMBO_REALTIME_TOPICS.textChat), false);
});

const voiceJoin = {
  url: "wss://lk.example.com", token: "tok", channel_id: "gen",
  room_name: "mumbo-gen", identity: "alice", display_name: "Alice",
};

function microphoneTrack(initial = 128_000) {
  let bitrate = initial;
  const writes: number[] = [];
  const sender = {
    getParameters(): RTCRtpSendParameters {
      return {
        transactionId: "current", codecs: [], headerExtensions: [], rtcp: {},
        encodings: [{ active: true, maxBitrate: bitrate, priority: "high" }],
      };
    },
    async setParameters(params: RTCRtpSendParameters) {
      assert.equal(params.transactionId, "current");
      assert.equal(params.encodings[0].priority, "high");
      bitrate = params.encodings[0].maxBitrate!;
      writes.push(bitrate);
    },
  };
  return {
    kind: "audio", source: "microphone", sender, writes,
    report: undefined as RTCStatsReportLike | undefined,
    async getRTCStatsReport(): Promise<RTCStatsReportLike | undefined> { return this.report; },
  };
}

function feedback(n: number, loss = 0, rtt = 0.04, sent = n * 150) {
  return makeStatsReport([
    { type: "outbound-rtp", kind: "audio", id: "mic", remoteId: "rr", packetsSent: sent, timestamp: n * 3000 + 100 },
    { type: "remote-inbound-rtp", kind: "audio", id: "rr", localId: "mic", timestamp: n * 3000, fractionLost: loss, roundTripTime: rtt },
    { type: "remote-inbound-rtp", id: "other", fractionLost: 1, roundTripTime: 1 },
  ]);
}

function voiceCall(initial?: number) {
  const room = new FakeRoom();
  const track = microphoneTrack(initial);
  room.localParticipant.audioTrackPublications.set("mic", { track });
  const transport = new LiveKitWebVoiceTransport({ roomFactory: { createRoom: () => room } });
  const poll = async (n: number, loss?: number, rtt?: number, sent?: number) => {
    track.report = feedback(n, loss, rtt, sent);
    return transport.collectMediaQoS();
  };
  return { room, track, transport, poll };
}

test("room ceilings survive overrides, unmute and preference changes without leaking into the next room", async () => {
  const options: LiveKitRoomOptions[] = [];
  const room = new FakeRoom();
  const enabled: number[] = [];
  room.localParticipant.setMicrophoneEnabled = async (on, _capture?: unknown, publish?: Record<string, unknown>) => {
    if (on) enabled.push((publish?.audioPreset as { maxBitrate: number }).maxBitrate);
  };
  const transport = new LiveKitWebVoiceTransport({
    roomFactory: { createRoom: opts => { options.push(opts); return room; } },
    roomOptions: { audioPublishDefaults: { audioPreset: { maxBitrate: 320_000 } } },
  });
  await transport.connect({ ...voiceJoin, audio_profile: "low_bandwidth" });
  await transport.setMuted(true);
  await transport.setAudioQuality({ targetBitrateBps: 510_000 });
  await transport.setMuted(false);
  await transport.setAudioQuality({ hiResAudioEnabled: true });
  assert.deepEqual(enabled, [12_000, 12_000]);
  assert.equal(transport.getAudioQuality().targetBitrateBps, 510_000);

  const preset = {
    profile: "voice" as const, max_bitrate_bps: 48_000, stereo: false, dtx: true, red: true,
    in_band_fec: true, sample_rate_hz: 48_000 as const, recommended_aec: true,
    recommended_ns: true, recommended_agc: true, noise_cancellation_mode: "webrtc_ns" as const,
  };
  await transport.connect({ ...voiceJoin, audio_preset: preset });
  await transport.connect({ ...voiceJoin, audio_preset: { ...preset, max_bitrate_bps: 128_000 } });
  await transport.connect({ ...voiceJoin, audio_preset: { ...preset, profile: "music_hifi", max_bitrate_bps: 256_000 } });
  await transport.connect(voiceJoin);
  assert.deepEqual(options.map(o => o.audioPublishDefaults?.audioPreset),
    [12_000, 48_000, 320_000, 320_000, 320_000].map(maxBitrate => ({ maxBitrate })));
});

test("speech cuts on distinct congested reports and recovers slowly without toggling the microphone", async () => {
  const { transport, room, track, poll } = voiceCall();
  const screen = { ...microphoneTrack(), source: "screen_share_audio" };
  room.localParticipant.audioTrackPublications.set("screen", { track: screen });
  await transport.connect(voiceJoin);
  await poll(1);
  await poll(2, 0.12, 0.18);
  await poll(2, 0.12, 0.18); // Same RTCP report at the next QoS refresh.
  assert.deepEqual(track.writes, []);
  await poll(3, 0.09, 0.2);
  assert.deepEqual(track.writes, [64_000]);
  await poll(4, 0.09, 0.2);
  await poll(5, 0.09, 0.2);
  for (let n = 6; n <= 8; n++) await poll(n);
  assert.deepEqual(track.writes, [64_000, 32_000]);
  await poll(9, 0.03); // Hysteresis band interrupts recovery.
  for (let n = 10; n <= 27; n++) await poll(n);
  assert.deepEqual(track.writes, [64_000, 32_000, 48_000, 72_000, 108_000, 128_000]);
  assert.equal(transport.getAudioQuality().targetBitrateBps, 128_000);
  assert.deepEqual(room.micEnabledCalls, []);
  assert.deepEqual(screen.writes, []);
});

test("downlink loss, isolated spikes, idle packets, gaps and loss without RTT inflation cannot cut speech", async () => {
  const { transport, room, track, poll } = voiceCall();
  await transport.connect(voiceJoin);
  const other = microphoneTrack();
  other.report = makeStatsReport([{ type: "inbound-rtp", kind: "audio", packetsLost: 70, packetsReceived: 30 }]);
  room.localParticipant.audioTrackPublications.set("other", { track: other, source: "screen_share_audio" });
  assert.equal((await poll(1)).packet_loss_ratio, 0.7);
  await poll(2, 0.12, 0.2);
  await poll(3);
  await poll(4, 0.2);
  await poll(5, 0.2);
  await poll(6, 0.2, 0.2);
  await poll(7, 0.2, 0.2, 901);
  await poll(8, Number.NaN, 0.4);
  await poll(9);
  await poll(10, 0.1, 0.2);
  await poll(20, 0.1, 0.2);
  assert.deepEqual(track.writes, []);
});

test("speech floor, stricter SDK limits, music and Hi-Res opt-out", async () => {
  for (const mode of ["speech", "music", "hires", "low"]) {
    const { transport, track, poll } = voiceCall(mode === "low" ? 12_000 : 48_000);
    await transport.setAudioQuality({ hiResAudioEnabled: mode === "hires" });
    await transport.connect({ ...voiceJoin,
      audio_profile: mode === "music" ? "music_hifi" : mode === "low" ? "low_bandwidth" : "voice" });
    await poll(1);
    for (let n = 2; n <= 9; n++) await poll(n, 0.1, 0.15);
    for (let n = 10; n <= 25; n++) await poll(n);
    assert.deepEqual(track.writes, mode === "speech" ? [24_000, 16_000, 24_000, 36_000, 48_000] : [], mode);
  }
});

test("in-flight QoS reads are shared and discarded across mic lifecycle changes", async () => {
  for (const change of ["mute", "deafen", "reconnect", "sender", "room"]) {
    const { transport, room, track, poll } = voiceCall();
    await transport.connect(voiceJoin);
    await poll(1);
    await poll(2, 0.12, 0.2);
    let release!: (report: RTCStatsReportLike) => void;
    const pending = new Promise<RTCStatsReportLike>(resolve => { release = resolve; });
    track.getRTCStatsReport = () => pending;
    const old = transport.collectMediaQoS();
    assert.equal(transport.collectMediaQoS(), old);
    const replacement = microphoneTrack();
    if (change === "mute") await transport.setMuted(true);
    if (change === "deafen") await transport.setDeafened(true);
    if (change === "reconnect") { room.emit("reconnecting"); room.emit("reconnected"); }
    if (change === "sender") track.sender = replacement.sender;
    if (change === "room") await transport.connect({ ...voiceJoin, room_name: "next" });
    release(feedback(3, 0.12, 0.2));
    await old;
    assert.deepEqual(track.writes, [], change);
    assert.deepEqual(replacement.writes, [], change);
    assert.ok(!room.micEnabledCalls.includes(true));
  }
});

test("failed stats reads and rejected sender writes keep the session usable", async () => {
  const { transport, room, track, poll } = voiceCall();
  const other = microphoneTrack();
  other.getRTCStatsReport = async () => { throw new Error("gone"); };
  room.localParticipant.audioTrackPublications.set("other", { track: other, source: "screen_share_audio" });
  await transport.connect(voiceJoin);
  const apply = track.sender.setParameters;
  track.sender.setParameters = async () => { throw new Error("unsupported"); };
  await poll(1);
  await poll(2, 0.12, 0.2);
  await poll(3, 0.12, 0.2);
  track.sender.setParameters = apply;
  await poll(4, 0.12, 0.2);
  await poll(5, 0.12, 0.2);
  assert.deepEqual(track.writes, [64_000]);
  assert.equal(transport.getSnapshot().connection_state.status, "connected");
  assert.deepEqual(room.micEnabledCalls, []);
});

test("a user ceiling change during a pending cut takes precedence without overlapping writes", async () => {
  const { transport, room, track, poll } = voiceCall();
  await transport.connect(voiceJoin);
  const apply = track.sender.setParameters;
  let begin!: () => void;
  let finish!: () => void;
  const started = new Promise<void>(resolve => { begin = resolve; });
  const gate = new Promise<void>(resolve => { finish = resolve; });
  let pending = 0;
  track.sender.setParameters = async params => {
    pending++;
    begin();
    await gate;
    await apply(params);
    pending--;
  };
  await poll(1);
  await poll(2, 0.12, 0.2);
  const cut = poll(3, 0.12, 0.2);
  await started;
  const edit = transport.setAudioQuality({ targetBitrateBps: 32_000 });
  assert.equal(pending, 1);
  finish();
  await Promise.all([cut, edit]);
  assert.deepEqual(track.writes, [64_000, 32_000]);
  assert.deepEqual(room.micEnabledCalls, []);
});

test("the first publish after a muted edit does not permanently cap later user changes", async () => {
  const { transport, track } = voiceCall(32_000);
  await transport.connect(voiceJoin);
  await transport.setMuted(true);
  await transport.setAudioQuality({ targetBitrateBps: 32_000 });
  await transport.setMuted(false);
  await transport.setAudioQuality({ targetBitrateBps: 96_000 });
  assert.deepEqual(track.writes, [96_000]);
});

test("a pending quality change cannot re-enable a muted or superseded room", async () => {
  for (const switchRoom of [true, false]) {
    const room = new FakeRoom();
    const transport = new LiveKitWebVoiceTransport({ roomFactory: { createRoom: () => room } });
    await transport.connect(voiceJoin);
    const edit = transport.setAudioQuality({ hiResAudioEnabled: true });
    if (switchRoom) await transport.connect({ ...voiceJoin, room_name: "new" });
    else await transport.setMuted(true);
    await edit;
    assert.ok(!room.micEnabledCalls.includes(true));
  }
});

test("low-bandwidth microphone defaults do not change screen-share audio", async () => {
  const room: LiveKitRoomLike = new FakeRoom();
  let audioPreset;
  room.localParticipant!.setScreenShareEnabled = async (_enabled, _capture, options) => {
    audioPreset = options?.audioPreset;
  };
  const transport = new LiveKitWebVoiceTransport({ roomFactory: { createRoom: () => room } });
  await transport.connect({ ...voiceJoin, audio_profile: "low_bandwidth" });
  await transport.setScreenShareEnabled(true, { includeAudio: true });
  assert.deepEqual(audioPreset, { maxBitrate: 128_000 });
});
