import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

import {
  AudioMixSubscriptionRouter,
  AudioSubscriptionReconcileState,
  LiveKitWebVoiceTransport,
  MumboAPIClient,
  MumboAPIError,
  RemoteTrackAudioMixer,
  clampAudioMixVolume,
  isValidAudioMixSpeakerKey,
  normalizeTokenAudioMixConfig,
} from "../src/index.ts";
import type {
  AudioMixPreferences,
  AudioMixTransportEvent,
  LiveKitEventHandler,
  LiveKitParticipantLike,
  LiveKitRemoteAudioTrackLike,
  LiveKitRoomFactory,
  LiveKitRoomLike,
  LiveKitTrackLike,
  LiveKitTrackPublicationLike,
  TokenAudioMixConfig,
  UpdateAudioMixPreferencesRequest,
  WebAudioContextLike,
  WebAudioNodeLike,
} from "../src/index.ts";
import { AudioMixCoordinator } from "../src/app/audio-mix-coordinator.ts";
import type {
  AudioMixServerSync,
  AudioMixTimerScheduler,
} from "../src/app/audio-mix-coordinator.ts";
import { MumboWebClientController } from "../src/app/client-controller.ts";
import {
  AUDIO_MIX_UI_COPY,
  SERVER_MIX_VOLUME_MAX,
  buildParticipantMapByChannel,
  formatDownlinkAudioStats,
  loadPersistedParticipantAudioMap,
  remoteUserMixerTrackId,
  resolveDownlinkAudioPickerState,
  resolvePerUserAudioMixControlState,
  savePersistedParticipantAudioMap,
  snapParticipantVolumeGain,
  snapVolumeGain,
} from "../src/app/state.ts";

const TEST_DIR = dirname(fileURLToPath(import.meta.url));
const WEB_ROOT = join(TEST_DIR, "..");

async function flushMicrotasks(rounds = 8): Promise<void> {
  for (let i = 0; i < rounds; i += 1) {
    await Promise.resolve();
  }
}

async function waitForCondition(
  predicate: () => boolean,
  description: string,
  maxTurns = 100,
): Promise<void> {
  for (let turn = 0; turn < maxTurns; turn += 1) {
    if (predicate()) return;
    await new Promise<void>((resolve) => setImmediate(resolve));
    await flushMicrotasks(4);
  }
  assert.equal(predicate(), true, `Timed out waiting for condition: ${description}`);
}

class FakeScheduler implements AudioMixTimerScheduler {
  private nextId = 1;
  private nowMs = 0;
  private readonly tasks = new Map<number, { dueMs: number; fn: () => void }>();

  get pendingCount(): number {
    return this.tasks.size;
  }

  setTimeout(fn: () => void, delayMs: number): unknown {
    const id = this.nextId++;
    this.tasks.set(id, { dueMs: this.nowMs + Math.max(0, delayMs), fn });
    return id;
  }

  clearTimeout(handle: unknown): void {
    this.tasks.delete(handle as number);
  }

  async advanceBy(ms: number): Promise<void> {
    const target = this.nowMs + Math.max(0, ms);
    while (true) {
      let nextEntry: [number, { dueMs: number; fn: () => void }] | null = null;
      for (const entry of this.tasks.entries()) {
        if (entry[1].dueMs <= target) {
          if (!nextEntry || entry[1].dueMs < nextEntry[1].dueMs) {
            nextEntry = entry;
          }
        }
      }
      if (!nextEntry) break;
      const [id, task] = nextEntry;
      this.tasks.delete(id);
      this.nowMs = task.dueMs;
      task.fn();
      await flushMicrotasks();
    }
    this.nowMs = target;
    await flushMicrotasks();
  }
}

class FakeGainNode implements WebAudioNodeLike {
  gain = { value: 1 };
  disconnectCalls = 0;
  connect(dest: unknown): unknown {
    return dest;
  }
  disconnect(): void {
    this.disconnectCalls += 1;
  }
}

function makeFakeAudioContext() {
  const gains: FakeGainNode[] = [];
  const ctx: WebAudioContextLike = {
    createGain() {
      const node = new FakeGainNode();
      gains.push(node);
      return node;
    },
  };
  return { ctx, gains };
}

class FakeRemoteAudioTrack implements LiveKitRemoteAudioTrackLike {
  readonly sid: string;
  readonly name: string;
  readonly kind = "audio";
  readonly source: string;
  plugins: WebAudioNodeLike[] = [];
  volumes: number[] = [];
  detachCalls = 0;

  constructor(sid: string, name: string, source = "microphone") {
    this.sid = sid;
    this.name = name;
    this.source = source;
  }

  setWebAudioPlugins(plugins: WebAudioNodeLike[]): void {
    this.plugins = [...plugins];
  }

  setVolume(volume: number): void {
    this.volumes.push(volume);
  }

  detach(): HTMLMediaElement[] {
    this.detachCalls += 1;
    return [];
  }
}

class FakePublication implements LiveKitTrackPublicationLike {
  trackSid: string;
  trackName: string;
  kind: string;
  source: string;
  isSubscribed: boolean;
  track?: FakeRemoteAudioTrack;
  subscribeCalls: boolean[] = [];
  private readonly onSetSubscribed?: (subscribed: boolean, pub: FakePublication) => void | Promise<void>;

  constructor(options: {
    trackSid: string;
    trackName: string;
    kind?: string;
    source?: string;
    isSubscribed?: boolean;
    track?: FakeRemoteAudioTrack;
    onSetSubscribed?: (subscribed: boolean, pub: FakePublication) => void | Promise<void>;
  }) {
    this.trackSid = options.trackSid;
    this.trackName = options.trackName;
    this.kind = options.kind ?? "audio";
    this.source = options.source ?? "microphone";
    this.isSubscribed = options.isSubscribed ?? false;
    this.track = options.track;
    this.onSetSubscribed = options.onSetSubscribed;
  }

  async setSubscribed(subscribed: boolean): Promise<void> {
    this.subscribeCalls.push(subscribed);
    this.isSubscribed = subscribed;
    if (this.onSetSubscribed) {
      await this.onSetSubscribed(subscribed, this);
    }
  }
}

class FakeAudioMixRoom implements LiveKitRoomLike {
  isRecording = false;
  connectCalls = 0;
  disconnectCalls = 0;
  lastConnectOptions: { autoSubscribe?: boolean } | undefined;
  localParticipant = {
    identity: "alice",
    setMicrophoneEnabled: async () => undefined,
  };
  remoteParticipants = new Map<string, LiveKitParticipantLike>();
  audioAttachGuard:
    | ((
        track: LiveKitTrackLike,
        publication: LiveKitTrackPublicationLike,
        participant: LiveKitParticipantLike,
      ) => boolean)
    | null = null;
  private readonly handlers = new Map<string, Set<LiveKitEventHandler>>();

  async connect(
    _url: string,
    _token: string,
    options?: { autoSubscribe?: boolean },
  ): Promise<void> {
    this.connectCalls += 1;
    this.lastConnectOptions = options;
  }

  async disconnect(): Promise<void> {
    this.disconnectCalls += 1;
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

  setAudioTrackAttachGuard(
    guard:
      | ((
          track: LiveKitTrackLike,
          publication: LiveKitTrackPublicationLike,
          participant: LiveKitParticipantLike,
        ) => boolean)
      | null,
  ): void {
    this.audioAttachGuard = guard;
  }

  emit(event: string, ...args: unknown[]): void {
    const set = this.handlers.get(event);
    if (!set) return;
    for (const handler of set) handler(...args);
  }
}

function makeRoomFactory() {
  const rooms: FakeAudioMixRoom[] = [];
  const factory: LiveKitRoomFactory = {
    createRoom() {
      const room = new FakeAudioMixRoom();
      rooms.push(room);
      return room;
    },
  };
  return {
    factory,
    rooms,
    latest: () => rooms[rooms.length - 1] ?? null,
  };
}

function makeMemoryStorage() {
  const map = new Map<string, string>();
  return {
    map,
    getItem: (k: string) => map.get(k) ?? null,
    setItem: (k: string, v: string) => {
      map.set(k, v);
    },
    removeItem: (k: string) => {
      map.delete(k);
    },
  };
}

function makePrefsResponse(
  overrides: Partial<AudioMixPreferences> = {},
): AudioMixPreferences {
  return {
    channel_id: "ch-1",
    room_name: "mumbo-ch-1",
    listener_identity: "alice",
    mode: "mixed",
    reason: "default",
    mixer_identity: "mumbo-mixer",
    mix_track_name: "mumbo-mix:alice",
    sample_rate_hz: 48_000,
    channels: 2,
    speakers: {},
    revision: 1,
    applied_revision: 1,
    sync_state: "applied",
    ...overrides,
  };
}

test("MumboAPIClient decodes ServerInfo capabilities, JoinTokenResponse audio_mix, sends explicit preferred_audio_mix_mode, and redacts tokens on audio-mix API errors", async () => {
  const capturedRequests: Array<{
    method: string;
    url: string;
    auth: string | null;
    cacheControl: string | null;
    body: unknown;
  }> = [];
  const secretJwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhbGljZSJ9.secretSigToken123";

  const fetchImpl: typeof fetch = async (input, init) => {
    const url = String(input);
    const headers = new Headers(init?.headers);
    const body = typeof init?.body === "string" ? JSON.parse(init.body) : undefined;
    capturedRequests.push({
      method: init?.method ?? "GET",
      url,
      auth: headers.get("Authorization"),
      cacheControl: headers.get("Cache-Control"),
      body,
    });

    if (url.endsWith("/api/v1/server")) {
      return new Response(
        JSON.stringify({
          name: "Mix Server",
          version: "1.0.0",
          protocol_version: "1",
          root_channel_id: "root",
          channel_count: 1,
          capabilities: {
            server_audio_mix: true,
            default_downlink_audio_mode: "mixed",
          },
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/api/v1/channels/ch-1/token")) {
      return new Response(
        JSON.stringify({
          url: "wss://rtc.example.test",
          token: secretJwt,
          channel_id: "ch-1",
          room_name: "mumbo-ch-1",
          identity: "alice",
          display_name: "Alice",
          expires_at: "2027-01-01T00:00:00Z",
          audio_mix: {
            mode: body?.preferred_audio_mix_mode === "direct" ? "direct" : "mixed",
            reason: body?.preferred_audio_mix_mode === "direct" ? "client_override" : "default",
            mixer_identity: "mumbo-mixer",
            mix_track_name: "mumbo-mix:alice",
            sample_rate_hz: 48000,
            channels: 2,
          },
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/api/v1/channels/ch-1/token/refresh")) {
      return new Response(
        JSON.stringify({
          url: "wss://rtc.example.test",
          token: secretJwt,
          channel_id: "ch-1",
          room_name: "mumbo-ch-1",
          identity: "alice",
          display_name: "Alice",
          expires_at: "2027-01-01T01:00:00Z",
          audio_mix: {
            mode: "direct",
            reason: "client_override",
            mixer_identity: "mumbo-mixer",
            mix_track_name: "mumbo-mix:alice",
            sample_rate_hz: 48000,
            channels: 2,
          },
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/api/v1/channels/ch-1/audio-mix/preferences")) {
      if (init?.method === "GET") {
        return new Response(JSON.stringify(makePrefsResponse({ revision: 3, applied_revision: 3 })), {
          status: 200,
        });
      }
      if (init?.method === "PUT") {
        return new Response(
          JSON.stringify(
            makePrefsResponse({
              mode: body?.mode ?? "mixed",
              speakers: body?.speakers ?? {},
              revision: 4,
              applied_revision: 4,
            }),
          ),
          { status: 200 },
        );
      }
      if (init?.method === "DELETE") {
        return new Response(JSON.stringify(makePrefsResponse({ revision: 5, applied_revision: 5 })), {
          status: 200,
        });
      }
    }
    if (url.endsWith("/api/v1/channels/ch-err/audio-mix/preferences")) {
      return new Response(
        JSON.stringify({
          error: {
            code: "unauthorized",
            message: `Rejected Bearer ${secretJwt} token=${secretJwt}`,
          },
        }),
        { status: 401 },
      );
    }
    if (url.endsWith("/api/v1/channels/ch-err/token/refresh")) {
      return new Response(
        JSON.stringify({
          error: {
            code: "unauthorized",
            message: `Refresh rejected auth=${init?.headers ? new Headers(init.headers).get("Authorization") : ""} prev=${body?.previous_token} pw=${body?.password}`,
          },
        }),
        { status: 401 },
      );
    }
    return new Response("not found", { status: 404 });
  };

  const api = new MumboAPIClient("http://127.0.0.1:8080", fetchImpl);

  const info = await api.getServerInfo();
  assert.deepEqual(info.capabilities, {
    server_audio_mix: true,
    default_downlink_audio_mode: "mixed",
  });

  const tokMixed = await api.requestJoinToken("ch-1", {
    identity: "alice",
    display_name: "Alice",
    preferred_audio_mix_mode: "mixed",
  });
  assert.equal(tokMixed.audio_mix?.mode, "mixed");
  assert.equal(tokMixed.audio_mix?.mix_track_name, "mumbo-mix:alice");
  assert.equal(tokMixed.audio_mix?.sample_rate_hz, 48_000);
  assert.equal(tokMixed.audio_mix?.channels, 2);
  assert.deepEqual(capturedRequests[1].body, {
    identity: "alice",
    display_name: "Alice",
    preferred_audio_mix_mode: "mixed",
  });

  const tokDirect = await api.requestJoinToken("ch-1", {
    identity: "alice",
    display_name: "Alice",
    preferred_audio_mix_mode: "direct",
  });
  assert.equal(tokDirect.audio_mix?.mode, "direct");
  assert.equal(tokDirect.audio_mix?.reason, "client_override");

  const accountAccessToken = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ1c3JfYWxpY2UifQ.accountAccessSecret456";
  // Guest token refresh: identity + previous_token in body, NO Authorization Bearer header!
  const tokRefreshedGuest = await api.refreshJoinToken("ch-1", {
    identity: "alice",
    display_name: "Alice",
    previous_token: secretJwt,
    preferred_audio_mix_mode: "direct",
  });
  assert.equal(tokRefreshedGuest.audio_mix?.mode, "direct");
  assert.equal(capturedRequests[3].auth, null);
  assert.deepEqual(capturedRequests[3].body, {
    identity: "alice",
    display_name: "Alice",
    previous_token: secretJwt,
    preferred_audio_mix_mode: "direct",
  });

  // Signed-in account token refresh: account access_token in Bearer, prior join JWT strictly in previous_token!
  const tokRefreshedAccount = await api.refreshJoinToken(
    "ch-1",
    {
      identity: "usr_alice",
      display_name: "Alice",
      previous_token: secretJwt,
      preferred_audio_mix_mode: "mixed",
    },
    accountAccessToken,
  );
  assert.equal(tokRefreshedAccount.audio_mix?.mode, "direct");
  assert.equal(capturedRequests[4].auth, `Bearer ${accountAccessToken}`);
  assert.deepEqual(capturedRequests[4].body, {
    identity: "usr_alice",
    display_name: "Alice",
    previous_token: secretJwt,
    preferred_audio_mix_mode: "mixed",
  });

  // GET / PUT / DELETE /audio-mix/preferences
  const got = await api.getAudioMixPreferences("ch-1", secretJwt);
  assert.equal(got.revision, 3);
  assert.equal(capturedRequests[5].auth, `Bearer ${secretJwt}`);
  assert.equal(capturedRequests[5].cacheControl, "no-store");

  const put = await api.putAudioMixPreferences(
    "ch-1",
    { mode: "mixed", speakers: { bob: { volume: 2.8, muted: false, split: true } } },
    secretJwt,
  );
  assert.equal(put.revision, 4);
  assert.equal(put.speakers.bob.volume, 2.8);
  assert.equal(put.speakers.bob.split, true);

  const del = await api.deleteAudioMixPreferences("ch-1", secretJwt);
  assert.equal(del.revision, 5);

  // Validation: reject reserved mumbo-mixer speaker key & clamp bounds
  await assert.rejects(
    api.putAudioMixPreferences(
      "ch-1",
      { speakers: { "mumbo-mixer": { volume: 1, muted: false, split: true } } },
      secretJwt,
    ),
    (err: unknown) => err instanceof MumboAPIError && err.code === "invalid_audio_mix_preference",
  );
  assert.equal(isValidAudioMixSpeakerKey("mumbo-mixer"), false);
  assert.equal(isValidAudioMixSpeakerKey("MUMBO-MIXER"), false);
  assert.equal(isValidAudioMixSpeakerKey(" bob"), false);
  assert.equal(isValidAudioMixSpeakerKey("bob"), true);
  assert.equal(clampAudioMixVolume(3.5), 3.0);
  assert.equal(clampAudioMixVolume(-0.2), 0.0);

  // Unknown mode tolerantly decodes to direct
  const unknownAudioMix = normalizeTokenAudioMixConfig(
    { mode: "future_spatial_mode", reason: "custom_reason" },
    "alice",
  );
  assert.equal(unknownAudioMix?.mode, "direct");
  assert.equal(unknownAudioMix?.reason, "custom_reason");
  assert.equal(unknownAudioMix?.mix_track_name, "mumbo-mix:alice");

  // Error redaction: raw bearer JWT never leaks
  await assert.rejects(
    api.getAudioMixPreferences("ch-err", secretJwt),
    (err: unknown) => {
      assert.ok(err instanceof MumboAPIError);
      assert.equal(err.message.includes(secretJwt), false);
      assert.equal(err.message.includes("secretSigToken123"), false);
      return true;
    },
  );

  // Error redaction on refreshJoinToken: bearerToken, previous_token, and channel password never leak
  const refreshChannelPassword = "ultraSecretRoomPassword987";
  await assert.rejects(
    api.refreshJoinToken(
      "ch-err",
      {
        identity: "usr_alice",
        previous_token: secretJwt,
        password: refreshChannelPassword,
        preferred_audio_mix_mode: "mixed",
      },
      accountAccessToken,
    ),
    (err: unknown) => {
      assert.ok(err instanceof MumboAPIError);
      assert.equal(err.message.includes(accountAccessToken), false);
      assert.equal(err.message.includes("accountAccessSecret456"), false);
      assert.equal(err.message.includes(secretJwt), false);
      assert.equal(err.message.includes("secretSigToken123"), false);
      assert.equal(err.message.includes(refreshChannelPassword), false);
      return true;
    },
  );
});

test("AudioMixSubscriptionRouter enforces ruling #1861 identity-first ordering, mixer exclusion, stream isolation, and TrackUnpublished vs TrackUnsubscribed distinction", () => {
  const router = new AudioMixSubscriptionRouter({
    mode: "mixed",
    reason: "default",
    mixerIdentity: "mumbo-mixer",
    mixTrackName: "mumbo-mix:alice",
    subscribedRawIdentities: new Set(["bob"]),
    locallyRoutedIdentities: new Set(["bob"]),
    subscribeMixTrack: true,
    muteMixTrackPlayout: false,
  });

  // Ruling #1861: mumbo-mixer publishes mumbo-mix:<L> with TrackSource::Microphone.
  // Identity check MUST run BEFORE source / stream / human checks.
  assert.equal(
    router.shouldSubscribeAudio({
      participantIdentity: "mumbo-mixer",
      trackName: "mumbo-mix:alice",
      kind: "audio",
      source: "microphone",
      isStreamAudio: false,
      roomScope: "primary",
    }),
    true,
  );
  // Even if misclassified as stream audio, identity-first blocks another listener's mix track!
  assert.equal(
    router.shouldSubscribeAudio({
      participantIdentity: "mumbo-mixer",
      trackName: "mumbo-mix:carol",
      kind: "audio",
      source: "microphone",
      isStreamAudio: true,
      isWatchedStream: true,
      roomScope: "primary",
    }),
    false,
  );
  // Never subscribe mix track on isolated secondary stream room
  assert.equal(
    router.shouldSubscribeAudio({
      participantIdentity: "mumbo-mixer",
      trackName: "mumbo-mix:alice",
      kind: "audio",
      source: "microphone",
      roomScope: "stream",
    }),
    false,
  );

  // Split human speaker subscribed; non-split human speaker NOT subscribed
  assert.equal(
    router.shouldSubscribeAudio({
      participantIdentity: "bob",
      trackName: "microphone",
      kind: "audio",
      source: "microphone",
      roomScope: "primary",
    }),
    true,
  );
  assert.equal(
    router.shouldSubscribeAudio({
      participantIdentity: "carol",
      trackName: "microphone",
      kind: "audio",
      source: "microphone",
      roomScope: "primary",
    }),
    false,
  );

  // Watched stream audio subscribed; unwatched stream audio NOT subscribed
  assert.equal(
    router.shouldSubscribeAudio({
      participantIdentity: "dave",
      kind: "audio",
      source: "screen_share_audio",
      isStreamAudio: true,
      isWatchedStream: true,
      roomScope: "stream",
    }),
    true,
  );
  assert.equal(
    router.shouldSubscribeAudio({
      participantIdentity: "dave",
      kind: "audio",
      source: "screen_share_audio",
      isStreamAudio: true,
      isWatchedStream: false,
      roomScope: "primary",
    }),
    false,
  );

  // Volume route classification
  assert.deepEqual(router.resolveVolumeRoute("mumbo-mixer", false), {
    kind: "server_mix_track",
    mutedForTransition: false,
  });
  assert.equal(router.shouldApplyLocalPlayoutUpdate("bob"), true);
  assert.equal(router.shouldApplyLocalPlayoutUpdate("carol"), false);

  // Filter mumbo-mixer strictly out of visible participants & active speakers
  const visible = router.filterVisibleParticipants([
    { identity: "mumbo-mixer", hidden: false },
    { identity: "alice", hidden: false },
    { identity: "ghost", hidden: true },
  ]);
  assert.deepEqual(visible.map((p) => p.identity), ["alice"]);
  assert.deepEqual(
    router.filterVisibleSpeakerIdentities(["mumbo-mixer", "bob", "carol"]),
    ["bob", "carol"],
  );

  // Distinguish TrackUnpublished vs TrackUnsubscribed & same-name replacement guard
  assert.equal(
    router.shouldEmitTrackUnsubscribedEvent({
      isUnpublish: false,
      isCurrentlySubscribed: true, // stale delayed unsubscribe after rapid re-subscribe
      hasSubscribedReplacementTrack: false,
    }),
    false,
  );
  assert.equal(
    router.shouldEmitTrackUnsubscribedEvent({
      isUnpublish: true,
      isCurrentlySubscribed: true,
      hasSubscribedReplacementTrack: false,
    }),
    true,
  );
  assert.equal(
    router.shouldEmitTrackUnsubscribedEvent({
      isUnpublish: true,
      isCurrentlySubscribed: false,
      hasSubscribedReplacementTrack: true, // replacement SID already subscribed
    }),
    false,
  );

  // Reconciliation mute hold generation guard
  const reconcile = new AudioSubscriptionReconcileState();
  const gen1 = reconcile.beginReconciliation(true);
  assert.equal(reconcile.holdMixTrackMuted, true);
  const gen2 = reconcile.beginReconciliation(true);
  reconcile.finishReconciliation(gen1); // stale gen ignored
  assert.equal(reconcile.holdMixTrackMuted, true);
  reconcile.finishReconciliation(gen2);
  assert.equal(reconcile.holdMixTrackMuted, false);
  reconcile.beginReconciliation(true);
  reconcile.reset();
  assert.equal(reconcile.holdMixTrackMuted, false);
});

test("LiveKitWebVoiceTransport gates TrackSubscribed playback, keeps autoSubscribe:false, preserves ActiveSpeakersChanged without raw tracks, pre-mutes before unsubscribe, and isolates rapid unsubscribe races", async () => {
  const { factory, latest } = makeRoomFactory();
  const fakeAudio = makeFakeAudioContext();
  const transport = new LiveKitWebVoiceTransport({
    roomFactory: factory,
    audioContextFactory: () => fakeAudio.ctx,
  });

  const events: string[] = [];
  transport.subscribeAudioMixEvents((ev) => {
    events.push(`${ev.type}:${"trackName" in ev ? ev.trackName : "identity" in ev ? ev.identity : ""}`);
  });

  const tokenMix: TokenAudioMixConfig = {
    mode: "mixed",
    reason: "default",
    mixer_identity: "mumbo-mixer",
    mix_track_name: "mumbo-mix:alice",
    sample_rate_hz: 48_000,
    channels: 2,
  };

  await transport.connect({
    url: "wss://rtc.example.test",
    token: "tok-1",
    channel_id: "ch-1",
    room_name: "mumbo-ch-1",
    identity: "alice",
    display_name: "Alice",
    audio_mix: tokenMix,
  });

  const room = latest()!;
  assert.deepEqual(room.lastConnectOptions, { autoSubscribe: false });

  // Publish mumbo-mix:alice (with source: microphone!), mumbo-mix:other, bob mic, and carol mic
  const mixAlicePub = new FakePublication({
    trackSid: "TR_MIX_ALICE",
    trackName: "mumbo-mix:alice",
    source: "microphone",
  });
  const mixOtherPub = new FakePublication({
    trackSid: "TR_MIX_OTHER",
    trackName: "mumbo-mix:carol",
    source: "microphone",
  });
  const bobPub = new FakePublication({
    trackSid: "TR_BOB",
    trackName: "microphone",
    source: "microphone",
  });
  const carolPub = new FakePublication({
    trackSid: "TR_CAROL",
    trackName: "microphone",
    source: "microphone",
  });

  room.emit("trackPublished", mixAlicePub, { identity: "mumbo-mixer" });
  room.emit("trackPublished", mixOtherPub, { identity: "mumbo-mixer" });
  room.emit("trackPublished", bobPub, { identity: "bob" });
  room.emit("trackPublished", carolPub, { identity: "carol" });

  // ONLY mumbo-mix:alice subscribed!
  assert.deepEqual(mixAlicePub.subscribeCalls, [true]);
  assert.deepEqual(mixOtherPub.subscribeCalls, []);
  assert.deepEqual(bobPub.subscribeCalls, []);
  assert.deepEqual(carolPub.subscribeCalls, []);

  // Browser attach guard rejects mumbo-mix:other and non-split bob mic, allows mumbo-mix:alice
  const mixAliceTrack = new FakeRemoteAudioTrack("TR_MIX_ALICE", "mumbo-mix:alice", "microphone");
  const mixOtherTrack = new FakeRemoteAudioTrack("TR_MIX_OTHER", "mumbo-mix:carol", "microphone");
  const bobTrack = new FakeRemoteAudioTrack("TR_BOB", "microphone", "microphone");

  assert.equal(
    room.audioAttachGuard!(mixAliceTrack, mixAlicePub, { identity: "mumbo-mixer" }),
    true,
  );
  assert.equal(
    room.audioAttachGuard!(mixOtherTrack, mixOtherPub, { identity: "mumbo-mixer" }),
    false,
  );
  assert.equal(room.audioAttachGuard!(bobTrack, bobPub, { identity: "bob" }), false);

  // Racing unwanted TrackSubscribed is immediately muted, detached, unsubscribed, and NOT added to mixer
  room.emit("trackSubscribed", mixOtherTrack, mixOtherPub, { identity: "mumbo-mixer" });
  room.emit("trackSubscribed", bobTrack, bobPub, { identity: "bob" });
  assert.equal(mixOtherTrack.volumes[0], 0);
  assert.equal(mixOtherTrack.detachCalls, 1);
  assert.deepEqual(mixOtherPub.subscribeCalls, [false]);
  assert.equal(bobTrack.volumes[0], 0);
  assert.equal(bobTrack.detachCalls, 1);
  assert.deepEqual(bobPub.subscribeCalls, [false]);
  assert.equal(transport.mixerInstance.activeCount, 0);

  // Legitimate mumbo-mix:alice track attaches cleanly
  mixAlicePub.track = mixAliceTrack;
  room.emit("trackSubscribed", mixAliceTrack, mixAlicePub, { identity: "mumbo-mixer" });
  assert.equal(transport.mixerInstance.activeCount, 1);
  assert.equal(transport.getAudioMixTelemetry().mixTrackSubscribed, true);
  assert.equal(transport.getAudioMixTelemetry().subscribedMixTrackCount, 1);

  // SFU ActiveSpeakersChanged works for unsubscribed remote speakers while excluding mumbo-mixer!
  room.emit("activeSpeakersChanged", [
    { identity: "mumbo-mixer" },
    { identity: "bob" },
    { identity: "carol" },
  ]);
  assert.deepEqual(transport.getExtendedSnapshot().active_speaker_identities, ["bob", "carol"]);

  // Stale delayed TrackUnsubscribed while pub.isSubscribed === true must NOT clear healthy mix track!
  mixAlicePub.isSubscribed = true;
  const eventsBeforeStale = events.length;
  room.emit("trackUnsubscribed", mixAliceTrack, mixAlicePub, { identity: "mumbo-mixer" });
  assert.equal(transport.getAudioMixTelemetry().mixTrackSubscribed, true);
  assert.equal(events.length, eventsBeforeStale);

  // Same-name replacement track (new SID) protects against old SID unpublish clearing healthy mix track!
  const mixAliceReplacementTrack = new FakeRemoteAudioTrack(
    "TR_MIX_ALICE_V2",
    "mumbo-mix:alice",
    "microphone",
  );
  const mixAliceReplacementPub = new FakePublication({
    trackSid: "TR_MIX_ALICE_V2",
    trackName: "mumbo-mix:alice",
    source: "microphone",
    isSubscribed: true,
    track: mixAliceReplacementTrack,
  });
  room.emit("trackSubscribed", mixAliceReplacementTrack, mixAliceReplacementPub, {
    identity: "mumbo-mixer",
  });
  mixAlicePub.isSubscribed = false;
  const eventsBeforeOldUnpub = events.length;
  room.emit("trackUnpublished", mixAlicePub, { identity: "mumbo-mixer" });
  assert.equal(events.length, eventsBeforeOldUnpub);
  assert.equal(transport.getAudioMixTelemetry().mixTrackSubscribed, true);

  // Pre-mute BEFORE unsubscribe during mixed -> direct hot-switch (zero double-audio window)
  const order: string[] = [];
  mixAliceReplacementTrack.setVolume = (vol: number) => {
    order.push(`mix_vol:${vol}`);
  };
  mixAliceReplacementPub.setSubscribed = async (sub: boolean) => {
    order.push(`mix_sub:${sub}`);
    mixAliceReplacementPub.isSubscribed = sub;
  };
  bobPub.setSubscribed = async (sub: boolean) => {
    order.push(`bob_sub:${sub}`);
    bobPub.isSubscribed = sub;
  };

  await transport.applyDownlinkAudioRouting({
    mode: "direct",
    reason: "client_override",
    mixerIdentity: "mumbo-mixer",
    mixTrackName: "mumbo-mix:alice",
    subscribedRawIdentities: new Set(),
    locallyRoutedIdentities: new Set(["bob", "carol"]),
    locallyMutedForFoldIdentities: new Set(),
    subscribeMixTrack: false,
    muteMixTrackPlayout: false,
  });

  const muteIdx = order.indexOf("mix_vol:0");
  const unsubIdx = order.indexOf("mix_sub:false");
  const bobSubIdx = order.indexOf("bob_sub:true");
  assert.ok(muteIdx >= 0 && unsubIdx > muteIdx, `expected mute before unsub, got ${order.join(",")}`);
  assert.ok(bobSubIdx > unsubIdx, `expected unsub before raw sub, got ${order.join(",")}`);

  // Local RemoteTrackAudioMixer still clamps gain safely to [0, 2.0] even if server preference is 3.0!
  const mixer = new RemoteTrackAudioMixer({ audioContextFactory: () => fakeAudio.ctx });
  const localTrack = new FakeRemoteAudioTrack("TR_SAFE", "microphone");
  mixer.attach("TR_SAFE", "bob", localTrack);
  mixer.setParticipantMix("bob", { gain: 3.0 });
  assert.equal(fakeAudio.gains[fakeAudio.gains.length - 1].gain.value, 2.0);

  await transport.disconnect();
});

test("AudioMixCoordinator enforces anti-double-audio split/re-fold ordering, scoped single-speaker ACK timeout isolation, 50ms debounce, and live mixed <-> direct hot-switching", async () => {
  const scheduler = new FakeScheduler();
  const operations: string[] = [];
  let putCalls: Array<UpdateAudioMixPreferencesRequest> = [];
  let deleteCalls = 0;
  let nextPutMode: "immediate_ack" | "pending_ack" | "error" = "immediate_ack";
  let serverRevision = 0;
  let serverAppliedRevision = 0;

  const serverSync: AudioMixServerSync = {
    async getPreferences() {
      operations.push(`GET(applied=${serverAppliedRevision})`);
      return makePrefsResponse({
        revision: serverRevision,
        applied_revision: serverAppliedRevision,
        sync_state: serverAppliedRevision >= serverRevision ? "applied" : "pending",
      });
    },
    async putPreferences(_channelId, update) {
      putCalls.push(update);
      operations.push(`PUT(${JSON.stringify(update)})`);
      if (nextPutMode === "error") {
        throw new MumboAPIError(500, "internal_error", "temporary failure");
      }
      serverRevision += 1;
      if (nextPutMode === "immediate_ack") {
        serverAppliedRevision = serverRevision;
      }
      return makePrefsResponse({
        mode: update.mode ?? "mixed",
        reason: update.mode === "direct" ? "client_override" : "default",
        revision: serverRevision,
        applied_revision: serverAppliedRevision,
        sync_state: serverAppliedRevision >= serverRevision ? "applied" : "pending",
      });
    },
    async deletePreferences() {
      deleteCalls += 1;
      operations.push("DELETE");
      serverRevision += 1;
      serverAppliedRevision = serverRevision;
      return makePrefsResponse({
        revision: serverRevision,
        applied_revision: serverAppliedRevision,
        sync_state: "applied",
      });
    },
  };

  const coordinator = new AudioMixCoordinator({
    scheduler,
    serverSync,
    transportDriver: {
      applyDownlinkAudioRouting(directive) {
        operations.push(
          `ROUTE(mode=${directive.mode},mixSub=${directive.subscribeMixTrack},mixMute=${directive.muteMixTrackPlayout},raw=[${Array.from(directive.subscribedRawIdentities).sort().join(",")}])`,
        );
      },
      async prepareLocalFoldUnsubscribe(identity) {
        operations.push(`FOLD_UNSUB(${identity})`);
      },
    },
    volumeDebounceMs: 50,
    speakerAckTimeoutMs: 3_000,
    modeSwitchTimeoutMs: 3_000,
    ackPollIntervalMs: 50,
  });

  // 1. Join in Mixed mode
  coordinator.configureForChannelJoin({
    channelId: "ch-1",
    listenerIdentity: "alice",
    audioMix: {
      mode: "mixed",
      reason: "default",
      mixer_identity: "mumbo-mixer",
      mix_track_name: "mumbo-mix:alice",
      sample_rate_hz: 48_000,
      channels: 2,
    },
    isE2EE: false,
    serverSupportsAudioMix: true,
    userPreferredMode: "mixed",
    persistedManualSplits: [],
    persistedAudioPreferences: {},
    enabledPluginIdentities: [],
    initialRemoteIdentities: ["bob", "carol"],
  });
  coordinator.handleTransportEvent({
    type: "mix_track_subscribed",
    trackName: "mumbo-mix:alice",
    trackSid: "TR_MIX",
  });
  assert.equal(coordinator.getState().effectiveMode, "mixed");

  // 2. ~50ms debounce coalesces rapid volume updates (0.0..3.0 range) into one PUT
  putCalls = [];
  coordinator.setSpeakerVolume("bob", 1.2);
  coordinator.setSpeakerVolume("bob", 2.1);
  coordinator.setSpeakerVolume("bob", 2.85);
  await scheduler.advanceBy(40);
  assert.equal(putCalls.length, 0);
  await scheduler.advanceBy(15);
  assert.equal(putCalls.length, 1);
  assert.equal(putCalls[0].speakers?.bob?.volume, 2.85);

  // Resetting back to all defaults triggers DELETE after debounce
  coordinator.resetSpeakerAudio("bob");
  await scheduler.advanceBy(60);
  assert.equal(deleteCalls, 1);

  // 3. Anti-double-audio Split-out: PUT { split: true } -> stays unsubscribed until applied_revision >= revision!
  operations.length = 0;
  nextPutMode = "pending_ack";
  coordinator.setManualSplit("bob", true);
  await flushMicrotasks();
  assert.equal(coordinator.getSpeakerPhase("bob"), "split_requested");
  assert.equal(coordinator.getRouting().subscribedRawIdentities.has("bob"), false);

  // Server applies revision -> next poll advances Bob to raw_subscribing -> transport subscribes raw track
  serverAppliedRevision = serverRevision;
  await scheduler.advanceBy(60);
  assert.equal(coordinator.getSpeakerPhase("bob"), "raw_subscribing");
  assert.equal(coordinator.getRouting().subscribedRawIdentities.has("bob"), true);
  coordinator.handleTransportEvent({
    type: "raw_track_subscribed",
    identity: "bob",
    trackSid: "TR_BOB",
  });
  assert.equal(coordinator.getSpeakerPhase("bob"), "split");
  assert.deepEqual(coordinator.getState().splitIdentities, ["bob"]);

  // 4. Scoped single-speaker ACK timeout: Carol's split times out -> ONLY Carol fails; Bob stays split & room stays Mixed!
  nextPutMode = "pending_ack";
  coordinator.setManualSplit("carol", true);
  await flushMicrotasks();
  assert.equal(coordinator.getSpeakerPhase("carol"), "split_requested");
  assert.equal(coordinator.getRouting().subscribedRawIdentities.has("carol"), false);

  // Advance past 3s speaker timeout while serverAppliedRevision never catches up
  await scheduler.advanceBy(3_050);
  assert.equal(coordinator.getSpeakerPhase("carol"), "mixed");
  assert.equal(coordinator.getRouting().subscribedRawIdentities.has("carol"), false);
  assert.ok(coordinator.getState().failedSplitIdentities.carol);
  assert.equal(coordinator.getState().effectiveMode, "mixed");
  assert.equal(coordinator.getSpeakerPhase("bob"), "split");
  assert.equal(coordinator.getRouting().subscribedRawIdentities.has("bob"), true);

  // Clear Carol's manual split so later tests focus cleanly on Bob
  coordinator.setManualSplit("carol", false);

  // 5. Anti-double-audio Re-fold: FOLD_UNSUB(bob) MUST execute BEFORE PUT { split: false }!
  operations.length = 0;
  nextPutMode = "immediate_ack";
  coordinator.setManualSplit("bob", false);
  await flushMicrotasks();
  const foldUnsubIdx = operations.findIndex((op) => op === "FOLD_UNSUB(bob)");
  const foldPutIdx = operations.findIndex((op) => op.startsWith("PUT("));
  assert.ok(
    foldUnsubIdx >= 0 && foldPutIdx > foldUnsubIdx,
    `expected FOLD_UNSUB before PUT, got: ${operations.join(" -> ")}`,
  );
  assert.equal(coordinator.getSpeakerPhase("bob"), "mixed");

  // 6. Live in-room mixed -> direct -> mixed hot-switching preserving split speaker + grace timeout
  coordinator.setManualSplit("bob", true);
  await flushMicrotasks();
  coordinator.handleTransportEvent({ type: "raw_track_subscribed", identity: "bob", trackSid: "TR_BOB" });

  // mixed -> direct
  putCalls = [];
  coordinator.requestModeSwitch("direct");
  await flushMicrotasks();
  assert.equal(coordinator.getState().effectiveMode, "direct");
  assert.equal(coordinator.getState().reason, "client_override");
  assert.equal(coordinator.getRouting().subscribeMixTrack, false);
  assert.equal(putCalls[0]?.mode, "direct");
  assert.equal(putCalls[0]?.speakers?.bob?.split, true);

  // direct -> mixed grace timeout stays cleanly in direct without dropping audio
  nextPutMode = "pending_ack";
  coordinator.requestModeSwitch("mixed");
  await flushMicrotasks();
  assert.equal(coordinator.getState().isModeSwitchInFlight, true);
  assert.equal(coordinator.getState().effectiveMode, "direct");
  assert.equal(coordinator.getRouting().subscribeMixTrack, true);
  assert.equal(coordinator.getRouting().muteMixTrackPlayout, true);
  await scheduler.advanceBy(3_050);
  assert.equal(coordinator.getState().isModeSwitchInFlight, false);
  assert.equal(coordinator.getState().effectiveMode, "direct");
  assert.equal(coordinator.getState().reason, "client_override");

  // direct -> mixed succeeds once BOTH applied_revision >= revision AND mumbo-mix:alice subscribed
  nextPutMode = "immediate_ack";
  coordinator.requestModeSwitch("mixed");
  await flushMicrotasks();
  assert.equal(coordinator.getState().isModeSwitchInFlight, true);
  assert.equal(coordinator.getState().effectiveMode, "direct"); // still waiting for mix track subscribe
  coordinator.handleTransportEvent({
    type: "mix_track_subscribed",
    trackName: "mumbo-mix:alice",
    trackSid: "TR_MIX_2",
  });
  assert.equal(coordinator.getState().isModeSwitchInFlight, false);
  assert.equal(coordinator.getState().effectiveMode, "mixed");
  assert.equal(coordinator.getRouting().muteMixTrackPlayout, false);
  assert.deepEqual(coordinator.getState().splitIdentities, ["bob"]);

  // Disconnect cancels every pending timer
  coordinator.setSpeakerVolume("carol", 1.8);
  assert.ok(scheduler.pendingCount > 0);
  coordinator.handleRoomDisconnected();
  assert.equal(scheduler.pendingCount, 0);
});

test("MumboWebClientController wires explicit preferred_audio_mix_mode (dynamic on create/refresh), persisted per-(server, user) split hydration on join/late-join, FX auto-split/re-fold, E2EE & mixer fallback, and timer cancellation", async () => {
  const scheduler = new FakeScheduler();
  const storage = makeMemoryStorage();
  const { factory, rooms, latest } = makeRoomFactory();
  const fakeAudio = makeFakeAudioContext();
  const transport = new LiveKitWebVoiceTransport({
    roomFactory: factory,
    audioContextFactory: () => fakeAudio.ctx,
  });

  // Pre-persist per-(server, remote_user) manual split & 250% volume for Bob
  savePersistedParticipantAudioMap(
    "http://127.0.0.1:8080",
    {
      bob: { gain: 2.5, muted: false, split: true },
      carol: { gain: 1.8, muted: false, split: true },
    },
    storage,
  );

  const tokenBodies: Array<Record<string, unknown>> = [];
  const refreshRequests: Array<{ auth: string | null; body: Record<string, unknown> }> = [];
  const prefPuts: Array<{ channelId: string; body: UpdateAudioMixPreferencesRequest }> = [];
  let rev = 0;

  const fetchImpl: typeof fetch = async (input, init) => {
    const url = String(input);
    const body = typeof init?.body === "string" ? JSON.parse(init.body) : undefined;
    if (url.endsWith("/healthz")) {
      return new Response(JSON.stringify({ status: "ok" }), { status: 200 });
    }
    if (url.endsWith("/api/v1/server")) {
      return new Response(
        JSON.stringify({
          name: "Mix Server",
          version: "1.0.0",
          protocol_version: "1",
          root_channel_id: "ch-1",
          channel_count: 2,
          capabilities: {
            server_audio_mix: true,
            default_downlink_audio_mode: "mixed",
          },
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/api/v1/channels")) {
      return new Response(
        JSON.stringify({
          channels: [
            {
              id: "ch-1",
              parent_id: null,
              name: "Lobby",
              description: "",
              position: 0,
              max_users: 0,
              room_name: "mumbo-ch-1",
              created_at: "2027-01-01T00:00:00Z",
            },
            {
              id: "ch-e2ee",
              parent_id: null,
              name: "Secret",
              description: "",
              position: 1,
              max_users: 0,
              room_name: "mumbo-ch-e2ee",
              e2ee_enabled: true,
              e2ee_mode: "sframe_shared_key",
              created_at: "2027-01-01T00:00:00Z",
            },
          ],
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/api/v1/presence")) {
      return new Response(
        JSON.stringify({
          participants: [
            {
              identity: "mumbo-mixer",
              display_name: "Mixer",
              channel_id: "ch-1",
              room_name: "mumbo-ch-1",
              is_muted: false,
              joined_at: "2027-01-01T00:00:00Z",
            },
            {
              identity: "bob",
              display_name: "Bob",
              channel_id: "ch-1",
              room_name: "mumbo-ch-1",
              is_muted: false,
              joined_at: "2027-01-01T00:00:00Z",
            },
          ],
        }),
        { status: 200 },
      );
    }
    if (url.includes("/token/refresh")) {
      const headers = new Headers(init?.headers);
      refreshRequests.push({ auth: headers.get("Authorization"), body: body ?? {} });
      const mode = body?.preferred_audio_mix_mode === "direct" ? "direct" : "mixed";
      return new Response(
        JSON.stringify({
          url: "wss://rtc.example.test",
          token: "refreshed-join-jwt",
          channel_id: "ch-1",
          room_name: "mumbo-ch-1",
          identity: "alice",
          display_name: "Alice",
          expires_at: "2027-01-01T02:00:00Z",
          audio_mix: {
            mode,
            reason: mode === "direct" ? "client_override" : "default",
            mixer_identity: "mumbo-mixer",
            mix_track_name: "mumbo-mix:alice",
            sample_rate_hz: 48_000,
            channels: 2,
          },
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/api/v1/channels/ch-1/token")) {
      tokenBodies.push(body ?? {});
      const mode = body?.preferred_audio_mix_mode === "direct" ? "direct" : "mixed";
      return new Response(
        JSON.stringify({
          url: "wss://rtc.example.test",
          token: "join-jwt-ch1",
          channel_id: "ch-1",
          room_name: "mumbo-ch-1",
          identity: "alice",
          display_name: "Alice",
          expires_at: "2027-01-01T01:00:00Z",
          audio_mix: {
            mode,
            reason: mode === "direct" ? "client_override" : "default",
            mixer_identity: "mumbo-mixer",
            mix_track_name: "mumbo-mix:alice",
            sample_rate_hz: 48_000,
            channels: 2,
          },
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/api/v1/channels/ch-e2ee/token")) {
      tokenBodies.push(body ?? {});
      return new Response(
        JSON.stringify({
          url: "wss://rtc.example.test",
          token: "join-jwt-e2ee",
          channel_id: "ch-e2ee",
          room_name: "mumbo-ch-e2ee",
          identity: "alice",
          display_name: "Alice",
          e2ee_enabled: true,
          e2ee_mode: "sframe_shared_key",
          expires_at: "2027-01-01T01:00:00Z",
          audio_mix: {
            mode: "direct",
            reason: "e2ee",
            mixer_identity: "mumbo-mixer",
            mix_track_name: "mumbo-mix:alice",
            sample_rate_hz: 48_000,
            channels: 2,
          },
        }),
        { status: 200 },
      );
    }
    if (url.includes("/audio-mix/preferences")) {
      const match = url.match(/\/channels\/([^/]+)\/audio-mix\/preferences/);
      const channelId = match?.[1] ?? "ch-1";
      if (init?.method === "PUT") {
        prefPuts.push({ channelId, body });
        rev += 1;
        return new Response(
          JSON.stringify(
            makePrefsResponse({
              channel_id: channelId,
              mode: body?.mode ?? "mixed",
              reason: body?.mode === "direct" ? "client_override" : "default",
              speakers: body?.speakers ?? {},
              revision: rev,
              applied_revision: rev,
              sync_state: "applied",
            }),
          ),
          { status: 200 },
        );
      }
      return new Response(
        JSON.stringify(makePrefsResponse({ channel_id: channelId, revision: rev, applied_revision: rev })),
        { status: 200 },
      );
    }
    if (url.includes("/messages") || url.includes("/live") || url.includes("/read-cursors")) {
      return new Response(JSON.stringify({ messages: [], has_more: false, streams: [], read_cursors: [] }), {
        status: 200,
      });
    }
    return new Response("not found", { status: 404 });
  };

  const controller = new MumboWebClientController({
    transport,
    roomFactory: factory,
    fetchImpl,
    storage,
    audioMixTiming: { scheduler },
  });

  try {
    controller.setDisplayName("Alice");
    controller.setIdentity("alice");
    await controller.connectToServer("http://127.0.0.1:8080");

    // mumbo-mixer filtered strictly out of state.participants
    assert.deepEqual(
      controller.getState().participants.map((p) => p.identity),
      ["bob"],
    );
    // Persisted per-(server, user) preferences loaded cleanly
    assert.equal(controller.getState().participantAudio.bob?.gain, 2.5);
    assert.equal(controller.getState().participantAudio.bob?.split, true);

    // Join channel -> explicit preferred_audio_mix_mode: "mixed" sent, persisted Bob hydrated & split!
    await controller.joinChannel("ch-1");
    await waitForCondition(
      () => controller.getState().audioMix.splitIdentities.includes("bob"),
      "persisted Bob split ACK after join",
    );
    assert.equal(tokenBodies[0].preferred_audio_mix_mode, "mixed");
    assert.equal(controller.getState().audioMix.effectiveMode, "mixed");
    assert.equal(prefPuts.some((p) => p.body.speakers?.bob?.split === true && p.body.speakers?.bob?.volume === 2.5), true);

    // Late-join hydration: Carol (persisted split) joins room later -> automatically hydrated & split!
    const room = latest()!;
    room.emit("participantConnected", { identity: "carol" });
    await waitForCondition(
      () => controller.getState().audioMix.splitIdentities.includes("carol"),
      "late-joining Carol persisted split ACK",
    );
    assert.equal(prefPuts.some((p) => p.body.speakers?.carol?.split === true), true);

    // Auto-split on enabled remoteUser:<id> FX & auto re-fold when cleared
    const plugin = controller.addRemoteUserFx("dave", "de_esser");
    assert.ok(plugin);
    await waitForCondition(
      () => controller.getState().audioMix.splitIdentities.includes("dave"),
      "Dave auto-split on enabled local FX",
    );
    assert.equal(controller.getState().participantAudio.dave?.hasLocalFx, true);

    // Removing last enabled plugin auto re-folds Dave (manual split is off)
    controller.removeRemoteUserFx("dave", plugin.id);
    await waitForCondition(
      () => !controller.getState().audioMix.splitIdentities.includes("dave"),
      "Dave auto re-fold after removing local FX",
    );
    assert.equal(controller.getState().participantAudio.dave?.hasLocalFx, undefined);

    // Live in-room switch to Direct -> zero reconnect (same room count!), dynamic token refresh uses latest "direct" mode!
    const roomCountBeforeSwitch = rooms.length;
    controller.setDownlinkAudioMode("direct");
    await waitForCondition(
      () => controller.getState().audioMix.effectiveMode === "direct",
      "live in-room switch to direct",
    );
    assert.equal(rooms.length, roomCountBeforeSwitch);
    assert.equal(controller.getState().audioMix.reason, "client_override");

    // Guest token refresh must send identity + previous_token + preferred_audio_mix_mode,
    // and MUST NOT place the LiveKit join JWT in Authorization: Bearer.
    await controller.refreshActiveJoinToken();
    assert.equal(refreshRequests.length, 1);
    assert.equal(refreshRequests[0].auth, null);
    assert.deepEqual(refreshRequests[0].body, {
      identity: "alice",
      display_name: "Alice",
      previous_token: "join-jwt-ch1",
      preferred_audio_mix_mode: "direct",
    });

    // Switch back to Mixed in-room, then simulate mumbo-mixer disconnect -> room falls back to Direct (mixer_unavailable)!
    controller.setDownlinkAudioMode("mixed");
    await waitForCondition(
      () => prefPuts.some((p) => p.body.mode === "mixed"),
      "live switch PUT mode=mixed",
    );
    room.emit(
      "trackSubscribed",
      new FakeRemoteAudioTrack("TR_MIX", "mumbo-mix:alice"),
      new FakePublication({ trackSid: "TR_MIX", trackName: "mumbo-mix:alice", isSubscribed: true }),
      { identity: "mumbo-mixer" },
    );
    await waitForCondition(
      () => controller.getState().audioMix.effectiveMode === "mixed",
      "live switch back to mixed completion",
    );

    room.emit("participantDisconnected", { identity: "mumbo-mixer" });
    await waitForCondition(
      () =>
        controller.getState().audioMix.effectiveMode === "direct" &&
        controller.getState().audioMix.reason === "mixer_unavailable",
      "fallback to direct when mumbo-mixer disconnects",
    );

    // Joining an E2EE channel fails closed to Direct (reason: "e2ee"), and leaving cancels pending timers
    await controller.joinChannel("ch-e2ee");
    await waitForCondition(
      () =>
        controller.getState().audioMix.effectiveMode === "direct" &&
        controller.getState().audioMix.reason === "e2ee",
      "E2EE channel fail-closed to direct",
    );
    assert.equal(controller.getState().audioMix.isE2EEChannel, true);

    // Verify persisted split choices survive reload from storage
    const reloaded = loadPersistedParticipantAudioMap("http://127.0.0.1:8080", storage);
    assert.equal(reloaded.bob?.split, true);
    assert.equal(reloaded.bob?.gain, 2.5);

    // Switching back to non-E2EE channel resets E2EE state cleanly
    await controller.leaveChannel();
    assert.equal(controller.getState().audioMix.isE2EEChannel, false);
    assert.equal(scheduler.pendingCount, 0);
  } finally {
    controller.dispose();
  }
});

test("UI resolvers, stats formatter, gain bounds, participant filtering, zero-CDN, and Tier-3 scroll-performance red line match Apple benchmark", () => {
  // Gain bounds: default snapVolumeGain stays [0, 2], participant gain allows [0, 3]
  assert.equal(snapVolumeGain(2.8), 2.0);
  assert.equal(snapParticipantVolumeGain(2.8), 2.8);
  assert.equal(snapParticipantVolumeGain(3.5), SERVER_MIX_VOLUME_MAX);
  assert.equal(snapParticipantVolumeGain(1.02), 1.0);

  // buildParticipantMapByChannel excludes mumbo-mixer even if hidden is omitted
  const map = buildParticipantMapByChannel([
    {
      identity: "mumbo-mixer",
      display_name: "Mixer",
      channel_id: "ch-1",
      room_name: "mumbo-ch-1",
      is_muted: false,
      joined_at: "2027-01-01T00:00:00Z",
    },
    {
      identity: "bob",
      display_name: "Bob",
      channel_id: "ch-1",
      room_name: "mumbo-ch-1",
      is_muted: false,
      joined_at: "2027-01-01T00:00:00Z",
    },
  ]);
  assert.deepEqual(map["ch-1"].map((p) => p.identity), ["bob"]);
  assert.equal(remoteUserMixerTrackId("bob"), "remoteUser:bob");

  const healthyMixedState = {
    preferredMode: "mixed" as const,
    effectiveMode: "mixed" as const,
    reason: "default" as const,
    mixerIdentity: "mumbo-mixer",
    mixTrackName: "mumbo-mix:alice",
    sampleRateHz: 48_000,
    channels: 2,
    mixedTrackCount: 1,
    splitCount: 2,
    directTrackCount: 0,
    splitIdentities: ["bob", "carol"],
    pendingSplitIdentities: [],
    failedSplitIdentities: {},
    isModeSwitchInFlight: false,
    syncState: "applied" as const,
    revision: 2,
    appliedRevision: 2,
    isMixerHealthy: true,
    serverSupportsAudioMix: true,
    isE2EEChannel: false,
  };

  // Preferences picker precedence
  const e2eePicker = resolveDownlinkAudioPickerState({
    preferredMode: "mixed",
    audioMix: { ...healthyMixedState, effectiveMode: "direct", reason: "e2ee", isE2EEChannel: true },
    isE2EEChannel: true,
    isConnectedToServer: true,
    serverSupportsAudioMix: true,
    isInVoiceChannel: true,
  });
  assert.equal(e2eePicker.isEnabled, false);
  assert.equal(e2eePicker.disabledReason, "e2ee");
  assert.equal(e2eePicker.footnote, AUDIO_MIX_UI_COPY.e2eeFootnote);

  const legacyPicker = resolveDownlinkAudioPickerState({
    preferredMode: "mixed",
    audioMix: { ...healthyMixedState, serverSupportsAudioMix: false },
    isE2EEChannel: false,
    isConnectedToServer: true,
    serverSupportsAudioMix: false,
    isInVoiceChannel: false,
  });
  assert.equal(legacyPicker.isEnabled, false);
  assert.equal(legacyPicker.disabledReason, "server_unsupported");

  const unhealthyPicker = resolveDownlinkAudioPickerState({
    preferredMode: "mixed",
    audioMix: { ...healthyMixedState, effectiveMode: "direct", reason: "mixer_unavailable", isMixerHealthy: false },
    isE2EEChannel: false,
    isConnectedToServer: true,
    serverSupportsAudioMix: true,
    isInVoiceChannel: true,
  });
  assert.equal(unhealthyPicker.isEnabled, false);
  assert.equal(unhealthyPicker.disabledReason, "mixer_unavailable");

  const directEnabledPicker = resolveDownlinkAudioPickerState({
    preferredMode: "direct",
    audioMix: { ...healthyMixedState, effectiveMode: "direct", reason: "client_override" },
    isE2EEChannel: false,
    isConnectedToServer: true,
    serverSupportsAudioMix: true,
    isInVoiceChannel: true,
  });
  assert.equal(directEnabledPicker.isEnabled, true);
  assert.equal(directEnabledPicker.displayMode, "direct");
  assert.equal(directEnabledPicker.footnote, AUDIO_MIX_UI_COPY.directEnabledFootnote);

  // Per-user control: non-E2EE Direct Per-User keeps preference editable + quick-switch CTA
  const directOverrideControl = resolvePerUserAudioMixControlState({
    participantIdentity: "bob",
    preference: { gain: 1.0, muted: false, split: true },
    audioMix: {
      ...healthyMixedState,
      preferredMode: "direct",
      effectiveMode: "direct",
      reason: "client_override",
    },
    preferredMode: "direct",
    isE2EEChannel: false,
    isConnectedToServer: true,
    serverSupportsAudioMix: true,
    isInVoiceChannel: true,
  });
  assert.equal(directOverrideControl.interactionMode, "direct_client_override");
  assert.equal(directOverrideControl.canToggleSplit, true);
  assert.equal(directOverrideControl.isManualSplit, true);
  assert.equal(directOverrideControl.showSwitchToServerMixedAction, true);
  assert.equal(directOverrideControl.footnote, AUDIO_MIX_UI_COPY.directClientOverrideHint);

  // Per-user control: active Mixed + enabled local FX locks Return to Server Mix
  const fxLockedControl = resolvePerUserAudioMixControlState({
    participantIdentity: "bob",
    preference: { gain: 1.0, muted: false, hasLocalFx: true },
    audioMix: healthyMixedState,
    preferredMode: "mixed",
    isE2EEChannel: false,
    isConnectedToServer: true,
    serverSupportsAudioMix: true,
    isInVoiceChannel: true,
  });
  assert.equal(fxLockedControl.interactionMode, "active_mixed");
  assert.equal(fxLockedControl.badgeKind, "split_track");
  assert.equal(fxLockedControl.canToggleSplit, false);
  assert.equal(fxLockedControl.footnote, AUDIO_MIX_UI_COPY.disableLocalFxToReturnFootnote);

  // Connection Stats readout formatting
  assert.deepEqual(
    formatDownlinkAudioStats({ effectiveMode: "mixed", splitCount: 2, directTrackCount: 0, reason: "default" }),
    { primary: "Mixed: 1 track (+2 split)", reasonLabel: null, reasonTone: null },
  );
  assert.deepEqual(
    formatDownlinkAudioStats({ effectiveMode: "direct", splitCount: 0, directTrackCount: 1, reason: "e2ee" }),
    { primary: "Direct: 1 track", reasonLabel: "E2EE", reasonTone: "secondary" },
  );
  assert.deepEqual(
    formatDownlinkAudioStats({ effectiveMode: "direct", splitCount: 0, directTrackCount: 4, reason: "mixer_unavailable" }),
    { primary: "Direct: 4 tracks", reasonLabel: "Mixer Unavailable", reasonTone: "orange" },
  );
  assert.deepEqual(
    formatDownlinkAudioStats({ effectiveMode: "direct", splitCount: 0, directTrackCount: 3, reason: "client_override" }),
    { primary: "Direct: 3 tracks", reasonLabel: "Client Override", reasonTone: "secondary" },
  );

  // Zero-CDN & Tier-3 scroll-performance red line guardrails
  const uiFiles = [
    "src/app/AudioMixUI.tsx",
    "src/app/PreferencesModal.tsx",
    "src/app/ParticipantAudioModal.tsx",
    "src/app/AudioMixerPage.tsx",
    "src/app/ConnectionStatsModal.tsx",
  ];
  for (const rel of uiFiles) {
    const src = readFileSync(join(WEB_ROOT, rel), "utf8");
    assert.equal(/https?:\/\//i.test(src), false, `${rel} must not contain external CDN URLs`);
    assert.equal(/backdrop-filter/i.test(src), false, `${rel} must not inline backdrop-filter`);
  }
  const css = readFileSync(join(WEB_ROOT, "src/styles/theme.css"), "utf8");
  const audioMixCssStart = css.indexOf("/* ADR-0009 Server-Mixed Downlink Audio & Per-User Split-Out");
  assert.ok(audioMixCssStart > 0);
  const audioMixCss = css.slice(audioMixCssStart);
  assert.equal(
    /backdrop-filter/i.test(audioMixCss),
    false,
    "Tier-3 scroll-safe audio-mix CSS rules must never mount backdrop-filter",
  );
});

test("Edge cases: legacy 404 server silent fallback, 409 e2ee_mix_forbidden, mix-track-missing 3s grace recovery & expiry, direct->mixed reconciliation mute hold, and speculative token mode invalidation", async () => {
  // 1. Mix-track-missing 3s grace: recovery within grace keeps Mixed; expiry falls back to Direct (mixer_unavailable).
  const scheduler = new FakeScheduler();
  let putBehavior: "ok" | "404" | "409_e2ee" = "ok";
  const coordinator = new AudioMixCoordinator({
    scheduler,
    serverSync: {
      async getPreferences() {
        return makePrefsResponse({ revision: 1, applied_revision: 1 });
      },
      async putPreferences(_ch, update) {
        if (putBehavior === "404") {
          throw new MumboAPIError(404, "not_found", "legacy endpoint");
        }
        if (putBehavior === "409_e2ee") {
          throw new MumboAPIError(409, "e2ee_mix_forbidden", "e2ee channel");
        }
        return makePrefsResponse({
          mode: update.mode ?? "mixed",
          revision: 2,
          applied_revision: 2,
        });
      },
      async deletePreferences() {
        return makePrefsResponse({ revision: 3, applied_revision: 3 });
      },
    },
    mixTrackMissingGraceMs: 3_000,
    volumeDebounceMs: 50,
  });

  coordinator.configureForChannelJoin({
    channelId: "ch-1",
    listenerIdentity: "alice",
    audioMix: {
      mode: "mixed",
      reason: "default",
      mixer_identity: "mumbo-mixer",
      mix_track_name: "mumbo-mix:alice",
      sample_rate_hz: 48_000,
      channels: 2,
    },
    isE2EE: false,
    serverSupportsAudioMix: true,
    userPreferredMode: "mixed",
    persistedManualSplits: [],
    persistedAudioPreferences: {},
    enabledPluginIdentities: [],
    initialRemoteIdentities: ["bob"],
  });
  coordinator.handleTransportEvent({
    type: "mix_track_subscribed",
    trackName: "mumbo-mix:alice",
    trackSid: "TR_M1",
  });

  // Brief drop recovered within 3s grace keeps Mixed mode
  coordinator.handleTransportEvent({
    type: "mix_track_unsubscribed",
    trackName: "mumbo-mix:alice",
    trackSid: "TR_M1",
    isUnpublish: true,
  });
  await scheduler.advanceBy(1_500);
  assert.equal(coordinator.getState().effectiveMode, "mixed");
  coordinator.handleTransportEvent({
    type: "mix_track_subscribed",
    trackName: "mumbo-mix:alice",
    trackSid: "TR_M2",
  });
  await scheduler.advanceBy(3_500);
  assert.equal(coordinator.getState().effectiveMode, "mixed");

  // Sustained drop beyond 3s grace falls back to Direct (mixer_unavailable)
  coordinator.handleTransportEvent({
    type: "mix_track_unsubscribed",
    trackName: "mumbo-mix:alice",
    trackSid: "TR_M2",
    isUnpublish: true,
  });
  await scheduler.advanceBy(3_050);
  assert.equal(coordinator.getState().effectiveMode, "direct");
  assert.equal(coordinator.getState().reason, "mixer_unavailable");

  // 2. 409 e2ee_mix_forbidden fails closed to Direct (e2ee)
  coordinator.configureForChannelJoin({
    channelId: "ch-1",
    listenerIdentity: "alice",
    audioMix: {
      mode: "mixed",
      reason: "default",
      mixer_identity: "mumbo-mixer",
      mix_track_name: "mumbo-mix:alice",
      sample_rate_hz: 48_000,
      channels: 2,
    },
    isE2EE: false,
    serverSupportsAudioMix: true,
    userPreferredMode: "mixed",
    persistedManualSplits: [],
    persistedAudioPreferences: {},
    enabledPluginIdentities: [],
    initialRemoteIdentities: ["bob"],
  });
  putBehavior = "409_e2ee";
  coordinator.setManualSplit("bob", true);
  await flushMicrotasks();
  assert.equal(coordinator.getState().effectiveMode, "direct");
  assert.equal(coordinator.getState().reason, "e2ee");
  assert.equal(coordinator.getState().isE2EEChannel, true);

  // 3. 404 legacy server degrades silently to Direct (mixer_unavailable)
  coordinator.configureForChannelJoin({
    channelId: "ch-1",
    listenerIdentity: "alice",
    audioMix: {
      mode: "mixed",
      reason: "default",
      mixer_identity: "mumbo-mixer",
      mix_track_name: "mumbo-mix:alice",
      sample_rate_hz: 48_000,
      channels: 2,
    },
    isE2EE: false,
    serverSupportsAudioMix: true,
    userPreferredMode: "mixed",
    persistedManualSplits: [],
    persistedAudioPreferences: {},
    enabledPluginIdentities: [],
    initialRemoteIdentities: ["bob"],
  });
  putBehavior = "404";
  coordinator.setSpeakerVolume("bob", 1.5);
  await scheduler.advanceBy(60);
  assert.equal(coordinator.getState().effectiveMode, "direct");
  assert.equal(coordinator.getState().reason, "mixer_unavailable");

  // 4. Transport direct -> mixed holds mumbo-mix:<self> muted until raw unsubscribes settle,
  //    and resets reconciliation mute hold on room disconnect/reconnect.
  const { factory, latest } = makeRoomFactory();
  const fakeAudio = makeFakeAudioContext();
  const transport = new LiveKitWebVoiceTransport({
    roomFactory: factory,
    audioContextFactory: () => fakeAudio.ctx,
  });
  await transport.connect({
    url: "wss://rtc.example.test",
    token: "tok",
    channel_id: "ch-1",
    room_name: "mumbo-ch-1",
    identity: "alice",
    display_name: "Alice",
  });
  const room = latest()!;
  let releaseBobUnsub: (() => void) | null = null;
  const bobTrack = new FakeRemoteAudioTrack("TR_BOB", "microphone", "microphone");
  const bobPub = new FakePublication({
    trackSid: "TR_BOB",
    trackName: "microphone",
    isSubscribed: true,
    track: bobTrack,
    onSetSubscribed: (sub) => {
      if (!sub) {
        return new Promise<void>((resolve) => {
          releaseBobUnsub = resolve;
        });
      }
      return undefined;
    },
  });
  room.emit("trackPublished", bobPub, { identity: "bob" });
  room.emit("trackSubscribed", bobTrack, bobPub, { identity: "bob" });

  // Switch-in-flight: subscribe mix track muted while still in direct
  await transport.applyDownlinkAudioRouting({
    mode: "direct",
    reason: "client_override",
    mixerIdentity: "mumbo-mixer",
    mixTrackName: "mumbo-mix:alice",
    subscribedRawIdentities: new Set(),
    locallyRoutedIdentities: new Set(["bob"]),
    locallyMutedForFoldIdentities: new Set(),
    subscribeMixTrack: true,
    muteMixTrackPlayout: true,
  });
  const mixTrack = new FakeRemoteAudioTrack("TR_MIX", "mumbo-mix:alice", "microphone");
  const mixPub = new FakePublication({
    trackSid: "TR_MIX",
    trackName: "mumbo-mix:alice",
    isSubscribed: true,
    track: mixTrack,
  });
  room.emit("trackPublished", mixPub, { identity: "mumbo-mixer" });
  room.emit("trackSubscribed", mixTrack, mixPub, { identity: "mumbo-mixer" });
  assert.equal(mixTrack.volumes[mixTrack.volumes.length - 1], 0);

  // Complete direct -> mixed: mixTrack MUST stay muted while bobPub unsubscribe is pending!
  const reconcilePromise = transport.applyDownlinkAudioRouting({
    mode: "mixed",
    reason: "default",
    mixerIdentity: "mumbo-mixer",
    mixTrackName: "mumbo-mix:alice",
    subscribedRawIdentities: new Set(),
    locallyRoutedIdentities: new Set(),
    locallyMutedForFoldIdentities: new Set(),
    subscribeMixTrack: true,
    muteMixTrackPlayout: false,
  });
  await flushMicrotasks();
  assert.equal(bobTrack.volumes[bobTrack.volumes.length - 1], 0);
  assert.equal(mixTrack.volumes[mixTrack.volumes.length - 1], 0);
  assert.equal(transport.audioMixSubscriptionRouter.reconcileState.holdMixTrackMuted, true);

  // Once bobPub unsubscribe resolves, hold lifts and mixTrack unmutes to unity (1.0)
  releaseBobUnsub!();
  await reconcilePromise;
  assert.equal(transport.audioMixSubscriptionRouter.reconcileState.holdMixTrackMuted, false);
  assert.equal(mixTrack.volumes[mixTrack.volumes.length - 1], 1);

  // 5. Speculative token invalidated when user toggles downlinkAudioMode before joinChannel
  const specTokenBodies: Array<Record<string, unknown>> = [];
  const specFactory = makeRoomFactory();
  const specController = new MumboWebClientController({
    transport: new LiveKitWebVoiceTransport({ roomFactory: specFactory.factory }),
    roomFactory: specFactory.factory,
    fetchImpl: async (input, init) => {
      const url = String(input);
      const body = typeof init?.body === "string" ? JSON.parse(init.body) : undefined;
      if (url.endsWith("/healthz")) return new Response(JSON.stringify({ status: "ok" }), { status: 200 });
      if (url.endsWith("/api/v1/server")) {
        return new Response(
          JSON.stringify({
            name: "Spec Server",
            version: "1.0.0",
            protocol_version: "1",
            root_channel_id: "ch-1",
            channel_count: 1,
            capabilities: { server_audio_mix: true, default_downlink_audio_mode: "mixed" },
          }),
          { status: 200 },
        );
      }
      if (url.endsWith("/api/v1/channels")) {
        return new Response(
          JSON.stringify({
            channels: [
              {
                id: "ch-1",
                parent_id: null,
                name: "Lobby",
                description: "",
                position: 0,
                max_users: 0,
                room_name: "mumbo-ch-1",
                created_at: "2027-01-01T00:00:00Z",
              },
            ],
          }),
          { status: 200 },
        );
      }
      if (url.endsWith("/api/v1/presence")) {
        return new Response(JSON.stringify({ participants: [] }), { status: 200 });
      }
      if (url.endsWith("/api/v1/channels/ch-1/token")) {
        specTokenBodies.push(body ?? {});
        const mode = body?.preferred_audio_mix_mode === "direct" ? "direct" : "mixed";
        return new Response(
          JSON.stringify({
            url: "wss://rtc.example.test",
            token: `tok-${specTokenBodies.length}`,
            channel_id: "ch-1",
            room_name: "mumbo-ch-1",
            identity: "alice",
            display_name: "Alice",
            expires_at: "2027-01-01T01:00:00Z",
            audio_mix: {
              mode,
              reason: mode === "direct" ? "client_override" : "default",
              mixer_identity: "mumbo-mixer",
              mix_track_name: "mumbo-mix:alice",
              sample_rate_hz: 48_000,
              channels: 2,
            },
          }),
          { status: 200 },
        );
      }
      return new Response(JSON.stringify({ messages: [], has_more: false, streams: [], read_cursors: [] }), {
        status: 200,
      });
    },
  });
  try {
    specController.setDisplayName("Alice");
    specController.setIdentity("alice");
    await specController.connectToServer("http://127.0.0.1:8080", { autoJoinChannelId: "ch-1" });
    assert.equal(specTokenBodies.length, 1);
    assert.equal(specTokenBodies[0].preferred_audio_mix_mode, "mixed");

    // User switches preference to "direct" BEFORE clicking Join -> speculative "mixed" token MUST be discarded!
    specController.setDownlinkAudioMode("direct");
    await specController.joinChannel("ch-1");
    assert.equal(specTokenBodies.length, 2);
    assert.equal(specTokenBodies[1].preferred_audio_mix_mode, "direct");
    assert.equal(specController.getState().audioMix.effectiveMode, "direct");
    assert.equal(specController.getState().audioMix.reason, "client_override");
  } finally {
    specController.dispose();
    await transport.disconnect();
  }
});

test("Regression: direct server switch from active E2EE voice call, logout during voice, pre-join persisted split UI, and >128 speaker cap", async () => {
  // 1. Direct server switch while inside an E2EE voice call on Server A -> Server B (non-E2EE mixed-capable)
  //    MUST reset coordinator timers, clear isE2EEChannel, and apply Server B capabilities cleanly.
  const scheduler = new FakeScheduler();
  const { factory } = makeRoomFactory();
  const transport = new LiveKitWebVoiceTransport({ roomFactory: factory });
  const serverAPuts: string[] = [];
  const accountRefreshCalls: Array<{ auth: string | null; body: any }> = [];

  const fetchImpl: typeof fetch = async (input, init) => {
    const url = String(input);
    const isServerB = url.startsWith("http://127.0.0.1:8081");
    if (url.endsWith("/healthz")) {
      return new Response(JSON.stringify({ status: "ok" }), { status: 200 });
    }
    if (url.endsWith("/api/v1/server")) {
      return new Response(
        JSON.stringify({
          name: isServerB ? "Server B" : "Server A",
          version: "1.0.0",
          protocol_version: "1",
          root_channel_id: isServerB ? "ch-b" : "ch-e2ee-a",
          channel_count: 1,
          capabilities: {
            server_audio_mix: true,
            default_downlink_audio_mode: "mixed",
          },
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/api/v1/channels")) {
      return new Response(
        JSON.stringify({
          channels: [
            {
              id: isServerB ? "ch-b" : "ch-e2ee-a",
              parent_id: null,
              name: isServerB ? "Lobby B" : "Secret A",
              description: "",
              position: 0,
              max_users: 0,
              room_name: isServerB ? "mumbo-ch-b" : "mumbo-ch-e2ee-a",
              e2ee_enabled: !isServerB,
              e2ee_mode: isServerB ? "none" : "sframe_shared_key",
              created_at: "2027-01-01T00:00:00Z",
            },
          ],
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/api/v1/presence")) {
      return new Response(JSON.stringify({ participants: [] }), { status: 200 });
    }
    if (url.endsWith("/api/v1/channels/ch-e2ee-a/token")) {
      return new Response(
        JSON.stringify({
          url: "wss://rtc-a.example.test",
          token: "tok-e2ee-a",
          channel_id: "ch-e2ee-a",
          room_name: "mumbo-ch-e2ee-a",
          identity: "alice",
          display_name: "Alice",
          e2ee_enabled: true,
          e2ee_mode: "sframe_shared_key",
          expires_at: "2027-01-01T01:00:00Z",
          audio_mix: {
            mode: "direct",
            reason: "e2ee",
            mixer_identity: "mumbo-mixer",
            mix_track_name: "mumbo-mix:alice",
            sample_rate_hz: 48_000,
            channels: 2,
          },
        }),
        { status: 200 },
      );
    }
    if (url.includes("/audio-mix/preferences") && init?.method === "PUT") {
      if (!isServerB) serverAPuts.push(url);
      return new Response(JSON.stringify(makePrefsResponse({ revision: 1, applied_revision: 1 })), {
        status: 200,
      });
    }
    if (url.endsWith("/api/v1/auth/session")) {
      return new Response(
        JSON.stringify({
          user: {
            user_id: "usr_alice",
            display_name: "Alice",
            username: "alice",
            provider: "local",
            created_at: "2027-01-01T00:00:00Z",
            updated_at: "2027-01-01T00:00:00Z",
            last_seen_at: "2027-01-01T00:00:00Z",
          },
          access_token: "acct-access-tok",
          access_expires_at: "2027-01-01T01:00:00Z",
          refresh_token: "acct-refresh-tok",
          refresh_expires_at: "2027-01-02T00:00:00Z",
          family_id: "fam-1",
          auth_method: "local_login",
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/api/v1/auth/logout")) {
      return new Response(null, { status: 204 });
    }
    if (url.endsWith("/api/v1/channels/ch-b/token")) {
      return new Response(
        JSON.stringify({
          url: "wss://rtc-b.example.test",
          token: "tok-b",
          channel_id: "ch-b",
          room_name: "mumbo-ch-b",
          identity: "usr_alice",
          display_name: "Alice",
          expires_at: "2027-01-01T01:00:00Z",
          audio_mix: {
            mode: "mixed",
            reason: "default",
            mixer_identity: "mumbo-mixer",
            mix_track_name: "mumbo-mix:usr_alice",
            sample_rate_hz: 48_000,
            channels: 2,
          },
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/api/v1/channels/ch-b/token/refresh")) {
      const headers = new Headers(init?.headers);
      const parsedBody = typeof init?.body === "string" ? JSON.parse(init.body) : undefined;
      accountRefreshCalls.push({ auth: headers.get("Authorization"), body: parsedBody });
      return new Response(
        JSON.stringify({
          url: "wss://rtc-b.example.test",
          token: "tok-b-refreshed",
          channel_id: "ch-b",
          room_name: "mumbo-ch-b",
          identity: parsedBody?.identity ?? "usr_alice",
          display_name: parsedBody?.display_name ?? "Alice",
          expires_at: "2027-01-01T02:00:00Z",
          audio_mix: {
            mode: parsedBody?.preferred_audio_mix_mode ?? "mixed",
            reason: parsedBody?.preferred_audio_mix_mode === "direct" ? "client_override" : "default",
            mixer_identity: "mumbo-mixer",
            mix_track_name: "mumbo-mix:usr_alice",
            sample_rate_hz: 48_000,
            channels: 2,
          },
        }),
        { status: 200 },
      );
    }
    return new Response(
      JSON.stringify({ messages: [], has_more: false, streams: [], read_cursors: [], conversations: [] }),
      { status: 200 },
    );
  };

  const controller = new MumboWebClientController({
    transport,
    roomFactory: factory,
    fetchImpl,
    audioMixTiming: { scheduler },
  });

  try {
    controller.setDisplayName("Alice");
    controller.setIdentity("alice");
    await controller.connectToServer("http://127.0.0.1:8080");
    await controller.joinChannel("ch-e2ee-a");
    assert.equal(controller.getState().e2eeEnabled, true);
    assert.equal(controller.getState().audioMix.isE2EEChannel, true);
    assert.equal(controller.getState().audioMix.reason, "e2ee");

    // Directly connect to Server B while still in Server A's E2EE voice call (no leaveChannel first!)
    await controller.connectToServer("http://127.0.0.1:8081");
    assert.equal(controller.getState().e2eeEnabled, false);
    assert.equal(controller.getState().audioMix.isE2EEChannel, false);
    assert.equal(controller.getState().audioMix.serverSupportsAudioMix, true);
    assert.equal(controller.getState().audioMix.effectiveMode, "mixed");
    assert.equal(scheduler.pendingCount, 0);

    // Preferences picker on Server B MUST be enabled (not poisoned by Server A's E2EE state)
    const pickerOnB = resolveDownlinkAudioPickerState({
      preferredMode: controller.getState().audioPrefs.downlinkAudioMode,
      audioMix: controller.getState().audioMix,
      isE2EEChannel: controller.getState().e2eeEnabled,
      isConnectedToServer: controller.getState().serverConnected,
      serverSupportsAudioMix: Boolean(controller.getState().serverInfo?.capabilities?.server_audio_mix),
      isInVoiceChannel: controller.getState().connectionState.status === "connected",
    });
    assert.equal(pickerOnB.isEnabled, true);
    assert.equal(pickerOnB.disabledReason, null);

    // Sign in, join Server B voice channel, verify signed-in refreshActiveJoinToken() sends
    // account access_token in Authorization Bearer and prior join JWT in previous_token,
    // arm a volume debounce timer, then logoutAuthSession(): coordinator timers MUST cancel immediately.
    await controller.authenticateSession({
      mode: "local_login",
      username: "alice",
      password: "password123",
    });
    await controller.joinChannel("ch-b");
    await controller.refreshActiveJoinToken();
    assert.equal(accountRefreshCalls.length, 1);
    assert.equal(accountRefreshCalls[0].auth, "Bearer acct-access-tok");
    assert.deepEqual(accountRefreshCalls[0].body, {
      identity: "usr_alice",
      display_name: "Alice",
      previous_token: "tok-b",
      preferred_audio_mix_mode: "mixed",
    });

    controller.setParticipantAudio("bob", { gain: 2.2 });
    assert.ok(scheduler.pendingCount > 0);
    await controller.logoutAuthSession();
    assert.equal(scheduler.pendingCount, 0);
    assert.equal(serverAPuts.length, 0);
  } finally {
    controller.dispose();
  }

  // 2. Pre-join (!isInVoiceChannel) ParticipantAudioModal reflects persisted preference.split === true
  const preJoinControl = resolvePerUserAudioMixControlState({
    participantIdentity: "bob",
    preference: { gain: 1.0, muted: false, split: true },
    audioMix: {
      preferredMode: "mixed",
      effectiveMode: "mixed",
      reason: "default",
      mixerIdentity: "mumbo-mixer",
      mixTrackName: "",
      sampleRateHz: 48_000,
      channels: 2,
      mixedTrackCount: 1,
      splitCount: 0,
      directTrackCount: 0,
      splitIdentities: [],
      pendingSplitIdentities: [],
      failedSplitIdentities: {},
      isModeSwitchInFlight: false,
      syncState: "applied",
      revision: 0,
      appliedRevision: 0,
      isMixerHealthy: true,
      serverSupportsAudioMix: true,
      isE2EEChannel: false,
    },
    preferredMode: "mixed",
    isE2EEChannel: false,
    isConnectedToServer: true,
    serverSupportsAudioMix: true,
    isInVoiceChannel: false,
  });
  assert.equal(preJoinControl.badgeKind, "split_track");
  assert.equal(preJoinControl.isSplitActive, true);

  // 3. >128 persisted speakers truncation prioritizes active-room split speakers and caps strictly at 128
  const manyPrefs: Record<string, { gain: number; muted: boolean }> = {};
  for (let i = 0; i < 150; i += 1) {
    manyPrefs[`user-${String(i).padStart(3, "0")}`] = { gain: 1.5, muted: false };
  }
  let lastSpeakersPayload: Record<string, unknown> = {};
  const capScheduler = new FakeScheduler();
  const capCoordinator = new AudioMixCoordinator({
    scheduler: capScheduler,
    serverSync: {
      async getPreferences() {
        return makePrefsResponse({ revision: 1, applied_revision: 1 });
      },
      async putPreferences(_ch, update) {
        lastSpeakersPayload = update.speakers ?? {};
        return makePrefsResponse({ revision: 1, applied_revision: 1 });
      },
      async deletePreferences() {
        return makePrefsResponse({ revision: 2, applied_revision: 2 });
      },
    },
  });
  capCoordinator.configureForChannelJoin({
    channelId: "ch-1",
    listenerIdentity: "alice",
    audioMix: {
      mode: "mixed",
      reason: "default",
      mixer_identity: "mumbo-mixer",
      mix_track_name: "mumbo-mix:alice",
      sample_rate_hz: 48_000,
      channels: 2,
    },
    isE2EE: false,
    serverSupportsAudioMix: true,
    userPreferredMode: "mixed",
    persistedManualSplits: ["zzz-active-split"],
    persistedAudioPreferences: { ...manyPrefs, "zzz-active-split": { gain: 2.0, muted: false } },
    enabledPluginIdentities: [],
    initialRemoteIdentities: ["zzz-active-split"],
  });
  capCoordinator.hydrateAfterChannelJoin(["zzz-active-split"]);
  await flushMicrotasks();
  assert.equal(Object.keys(lastSpeakersPayload).length, 128);
  assert.ok("zzz-active-split" in lastSpeakersPayload);
  capCoordinator.dispose();
});

test("Round 2 concurrency guards: slow disconnect generation guard, rapid joinChannel(A)->joinChannel(B), and logout during in-flight join", async () => {
  // 1. LiveKitWebVoiceTransport.disconnect() generation guard:
  //    Slow roomA.disconnect() resolving AFTER connect(B) MUST NOT clobber room B snapshot
  //    or emit room_disconnected into room B; disconnect() throwing when still current MUST
  //    still reset snapshot and emit room_disconnected.
  {
    let resolveRoomADisconnect: (() => void) | null = null;
    let roomBShouldThrowOnDisconnect = false;
    const createdRooms: FakeAudioMixRoom[] = [];
    const factory: LiveKitRoomFactory = {
      createRoom() {
        const idx = createdRooms.length;
        const room = new FakeAudioMixRoom();
        if (idx === 0) {
          room.disconnect = async () => {
            room.disconnectCalls += 1;
            await new Promise<void>((resolve) => {
              resolveRoomADisconnect = resolve;
            });
          };
        } else if (idx === 1) {
          room.disconnect = async () => {
            room.disconnectCalls += 1;
            if (roomBShouldThrowOnDisconnect) {
              throw new Error("disconnect transport failure");
            }
          };
        }
        createdRooms.push(room);
        return room;
      },
    };
    const transport = new LiveKitWebVoiceTransport({ roomFactory: factory });
    const events: AudioMixTransportEvent[] = [];
    const unsub = transport.subscribeAudioMixEvents((ev) => events.push(ev));

    try {
      await transport.connect({
        url: "wss://rtc.example.test",
        token: "tok-a",
        channel_id: "ch-a",
        room_name: "mumbo-ch-a",
        identity: "alice",
        display_name: "Alice",
        audio_mix: {
          mode: "mixed",
          reason: "default",
          mixer_identity: "mumbo-mixer",
          mix_track_name: "mumbo-mix:alice",
          sample_rate_hz: 48_000,
          channels: 2,
        },
      });
      assert.equal(transport.getSnapshot().channel_id, "ch-a");
      assert.equal(transport.getSnapshot().connection_state.status, "connected");

      // Start slow disconnect of room A, then immediately connect room B before room A settles.
      const slowDisconnectPromise = transport.disconnect();
      await waitForCondition(() => resolveRoomADisconnect !== null, "roomA disconnect started");

      await transport.connect({
        url: "wss://rtc.example.test",
        token: "tok-b",
        channel_id: "ch-b",
        room_name: "mumbo-ch-b",
        identity: "alice",
        display_name: "Alice",
        audio_mix: {
          mode: "mixed",
          reason: "default",
          mixer_identity: "mumbo-mixer",
          mix_track_name: "mumbo-mix:alice",
          sample_rate_hz: 48_000,
          channels: 2,
        },
      });
      assert.equal(transport.getSnapshot().channel_id, "ch-b");
      assert.equal(transport.getSnapshot().connection_state.status, "connected");

      // Now let stale roomA.disconnect() finish.
      resolveRoomADisconnect!();
      await slowDisconnectPromise;

      assert.equal(
        events.some((e) => e.type === "room_disconnected"),
        false,
        "stale slow disconnect must NOT emit room_disconnected after connect(B)",
      );
      assert.equal(transport.getSnapshot().connection_state.status, "connected");
      assert.equal(transport.getSnapshot().channel_id, "ch-b");
      assert.equal(transport.getAudioMixTelemetry().mode, "mixed");

      // Current room B disconnect rejecting MUST still run finally reset and emit room_disconnected.
      roomBShouldThrowOnDisconnect = true;
      await assert.rejects(() => transport.disconnect(), /disconnect transport failure/);
      assert.equal(transport.getSnapshot().connection_state.status, "disconnected");
      assert.equal(transport.getSnapshot().channel_id, null);
      assert.equal(
        events.filter((e) => e.type === "room_disconnected").length,
        1,
      );
    } finally {
      unsub();
    }
  }

  // 2. Rapid concurrent joinChannel(A) -> joinChannel(B):
  //    When joinChannel(A) is stalled in roomA.connect() and joinChannel(B) claims the session
  //    and connects room B, resolving roomA.connect() MUST NOT invoke handleRoomDisconnected()
  //    or wipe room B's active AudioMixCoordinator/routing state.
  {
    const scheduler = new FakeScheduler();
    let resolveRoomAConnect: (() => void) | null = null;
    let resolveE2EEConnect: (() => void) | null = null;
    let rejectE2EEConnect: ((err: Error) => void) | null = null;
    const rooms: FakeAudioMixRoom[] = [];
    const factory: LiveKitRoomFactory = {
      createRoom() {
        const room = new FakeAudioMixRoom();
        const origConnect = room.connect.bind(room);
        room.connect = async (url, token, opts) => {
          await origConnect(url, token, opts);
          if (token === "tok-a") {
            await new Promise<void>((resolve) => {
              resolveRoomAConnect = resolve;
            });
          } else if (token === "tok-e2ee") {
            await new Promise<void>((resolve, reject) => {
              resolveE2EEConnect = resolve;
              rejectE2EEConnect = reject;
            });
          }
        };
        rooms.push(room);
        return room;
      },
    };
    const transport = new LiveKitWebVoiceTransport({ roomFactory: factory });
    const putChannels: string[] = [];
    let rev = 0;

    const fetchImpl: typeof fetch = async (input, init) => {
      const url = String(input);
      const body = typeof init?.body === "string" ? JSON.parse(init.body) : undefined;
      if (url.endsWith("/healthz")) {
        return new Response(JSON.stringify({ status: "ok" }), { status: 200 });
      }
      if (url.endsWith("/api/v1/server")) {
        return new Response(
          JSON.stringify({
            name: "Concurrent Switch Server",
            version: "1.0.0",
            protocol_version: "1",
            root_channel_id: "ch-a",
            channel_count: 3,
            capabilities: {
              server_audio_mix: true,
              default_downlink_audio_mode: "mixed",
            },
          }),
          { status: 200 },
        );
      }
      if (url.endsWith("/api/v1/channels")) {
        return new Response(
          JSON.stringify({
            channels: [
              {
                id: "ch-a",
                parent_id: null,
                name: "Room A",
                description: "",
                position: 0,
                max_users: 0,
                room_name: "mumbo-ch-a",
                e2ee_enabled: false,
                created_at: "2027-01-01T00:00:00Z",
              },
              {
                id: "ch-b",
                parent_id: null,
                name: "Room B",
                description: "",
                position: 1,
                max_users: 0,
                room_name: "mumbo-ch-b",
                e2ee_enabled: false,
                created_at: "2027-01-01T00:00:00Z",
              },
              {
                id: "ch-e2ee",
                parent_id: null,
                name: "Room E2EE",
                description: "",
                position: 2,
                max_users: 0,
                room_name: "mumbo-ch-e2ee",
                e2ee_enabled: true,
                e2ee_mode: "sframe_shared_key",
                created_at: "2027-01-01T00:00:00Z",
              },
              {
                id: "ch-fail-token",
                parent_id: null,
                name: "Room Fail Token",
                description: "",
                position: 3,
                max_users: 0,
                room_name: "mumbo-ch-fail",
                e2ee_enabled: false,
                created_at: "2027-01-01T00:00:00Z",
              },
            ],
          }),
          { status: 200 },
        );
      }
      if (url.endsWith("/api/v1/presence")) {
        return new Response(
          JSON.stringify({
            participants: [
              { identity: "bob", display_name: "Bob", channel_id: "ch-b", joined_at: "2027-01-01T00:00:00Z" },
            ],
          }),
          { status: 200 },
        );
      }
      if (url.endsWith("/api/v1/channels/ch-a/token")) {
        return new Response(
          JSON.stringify({
            url: "wss://rtc.example.test",
            token: "tok-a",
            channel_id: "ch-a",
            room_name: "mumbo-ch-a",
            identity: "alice",
            display_name: "Alice",
            expires_at: "2027-01-01T01:00:00Z",
            audio_mix: {
              mode: "mixed",
              reason: "default",
              mixer_identity: "mumbo-mixer",
              mix_track_name: "mumbo-mix:alice",
              sample_rate_hz: 48_000,
              channels: 2,
            },
          }),
          { status: 200 },
        );
      }
      if (url.endsWith("/api/v1/channels/ch-b/token")) {
        return new Response(
          JSON.stringify({
            url: "wss://rtc.example.test",
            token: "tok-b",
            channel_id: "ch-b",
            room_name: "mumbo-ch-b",
            identity: "alice",
            display_name: "Alice",
            expires_at: "2027-01-01T01:00:00Z",
            audio_mix: {
              mode: "mixed",
              reason: "default",
              mixer_identity: "mumbo-mixer",
              mix_track_name: "mumbo-mix:alice",
              sample_rate_hz: 48_000,
              channels: 2,
            },
          }),
          { status: 200 },
        );
      }
      if (url.endsWith("/api/v1/channels/ch-e2ee/token")) {
        return new Response(
          JSON.stringify({
            url: "wss://rtc.example.test",
            token: "tok-e2ee",
            channel_id: "ch-e2ee",
            room_name: "mumbo-ch-e2ee",
            identity: "alice",
            display_name: "Alice",
            e2ee_enabled: true,
            e2ee_mode: "sframe_shared_key",
            expires_at: "2027-01-01T01:00:00Z",
            audio_mix: {
              mode: "direct",
              reason: "e2ee",
              mixer_identity: "mumbo-mixer",
              mix_track_name: "mumbo-mix:alice",
              sample_rate_hz: 48_000,
              channels: 2,
            },
          }),
          { status: 200 },
        );
      }
      if (url.includes("/audio-mix/preferences") && init?.method === "PUT") {
        const match = url.match(/\/channels\/([^/]+)\/audio-mix\/preferences/);
        const chId = match?.[1] ?? "";
        putChannels.push(chId);
        rev += 1;
        return new Response(
          JSON.stringify(
            makePrefsResponse({
              channel_id: chId,
              mode: body?.mode ?? "mixed",
              speakers: body?.speakers ?? {},
              revision: rev,
              applied_revision: rev,
              sync_state: "applied",
            }),
          ),
          { status: 200 },
        );
      }
      if (url.endsWith("/api/v1/channels/ch-fail-token/token")) {
        return new Response(
          JSON.stringify({ error: { code: "internal_error", message: "token mint failed" } }),
          { status: 500 },
        );
      }
      if (url.endsWith("/api/v1/auth/logout")) {
        return new Response(null, { status: 204 });
      }
      return new Response(
        JSON.stringify({ messages: [], has_more: false, streams: [], read_cursors: [] }),
        { status: 200 },
      );
    };

    const controller = new MumboWebClientController({
      transport,
      roomFactory: factory,
      fetchImpl,
      audioMixTiming: { scheduler },
    });

    try {
      controller.setDisplayName("Alice");
      controller.setIdentity("alice");
      await controller.connectToServer("http://127.0.0.1:8080");

      // Start joinChannel(A); wait until roomA.connect() is paused in-flight.
      const joinAPromise = controller.joinChannel("ch-a");
      await waitForCondition(() => resolveRoomAConnect !== null, "roomA.connect entered");

      // Rapidly switch to ch-b while ch-a is still connecting.
      const joinedB = await controller.joinChannel("ch-b");
      assert.equal(joinedB, true);
      assert.equal(controller.getState().joinedChannelId, "ch-b");
      assert.equal(controller.getState().audioMix.effectiveMode, "mixed");

      // Now let stale roomA.connect() complete.
      resolveRoomAConnect!();
      const joinedA = await joinAPromise;
      assert.equal(joinedA, false);

      // Room B coordinator & transport routing MUST remain completely intact!
      assert.equal(controller.getState().joinedChannelId, "ch-b");
      assert.equal(controller.getState().audioMix.effectiveMode, "mixed");
      assert.equal(controller.getState().audioMix.reason, "default");
      assert.equal(transport.audioMixSubscriptionRouter.getRouting().mode, "mixed");
      assert.equal(transport.audioMixSubscriptionRouter.getRouting().subscribeMixTrack, true);

      // Prove activeChannelId is still "ch-b": requesting Bob split hits ch-b and ACKs cleanly.
      controller.setParticipantManualSplit("bob", true);
      await waitForCondition(
        () => controller.getState().audioMix.splitIdentities.includes("bob"),
        "Bob split ACK on ch-b after stale joinChannel(A) settled",
      );
      assert.equal(putChannels.includes("ch-b"), true);
      assert.equal(putChannels.includes("ch-a"), false);

      // 3a. logoutAuthSession() triggered during an in-flight join BEFORE session.connect()
      //     (when joinedChannelId is strictly null -> hadVoiceChannel === false) MUST still
      //     unconditionally reset audioMixCoordinator!
      await controller.leaveChannel();
      assert.equal(controller.getState().joinedChannelId, null);

      let triggeredPreConnectLogout = false;
      let preConnectLogoutPromise: Promise<void> | null = null;
      const unsubPreConnect = controller.subscribe((st) => {
        if (!triggeredPreConnectLogout && st.audioMix.isE2EEChannel && st.joinedChannelId === null) {
          triggeredPreConnectLogout = true;
          preConnectLogoutPromise = controller.logoutAuthSession();
        }
      });
      const joinedE2EEAborted = await controller.joinChannel("ch-e2ee");
      unsubPreConnect();
      if (preConnectLogoutPromise) await preConnectLogoutPromise;
      assert.equal(triggeredPreConnectLogout, true);
      assert.equal(joinedE2EEAborted, false);
      assert.equal(controller.getState().joinedChannelId, null);
      assert.equal(controller.getState().audioMix.isE2EEChannel, false);
      assert.equal(controller.getState().audioMix.effectiveMode, "mixed");

      // 3b. logoutAuthSession() while room.connect() is paused in-flight (connecting)
      //     MUST also disconnect transport, reset audioMixCoordinator, and prevent any zombie
      //     connected state once the paused room.connect() resolves.
      resolveE2EEConnect = null;
      rejectE2EEConnect = null;
      const joinE2EEPromise = controller.joinChannel("ch-e2ee");
      await waitForCondition(() => resolveE2EEConnect !== null, "ch-e2ee connect entered");
      assert.equal(controller.getState().connectionState.status, "connecting");
      assert.equal(controller.getState().audioMix.isE2EEChannel, true);

      await controller.logoutAuthSession();
      assert.equal(controller.getState().joinedChannelId, null);
      assert.equal(controller.getState().connectionState.status, "disconnected");
      assert.equal(controller.getState().audioMix.isE2EEChannel, false);
      assert.equal(controller.getState().audioMix.effectiveMode, "mixed");

      resolveE2EEConnect!();
      const joinedE2EE = await joinE2EEPromise;
      assert.equal(joinedE2EE, false);
      assert.equal(controller.getState().connectionState.status, "disconnected");
      assert.equal(transport.getSnapshot().connection_state.status, "disconnected");
      assert.equal(controller.getState().audioMix.isE2EEChannel, false);
      assert.equal(scheduler.pendingCount, 0);

      // 4. Synchronous joinChannel(B) triggered during configureAudioMixForJoin(ch-e2ee)
      //    where B fails token minting (never claims sessionConnectClaimGen):
      //    stale ch-e2ee MUST release claim and reset audioMixCoordinator so disconnected state
      //    does NOT leak ch-e2ee's activeChannelId / isE2EEChannel / direct(e2ee).
      let triggeredSyncSwitchToFail = false;
      let syncFailJoinPromise: Promise<boolean> | null = null;
      const unsubSyncSwitch = controller.subscribe((st) => {
        if (!triggeredSyncSwitchToFail && st.audioMix.isE2EEChannel && st.joinedChannelId === null) {
          triggeredSyncSwitchToFail = true;
          syncFailJoinPromise = controller.joinChannel("ch-fail-token");
        }
      });
      const joinedE2EESyncStale = await controller.joinChannel("ch-e2ee");
      unsubSyncSwitch();
      const joinedFailToken = syncFailJoinPromise ? await syncFailJoinPromise : true;
      assert.equal(triggeredSyncSwitchToFail, true);
      assert.equal(joinedE2EESyncStale, false);
      assert.equal(joinedFailToken, false);
      assert.equal(controller.getState().joinedChannelId, null);
      assert.equal(controller.getState().connectionState.status, "disconnected");
      assert.equal(controller.getState().audioMix.isE2EEChannel, false);
      assert.equal(controller.getState().audioMix.effectiveMode, "mixed");
      assert.equal(controller.getState().audioMix.reason, "default");

      // 5. Symmetric catch(err) stale path: session.connect(ch-e2ee) throws while joinChannel(B)
      //    is still failing token minting (B never claimed sessionConnectClaimGen) -> stale catch
      //    MUST release claim and reset audioMixCoordinator cleanly.
      resolveE2EEConnect = null;
      rejectE2EEConnect = null;
      const joinE2EEThrowPromise = controller.joinChannel("ch-e2ee");
      await waitForCondition(() => rejectE2EEConnect !== null, "ch-e2ee connect entered for throw test");
      const joinFailWhileConnecting = controller.joinChannel("ch-fail-token");
      rejectE2EEConnect!(new Error("media handshake aborted"));
      const [e2eeThrowRes, failRes] = await Promise.all([
        joinE2EEThrowPromise,
        joinFailWhileConnecting,
      ]);
      assert.equal(e2eeThrowRes, false);
      assert.equal(failRes, false);
      assert.equal(controller.getState().audioMix.isE2EEChannel, false);
      assert.equal(controller.getState().audioMix.effectiveMode, "mixed");
      assert.equal(controller.getState().audioMix.reason, "default");

      // 6. Defensive handleTransportEvent guard: late mix_track_* / mixer_participant_* events
      //    after disconnect (activeChannelId === null) must NOT mutate disconnected state or arm timers.
      const guardScheduler = new FakeScheduler();
      const guardCoordinator = new AudioMixCoordinator({ scheduler: guardScheduler });
      guardCoordinator.updateServerCapabilities(true);
      const beforeGuardState = guardCoordinator.getState();
      guardCoordinator.handleTransportEvent({
        type: "mix_track_unsubscribed",
        trackName: "mumbo-mix:alice",
        trackSid: "TR_MIX",
        isUnpublish: true,
      });
      guardCoordinator.handleTransportEvent({
        type: "mix_track_subscribed",
        trackName: "mumbo-mix:alice",
        trackSid: "TR_MIX",
      });
      guardCoordinator.handleTransportEvent({ type: "mixer_participant_left", identity: "mumbo-mixer" });
      guardCoordinator.handleTransportEvent({ type: "mixer_participant_connected", identity: "mumbo-mixer" });
      assert.deepEqual(guardCoordinator.getState(), beforeGuardState);
      assert.equal(guardScheduler.pendingCount, 0);
      guardCoordinator.dispose();
    } finally {
      controller.dispose();
    }
  }
});
