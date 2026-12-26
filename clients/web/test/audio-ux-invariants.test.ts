import assert from "node:assert/strict";
import { test } from "node:test";

import {
  LiveKitWebVoiceTransport,
  resolveLocalSpeakingState,
} from "../src/index.ts";
import type {
  AudioProfilePreset,
  LiveKitEventHandler,
  LiveKitRoomFactory,
  LiveKitRoomLike,
  LocalSpeakingStateInput,
} from "../src/index.ts";
import type { WebVoiceJoinParams } from "../src/session.ts";
import {
  AUDIO_MIXER_LEASE,
  MumboWebClientController,
  PREFERENCES_AUDIO_LEASE,
} from "../src/app/client-controller.ts";
import {
  LocalMicPreviewController,
  VadHysteresisGate,
  computeRmsAndPeak,
} from "../src/app/local-mic-preview.ts";
import type {
  MicPreviewAnalyserLike,
  MicPreviewAudioContextLike,
  MicPreviewNodeLike,
  MicPreviewStreamLike,
} from "../src/app/local-mic-preview.ts";
import {
  DEFAULT_MIXER_TRACKS,
  clampSilenceHoldMs,
  clampVadThresholds,
  computeMixerTrackDisplayLevel,
} from "../src/app/state.ts";

class FakeTransportRoom implements LiveKitRoomLike {
  isRecording = false;
  localParticipant = {
    identity: "alice",
    setMicrophoneEnabled: async () => undefined,
  };
  private readonly handlers = new Map<string, Set<LiveKitEventHandler>>();

  async connect(): Promise<void> {}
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
    for (const handler of set) handler(...args);
  }
}

function makeRoomFactory(): { factory: LiveKitRoomFactory; getRoom: () => FakeTransportRoom | null } {
  let lastRoom: FakeTransportRoom | null = null;
  return {
    factory: {
      createRoom() {
        lastRoom = new FakeTransportRoom();
        return lastRoom;
      },
    },
    getRoom: () => lastRoom,
  };
}

function baseSpeakingInput(
  overrides: Partial<LocalSpeakingStateInput> = {},
): LocalSpeakingStateInput {
  return {
    connectionStatus: "connected",
    isMicrophoneEnabled: true,
    isChannelUplinkPaused: false,
    loopbackMode: "off",
    isLocallyMuted: false,
    isLocallyDeafened: false,
    isServerMuted: false,
    isServerDeafened: false,
    transmitMode: "vad",
    isPttActive: false,
    isProcessorActive: true,
    isGateOpen: true,
    ...overrides,
  };
}

function makeFakeMicEnv() {
  const callOrder: string[] = [];
  let gumCalls = 0;
  let lastConstraints: MediaStreamConstraints | null = null;
  let tracksStopped = 0;
  let ctxClosed = 0;
  let sourceDisconnected = 0;
  let analyserDisconnected = 0;
  let connectedToDestination = false;
  let pendingGumResolve: ((s: MicPreviewStreamLike) => void) | null = null;
  let deferGum = false;
  let gumError: Error | null = null;
  let intervalCallback: (() => void) | null = null;
  let samples = new Float32Array(new ArrayBuffer(512 * 4));
  let currentNowMs = 1000;

  const destinationSentinel = { kind: "destination" };

  const createStream = (): MicPreviewStreamLike => ({
    getTracks: () => [
      {
        stop() {
          tracksStopped += 1;
          callOrder.push("track.stop");
        },
      },
    ],
  });

  const deps = {
    getUserMedia: (constraints: MediaStreamConstraints) => {
      gumCalls += 1;
      lastConstraints = constraints;
      callOrder.push("getUserMedia");
      if (gumError) return Promise.reject(gumError);
      if (deferGum) {
        return new Promise<MicPreviewStreamLike>((resolve) => {
          pendingGumResolve = resolve;
        });
      }
      return Promise.resolve(createStream());
    },
    enumerateDevices: async () => [
      { deviceId: "mic-1", label: "Studio USB Mic", kind: "audioinput" },
      { deviceId: "spk-1", label: "Studio Headphones", kind: "audiooutput" },
    ],
    createAudioContext: (): MicPreviewAudioContextLike => {
      const source: MicPreviewNodeLike = {
        connect(dest) {
          if (dest === destinationSentinel) connectedToDestination = true;
          return dest;
        },
        disconnect() {
          sourceDisconnected += 1;
        },
      };
      const analyser: MicPreviewAnalyserLike = {
        fftSize: 512,
        connect(dest) {
          if (dest === destinationSentinel) connectedToDestination = true;
          return dest;
        },
        disconnect() {
          analyserDisconnected += 1;
        },
        getFloatTimeDomainData(target) {
          target.set(samples.subarray(0, target.length));
        },
      };
      return {
        state: "running",
        createMediaStreamSource: () => source,
        createAnalyser: () => analyser,
        close: async () => {
          ctxClosed += 1;
        },
      };
    },
    setIntervalFn: (fn: () => void) => {
      intervalCallback = fn;
      return 1 as unknown as ReturnType<typeof setInterval>;
    },
    clearIntervalFn: () => {
      intervalCallback = null;
    },
    nowMs: () => currentNowMs,
  };

  return {
    deps,
    callOrder,
    stats: () => ({
      gumCalls,
      lastConstraints,
      tracksStopped,
      ctxClosed,
      sourceDisconnected,
      analyserDisconnected,
      connectedToDestination,
    }),
    setDeferGum: (v: boolean) => {
      deferGum = v;
    },
    resolvePendingGum: () => {
      const fn = pendingGumResolve;
      pendingGumResolve = null;
      fn?.(createStream());
    },
    setGumError: (err: Error | null) => {
      gumError = err;
    },
    setSamples: (amplitude: number) => {
      const buf = new Float32Array(new ArrayBuffer(512 * 4));
      buf.fill(amplitude);
      samples = buf;
    },
    setNowMs: (ms: number) => {
      currentNowMs = ms;
    },
    tickMeter: () => intervalCallback?.(),
  };
}

async function flushMicrotasks(): Promise<void> {
  for (let i = 0; i < 6; i += 1) {
    await Promise.resolve();
  }
}

test("resolveLocalSpeakingState strictly mirrors Apple MumboLocalTalkingStateResolver", () => {
  assert.equal(resolveLocalSpeakingState(baseSpeakingInput()), true);

  // Connection & mic/uplink/loopback guards
  assert.equal(resolveLocalSpeakingState(baseSpeakingInput({ connectionStatus: "disconnected" })), false);
  assert.equal(resolveLocalSpeakingState(baseSpeakingInput({ connectionStatus: "connecting" })), false);
  assert.equal(resolveLocalSpeakingState(baseSpeakingInput({ connectionStatus: "failed" })), false);
  assert.equal(resolveLocalSpeakingState(baseSpeakingInput({ isMicrophoneEnabled: false })), false);
  assert.equal(resolveLocalSpeakingState(baseSpeakingInput({ isChannelUplinkPaused: true })), false);
  assert.equal(resolveLocalSpeakingState(baseSpeakingInput({ loopbackMode: "local" })), false);
  assert.equal(resolveLocalSpeakingState(baseSpeakingInput({ loopbackMode: "server" })), false);

  // Mute & deafen guards
  assert.equal(resolveLocalSpeakingState(baseSpeakingInput({ isLocallyMuted: true })), false);
  assert.equal(resolveLocalSpeakingState(baseSpeakingInput({ isLocallyDeafened: true })), false);
  assert.equal(resolveLocalSpeakingState(baseSpeakingInput({ isServerMuted: true })), false);
  assert.equal(resolveLocalSpeakingState(baseSpeakingInput({ isServerDeafened: true })), false);

  // VAD mode requires processor active AND post-VAD gate open
  assert.equal(resolveLocalSpeakingState(baseSpeakingInput({ isGateOpen: false })), false);
  assert.equal(resolveLocalSpeakingState(baseSpeakingInput({ isProcessorActive: false })), false);

  // PTT mode requires PTT active AND processor active AND gate open
  assert.equal(
    resolveLocalSpeakingState(baseSpeakingInput({ transmitMode: "ptt", isPttActive: false, isGateOpen: true })),
    false,
  );
  assert.equal(
    resolveLocalSpeakingState(baseSpeakingInput({ transmitMode: "ptt", isPttActive: true, isGateOpen: false })),
    false,
  );
  assert.equal(
    resolveLocalSpeakingState(baseSpeakingInput({ transmitMode: "ptt", isPttActive: true, isGateOpen: true })),
    true,
  );

  // Continuous mode follows processor gate when active, otherwise falls back to enabled+unmuted
  assert.equal(
    resolveLocalSpeakingState(baseSpeakingInput({ transmitMode: "continuous", isProcessorActive: true, isGateOpen: false })),
    false,
  );
  assert.equal(
    resolveLocalSpeakingState(baseSpeakingInput({ transmitMode: "continuous", isProcessorActive: false, isGateOpen: false })),
    true,
  );
});

test("LiveKitWebVoiceTransport suppresses lagged local activeSpeakersChanged when post-VAD gate is closed", async () => {
  const { factory, getRoom } = makeRoomFactory();
  const transport = new LiveKitWebVoiceTransport({ roomFactory: factory });

  await transport.connect({
    url: "wss://rtc.example.test",
    token: "test-token",
    channel_id: "lobby",
    room_name: "mumbo-lobby",
    identity: "alice",
    display_name: "Alice",
  });

  // Server claims both alice (local) and bob (remote) are speaking while alice's gate is closed.
  getRoom()!.emit("activeSpeakersChanged", [{ identity: "alice" }, { identity: "bob" }]);
  let ext = transport.getExtendedSnapshot();
  assert.equal(ext.is_local_speaking, false);
  assert.deepEqual(ext.active_speaker_identities, ["bob"]);

  // Opening the post-VAD gate allows alice to light up.
  assert.equal(transport.setLocalAudioGateState({ isGateOpen: true }), true);
  ext = transport.getExtendedSnapshot();
  assert.equal(ext.is_local_speaking, true);
  assert.deepEqual(ext.active_speaker_identities, ["bob", "alice"]);

  // Entering local loopback immediately clears local speaking even with stale server speaker list.
  assert.equal(transport.setLocalAudioGateState({ loopbackMode: "local" }), false);
  ext = transport.getExtendedSnapshot();
  assert.equal(ext.is_local_speaking, false);
  assert.deepEqual(ext.active_speaker_identities, ["bob"]);

  // Restoring loopback off + muting also suppresses local speaking and closes gate.
  transport.setLocalAudioGateState({ loopbackMode: "off" });
  await transport.setMuted(true);
  ext = transport.getExtendedSnapshot();
  assert.equal(ext.is_local_speaking, false);
  assert.deepEqual(ext.active_speaker_identities, ["bob"]);

  await transport.disconnect();
});

test("computeRmsAndPeak and VadHysteresisGate apply gain soft-limiting and silence hold", () => {
  assert.deepEqual(computeRmsAndPeak([0.5, -0.5], 0), { rms: 0, peak: 0, level: 0 });
  const unity = computeRmsAndPeak([0.2, -0.2], 1.0);
  assert.equal(unity.rms, 0.2);
  assert.equal(unity.peak, 0.2);
  assert.ok(unity.level > 0.3 && unity.level <= 1.0);

  const boosted = computeRmsAndPeak([0.8, -0.8], 2.0);
  assert.ok(boosted.peak <= 1.0 && boosted.level <= 1.0);

  const gate = new VadHysteresisGate();
  assert.equal(gate.evaluate(0.2, 0, 0.08, 0.25, 120), false);
  assert.equal(gate.evaluate(0.3, 10, 0.08, 0.25, 120), true);
  assert.equal(gate.evaluate(0.15, 50, 0.08, 0.25, 120), true);
  assert.equal(gate.evaluate(0.02, 100, 0.08, 0.25, 120), true);
  assert.equal(gate.evaluate(0.02, 180, 0.08, 0.25, 120), false);
});

test("LocalMicPreviewController enforces ref-counting, zero destination playback, and async teardown safety", async () => {
  const env = makeFakeMicEnv();
  const controller = new LocalMicPreviewController(env.deps);

  // Cold start: mic strictly closed.
  assert.equal(controller.getLeaseCount(), 0);
  assert.equal(controller.getState().status, "idle");
  assert.equal(env.stats().gumCalls, 0);

  // First lease starts capture; second lease reuses the same capture.
  const releasePrefs = controller.acquire(PREFERENCES_AUDIO_LEASE);
  const releaseMixer = controller.acquire(AUDIO_MIXER_LEASE);
  await flushMicrotasks();

  assert.equal(controller.getLeaseCount(), 2);
  assert.equal(controller.getState().status, "active");
  assert.equal(env.stats().gumCalls, 1);
  assert.equal(env.stats().connectedToDestination, false);
  assert.equal(controller.getState().inputDevices.length, 1);

  // Live level polling updates VAD gate.
  env.setSamples(0.4);
  env.setNowMs(2000);
  env.tickMeter();
  assert.equal(controller.getState().gateOpen, true);
  assert.ok(controller.getState().level > 0.5);

  // Device switch restarts capture with exact deviceId constraint.
  await controller.setInputDeviceId("mic-1");
  await flushMicrotasks();
  assert.equal(env.stats().gumCalls, 2);
  assert.deepEqual(env.stats().lastConstraints, {
    audio: { deviceId: { exact: "mic-1" } },
    video: false,
  });

  // Releasing one lease keeps capture active; idempotent double-release does not decrement twice.
  releasePrefs();
  releasePrefs();
  assert.equal(controller.getLeaseCount(), 1);
  assert.equal(controller.getState().status, "active");

  // Releasing last lease stops tracks, disconnects nodes, closes context.
  const prevStopped = env.stats().tracksStopped;
  const prevClosed = env.stats().ctxClosed;
  releaseMixer();
  await flushMicrotasks();
  assert.equal(controller.getLeaseCount(), 0);
  assert.equal(controller.getState().status, "idle");
  assert.equal(env.stats().tracksStopped, prevStopped + 1);
  assert.equal(env.stats().ctxClosed, prevClosed + 1);
  assert.ok(env.stats().sourceDisconnected >= 1);
  assert.ok(env.stats().analyserDisconnected >= 1);

  // Async getUserMedia resolving after release immediately stops leaked tracks.
  env.setDeferGum(true);
  const stoppedBeforeRace = env.stats().tracksStopped;
  const releaseRace = controller.acquire("race");
  await flushMicrotasks();
  releaseRace();
  env.resolvePendingGum();
  await flushMicrotasks();
  assert.equal(env.stats().tracksStopped, stoppedBeforeRace + 1);
  assert.equal(controller.getState().status, "idle");

  // Permission denied surfaces graceful non-blocking denied status.
  env.setDeferGum(false);
  const deniedErr = new Error("Permission denied");
  deniedErr.name = "NotAllowedError";
  env.setGumError(deniedErr);
  controller.acquire("perm-test");
  await flushMicrotasks();
  assert.equal(controller.getState().status, "denied");
  assert.match(controller.getState().permissionError ?? "", /denied/i);

  controller.dispose();
});

test("MumboWebClientController coordinates unified Preferences, standalone Mixer, and voice join handoff", async () => {
  const { factory, getRoom } = makeRoomFactory();
  const transport = new LiveKitWebVoiceTransport({ roomFactory: factory });
  const env = makeFakeMicEnv();
  const preview = new LocalMicPreviewController(env.deps);
  const joins: WebVoiceJoinParams[] = [];
  const preset: AudioProfilePreset = {
    profile: "low_bandwidth",
    max_bitrate_bps: 12_000,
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

  const origConnect = transport.connect.bind(transport);
  transport.connect = async (params) => {
    joins.push(params);
    return origConnect(params);
  };

  const fetchMock: typeof fetch = async (input) => {
    const url = String(input);
    if (url.endsWith("/healthz")) return new Response(JSON.stringify({ status: "ok" }), { status: 200 });
    if (url.endsWith("/api/v1/server")) {
      return new Response(
        JSON.stringify({
          name: "Test Server",
          version: "0.1.0",
          protocol_version: "1",
          livekit_url: "wss://rtc.example.test",
          root_channel_id: "root",
          channel_count: 1,
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/api/v1/channels")) {
      return new Response(
        JSON.stringify({
          channels: [
            {
              id: "root",
              parent_id: null,
              name: "Lobby",
              description: "",
              position: 0,
              max_users: 0,
              room_name: "mumbo-lobby",
              created_at: "2026-12-25T00:00:00Z",
            },
          ],
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/api/v1/presence")) {
      return new Response(JSON.stringify({ participants: [] }), { status: 200 });
    }
    if (url.endsWith("/api/v1/channels/root/token")) {
      return new Response(
        JSON.stringify({
          url: "wss://rtc.example.test",
          token: "tok",
          channel_id: "root",
          room_name: "mumbo-lobby",
          identity: "alice",
          display_name: "Alice",
          audio_profile: preset.profile,
          audio_preset: preset,
          expires_at: "2026-12-25T01:00:00Z",
        }),
        { status: 200 },
      );
    }
    return new Response("not found", { status: 404 });
  };

  const controller = new MumboWebClientController({
    transport,
    roomFactory: factory,
    fetchImpl: fetchMock,
    localMicPreview: preview,
  });

  // Cold start keeps mic strictly closed and on channels page with preferences closed.
  assert.equal(controller.getState().workspacePage, "channels");
  assert.equal(controller.getState().preferencesOpen, false);
  assert.equal(env.stats().gumCalls, 0);

  // Opening Preferences -> General keeps mic closed.
  controller.openPreferences("general");
  await flushMicrotasks();
  assert.equal(preview.getLeaseCount(), 0);
  assert.equal(env.stats().gumCalls, 0);

  // Switching to Audio tab starts local mic preview.
  controller.setPreferencesTab("audio");
  await flushMicrotasks();
  assert.equal(preview.getLeaseCount(), 1);
  assert.equal(env.stats().gumCalls, 1);

  // Opening standalone Audio Mixer holds a second lease while closing Preferences keeps mic active.
  controller.toggleMixerPage();
  assert.equal(controller.getState().workspacePage, "mixer");
  assert.equal(preview.getLeaseCount(), 2);

  controller.closePreferences();
  await flushMicrotasks();
  assert.equal(preview.getLeaseCount(), 1);
  assert.equal(preview.getState().status, "active");

  // Audio prefs and mixer track controls update deterministically.
  controller.setVadThresholds(0.12, 0.12);
  assert.deepEqual(
    {
      lower: controller.getState().audioPrefs.vadLowerThreshold,
      upper: controller.getState().audioPrefs.vadUpperThreshold,
    },
    { lower: 0.12, upper: 0.14 },
  );
  controller.setVadSilenceHoldMs(123);
  assert.equal(controller.getState().audioPrefs.vadSilenceHoldMs, 120);
  controller.setInputGain(1.01);
  assert.equal(controller.getState().audioPrefs.inputGain, 1.0);

  assert.deepEqual(
    controller.getState().mixerTracks.map((t) => t.badge),
    ["IN", "MON", "M1", "M2"],
  );
  controller.selectMixerTrack("mon");
  controller.updateMixerTrack("mon", { gain: 1.5, muted: true, bypassed: true });
  const monTrack = controller.getState().mixerTracks.find((t) => t.id === "mon")!;
  assert.equal(monTrack.gain, 1.5);
  assert.equal(monTrack.muted, true);
  assert.equal(monTrack.bypassed, true);
  controller.resetMixerTracks();
  assert.equal(controller.getState().mixerTracks[1].gain, DEFAULT_MIXER_TRACKS[1].gain);
  assert.equal(controller.getState().mixerTracks[1].muted, false);

  // Connect to server and join voice: preview MUST be suspended before transport.connect.
  controller.setDisplayName("Alice");
  controller.setIdentity("alice");
  await controller.connectToServer("http://127.0.0.1:8080");
  await controller.joinChannel("root");
  assert.equal(controller.getState().localMicPreview.status, "suspended");
  assert.ok(env.stats().tracksStopped >= 1);
  assert.equal(joins.length, 1);
  assert.equal(joins[0].audio_profile, preset.profile);
  assert.deepEqual(joins[0].audio_preset, preset);
  assert.equal("expires_at" in joins[0], false);
  assert.equal(transport.getAudioPublishDefaults().audioPreset.maxBitrate, 12_000);

  // Post-VAD speaking state guard on controller.
  getRoom()!.emit("activeSpeakersChanged", [{ identity: "alice" }, { identity: "bob" }]);
  assert.equal(controller.getState().isLocalSpeaking, false);
  assert.deepEqual(controller.getState().activeSpeakerIds, ["bob"]);

  controller.setLocalAudioGateState({ isGateOpen: true });
  assert.equal(controller.getState().isLocalSpeaking, true);
  assert.deepEqual(controller.getState().activeSpeakerIds, ["bob", "alice"]);

  await controller.setTransmitMode("ptt");
  assert.equal(controller.getState().isLocalSpeaking, false);
  await controller.setPttPressed(true);
  controller.setLocalAudioGateState({ isGateOpen: true });
  assert.equal(controller.getState().isLocalSpeaking, true);

  controller.dispose();
});

test("clampVadThresholds, clampSilenceHoldMs, and computeMixerTrackDisplayLevel invariants", () => {
  assert.deepEqual(clampVadThresholds(0.8, 0.5), { lower: 0.8, upper: 0.82 });
  assert.deepEqual(clampVadThresholds(-1, 2), { lower: 0, upper: 1 });
  assert.equal(clampSilenceHoldMs(-50), 0);
  assert.equal(clampSilenceHoldMs(500), 300);
  assert.equal(clampSilenceHoldMs(136), 140);

  assert.equal(computeMixerTrackDisplayLevel({ gain: 1.5, muted: true, bypassed: false }, 0.5), 0);
  assert.equal(computeMixerTrackDisplayLevel({ gain: 1.5, muted: false, bypassed: true }, 0.4), 0.4);
  assert.equal(computeMixerTrackDisplayLevel({ gain: 1.5, muted: false, bypassed: false }, 0.4), 0.6);
});

test("MumboWebClientController forwards audio quality preferences and falls back when a saved device disappears", async () => {
  const { factory } = makeRoomFactory();
  const transport = new LiveKitWebVoiceTransport({ roomFactory: factory });
  const env = makeFakeMicEnv();
  const preview = new LocalMicPreviewController(env.deps);
  const store = new Map<string, string>();
  const storage = {
    getItem: (k: string) => store.get(k) ?? null,
    setItem: (k: string, v: string) => {
      store.set(k, v);
    },
  };

  const controller = new MumboWebClientController({
    transport,
    roomFactory: factory,
    localMicPreview: preview,
    storage,
  });

  // Defaults match Apple benchmark.
  assert.equal(controller.getState().audioPrefs.audioBitrateBps, 128_000);
  assert.equal(controller.getState().audioPrefs.hiResAudioEnabled, false);
  assert.equal(controller.getState().audioPrefs.autoGainControlEnabled, true);
  assert.equal(controller.getState().audioPrefs.vadLowerThreshold, 0.25);
  assert.equal(controller.getState().audioPrefs.vadUpperThreshold, 0.5);

  controller.setAudioBitrateBps(256_000);
  controller.setHiResAudioEnabled(true);
  assert.equal(transport.getAudioQuality().targetBitrateBps, 256_000);
  assert.equal(transport.getAudioQuality().hiResAudioEnabled, true);
  assert.equal(transport.getAudioPublishDefaults().dtx, false);
  assert.equal(transport.getAudioPublishDefaults().stereo, true);
  assert.equal(transport.getAudioPublishDefaults().postVadAgcEnabled, false);

  controller.setHiResAudioEnabled(false);
  controller.setAutoGainControlEnabled(false);
  assert.equal(transport.getAudioPublishDefaults().postVadAgcEnabled, false);
  assert.equal(transport.getAudioCaptureDefaults().autoGainControl, false);

  // Saved missing device falls back to System Default (null) after device enumeration.
  await controller.setInputDeviceId("missing-usb-mic");
  assert.equal(controller.getState().audioPrefs.inputDeviceId, "missing-usb-mic");
  await controller.refreshAudioDevices();
  assert.equal(controller.getState().audioPrefs.inputDeviceId, null);

  controller.dispose();
});

test("LocalMicPreviewController supports zero-uplink muted-call monitor and tears down cleanly on unmute", async () => {
  const env = makeFakeMicEnv();
  const preview = new LocalMicPreviewController(env.deps);

  const release = preview.acquire(PREFERENCES_AUDIO_LEASE);
  await flushMicrotasks();
  assert.equal(preview.getState().active, true);
  assert.equal(env.stats().connectedToDestination, false);

  // Joining a voice call suspends local preview.
  await preview.suspendForVoiceCall();
  assert.equal(preview.getState().status, "suspended");
  assert.equal(preview.getState().active, false);

  // Allowing muted monitor while Preferences -> Audio is open starts zero-uplink preview.
  await preview.setMutedMonitorAllowed(true);
  await flushMicrotasks();
  assert.equal(preview.getState().status, "active");
  assert.equal(preview.getState().active, true);
  assert.equal(preview.isMutedMonitorActive(), true);
  assert.equal(env.stats().connectedToDestination, false, "Muted local monitor must NEVER connect to AudioContext.destination");

  // Sample polling reports live input level.
  env.setSamples(0.25);
  env.tickMeter();
  assert.ok(preview.getState().level > 0, "Muted local monitor must surface live local input level");

  // Unmuting disables muted monitor and tears down capture cleanly.
  await preview.setMutedMonitorAllowed(false);
  assert.equal(preview.getState().status, "suspended");
  assert.equal(preview.getState().active, false);
  assert.equal(preview.isMutedMonitorActive(), false);
  assert.equal(env.stats().tracksStopped >= 2, true);

  release();
  preview.dispose();
});
