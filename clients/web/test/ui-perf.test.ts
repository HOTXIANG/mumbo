import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

import { LiveKitWebVoiceTransport } from "../src/index.ts";
import type {
  Attachment,
  LiveKitEventHandler,
  LiveKitRoomFactory,
  LiveKitRoomLike,
  OriginalDownloadState,
} from "../src/index.ts";
import { MumboWebClientController } from "../src/app/client-controller.ts";
import { LocalMicPreviewController } from "../src/app/local-mic-preview.ts";
import type {
  MicPreviewAnalyserLike,
  MicPreviewAudioContextLike,
  MicPreviewNodeLike,
  MicPreviewStreamLike,
} from "../src/app/local-mic-preview.ts";
import {
  BoundedLruCache,
  PASSIVE_SCROLL_LISTENER_OPTIONS,
  areChannelRowPropsEqual,
  areChatGroupRowPropsEqual,
  areParticipantRowPropsEqual,
  areSpeakerSetsEqual,
  clearMessageTokenCache,
  createRafCoalescer,
  groupChatMessages,
  isLocalMicPreviewStructuralChange,
  messageTokenCache,
  tokenizeMessageMentions,
  tokenizeMessageWithCache,
  tokenizeSafeMessageLinks,
} from "../src/app/state.ts";
import type {
  ChannelRowComparable,
  ChatGroupRowComparable,
  ChatMessageEntry,
  LocalMicPreviewState,
  MessageTokenCacheEntry,
  ParticipantRowComparable,
  SpeakingStateSnapshot,
  WebAppViewState,
} from "../src/app/state.ts";

const TEST_DIR = dirname(fileURLToPath(import.meta.url));
const WEB_ROOT = join(TEST_DIR, "..");

function extractCssRuleBodies(css: string, selector: string): string[] {
  const bodies: string[] = [];
  let cursor = 0;
  while (cursor < css.length) {
    const openIdx = css.indexOf("{", cursor);
    if (openIdx === -1) break;
    const header = css.slice(cursor, openIdx).trim();
    let depth = 1;
    let i = openIdx + 1;
    while (i < css.length && depth > 0) {
      if (css[i] === "{") depth += 1;
      else if (css[i] === "}") depth -= 1;
      i += 1;
    }
    const body = css.slice(openIdx + 1, i - 1);
    const cleanedHeader = header.replace(/\/\*[\s\S]*?\*\//g, "").trim();
    const parts = cleanedHeader.split(",").map((p) => p.trim());
    if (parts.includes(selector)) {
      bodies.push(body);
    }
    cursor = i;
  }
  return bodies;
}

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

function makeFakeMicEnv() {
  let intervalCallback: (() => void) | null = null;
  let samples = new Float32Array(new ArrayBuffer(512 * 4));
  let nowMs = 1000;

  const createStream = (): MicPreviewStreamLike => ({
    getTracks: () => [{ stop() {} }],
  });

  const deps = {
    getUserMedia: async () => createStream(),
    enumerateDevices: async () => [
      { deviceId: "mic-1", label: "Studio USB Mic", kind: "audioinput" },
      { deviceId: "spk-1", label: "Studio Headphones", kind: "audiooutput" },
    ],
    createAudioContext: (): MicPreviewAudioContextLike => {
      const source: MicPreviewNodeLike = {
        connect: (dest) => dest,
        disconnect: () => {},
      };
      const analyser: MicPreviewAnalyserLike = {
        fftSize: 512,
        connect: (dest) => dest,
        disconnect: () => {},
        getFloatTimeDomainData: (target) => {
          target.set(samples.subarray(0, target.length));
        },
      };
      return {
        state: "running",
        createMediaStreamSource: () => source,
        createAnalyser: () => analyser,
        close: async () => {},
      };
    },
    setIntervalFn: (fn: () => void) => {
      intervalCallback = fn;
      return 1 as unknown as ReturnType<typeof setInterval>;
    },
    clearIntervalFn: () => {
      intervalCallback = null;
    },
    nowMs: () => nowMs,
  };

  return {
    deps,
    setSamples: (amplitude: number) => {
      const buf = new Float32Array(new ArrayBuffer(512 * 4));
      buf.fill(amplitude);
      samples = buf;
    },
    setNowMs: (ms: number) => {
      nowMs = ms;
    },
    tickMeter: () => intervalCallback?.(),
  };
}

async function flushMicrotasks(): Promise<void> {
  for (let i = 0; i < 6; i += 1) {
    await Promise.resolve();
  }
}

test("BoundedLruCache tracks hits/misses, evicts LRU, promotes on access/update, and clears cleanly", () => {
  const cache = new BoundedLruCache<string, number>(2);
  assert.equal(cache.size, 0);
  assert.equal(cache.maxSize, 2);

  assert.equal(cache.get("a"), undefined);
  assert.equal(cache.misses, 1);
  assert.equal(cache.hits, 0);

  cache.set("a", 1);
  cache.set("b", 2);
  assert.equal(cache.size, 2);

  // Reading "a" promotes it so "b" becomes least-recently-used.
  assert.equal(cache.get("a"), 1);
  assert.equal(cache.hits, 1);

  cache.set("c", 3);
  assert.equal(cache.size, 2);
  assert.equal(cache.has("b"), false);
  assert.equal(cache.has("a"), true);
  assert.equal(cache.has("c"), true);

  // Updating "a" promotes it so "c" is evicted next.
  cache.set("a", 10);
  cache.set("d", 4);
  assert.equal(cache.has("c"), false);
  assert.equal(cache.get("a"), 10);
  assert.equal(cache.get("d"), 4);

  cache.clear();
  assert.equal(cache.size, 0);
  assert.equal(cache.hits, 0);
  assert.equal(cache.misses, 0);
  assert.equal(cache.has("a"), false);
});

test("tokenizeMessageWithCache matches uncached output verbatim and scopes invalidation to referenced aliases", () => {
  const cache = new BoundedLruCache<string, MessageTokenCacheEntry>(16);
  const body = "Hello @bob check https://example.test/docs and @all";
  const namesV1: Record<string, string> = { bob: "Robert", carol: "Carol V1" };

  const first = tokenizeMessageWithCache(cache, body, ["bob"], true, namesV1);
  assert.equal(cache.misses, 1);
  assert.equal(cache.hits, 0);

  const expectedMentions = tokenizeMessageMentions(body, ["bob"], true, namesV1);
  const expectedLinks = expectedMentions.map((tok) =>
    tok.kind === "text" ? tokenizeSafeMessageLinks(tok.raw) : null,
  );
  assert.deepEqual(first.mentionTokens, expectedMentions);
  assert.deepEqual(first.linkSegmentsByTokenIndex, expectedLinks);

  // Identical inputs hit cache without recomputing.
  const second = tokenizeMessageWithCache(cache, body, ["bob"], true, namesV1);
  assert.equal(second, first);
  assert.equal(cache.hits, 1);
  assert.equal(cache.misses, 1);

  // Renaming an unrelated identity does NOT bust this message's cache entry.
  const namesUnrelatedChange: Record<string, string> = { bob: "Robert", carol: "Carol V2" };
  const third = tokenizeMessageWithCache(cache, body, ["bob"], true, namesUnrelatedChange);
  assert.equal(third, first);
  assert.equal(cache.hits, 2);

  // Renaming a referenced mentioned identity invalidates key and updates label.
  const namesBobRenamed: Record<string, string> = { bob: "Bobby", carol: "Carol V2" };
  const fourth = tokenizeMessageWithCache(cache, body, ["bob"], true, namesBobRenamed);
  assert.notEqual(fourth, first);
  assert.equal(cache.misses, 2);
  const bobToken = fourth.mentionTokens.find((t) => t.kind === "mention_user");
  assert.equal(bobToken?.label, "@Bobby");

  // Clear wipes global cache completely.
  clearMessageTokenCache();
  tokenizeMessageWithCache(messageTokenCache, "secret dm", undefined, false, undefined);
  assert.equal(messageTokenCache.size, 1);
  clearMessageTokenCache();
  assert.equal(messageTokenCache.size, 0);
});

test("MumboWebClientController isolates high-frequency mic telemetry and speaking updates from App subscribers", async () => {
  const { factory } = makeRoomFactory();
  const transport = new LiveKitWebVoiceTransport({ roomFactory: factory });
  const env = makeFakeMicEnv();
  const preview = new LocalMicPreviewController(env.deps);
  const controller = new MumboWebClientController({
    transport,
    roomFactory: factory,
    localMicPreview: preview,
  });

  // Confirm structural change helper ignores rms/peak/level jitter.
  const basePreview: LocalMicPreviewState = {
    status: "active",
    active: true,
    rms: 0.1,
    peak: 0.2,
    level: 0.15,
    gateOpen: false,
    permissionError: null,
    inputDevices: [],
    outputDevices: [],
  };
  assert.equal(
    isLocalMicPreviewStructuralChange(basePreview, { ...basePreview, rms: 0.4, peak: 0.7, level: 0.6 }),
    false,
  );
  assert.equal(
    isLocalMicPreviewStructuralChange(basePreview, { ...basePreview, gateOpen: true }),
    true,
  );

  let mainUpdates = 0;
  let micUpdates = 0;
  let speakingUpdates = 0;
  const speakingEvents: SpeakingStateSnapshot[] = [];

  const unsubMain = controller.subscribe(() => {
    mainUpdates += 1;
  });
  const unsubMic = controller.subscribeLocalMicPreview(() => {
    micUpdates += 1;
  });
  const unsubSpeaking = controller.subscribeSpeakingState((s) => {
    speakingUpdates += 1;
    speakingEvents.push(s);
  });

  // Start mic preview (structural transition from idle -> starting -> active).
  controller.openPreferences("audio");
  await flushMicrotasks();
  const mainAfterStart = mainUpdates;
  const micAfterStart = micUpdates;

  // Push 20 high-frequency meter ticks with sub-gate amplitudes (gateOpen stays false).
  for (let i = 1; i <= 20; i += 1) {
    env.setNowMs(1000 + i * 50);
    env.setSamples(0.001 + (i % 5) * 0.002);
    env.tickMeter();
  }
  assert.equal(
    mainUpdates,
    mainAfterStart,
    "High-frequency rms/peak/level ticks must trigger 0 main-state subscriber notifications",
  );
  assert.equal(
    micUpdates - micAfterStart,
    20,
    "All 20 meter ticks must reach dedicated subscribeLocalMicPreview subscribers",
  );
  assert.ok(controller.getState().localMicPreview.level >= 0);

  // Connect to a voice channel with an isolated controller/transport/preview
  // and verify speaking fan-out isolation.
  const { factory: voiceFactory, getRoom: getVoiceRoom } = makeRoomFactory();
  const voiceTransport = new LiveKitWebVoiceTransport({ roomFactory: voiceFactory });
  const voiceEnv = makeFakeMicEnv();
  const voicePreview = new LocalMicPreviewController(voiceEnv.deps);
  const fetchMock: typeof fetch = async (input) => {
    const url = String(input);
    if (url.endsWith("/healthz")) return new Response(JSON.stringify({ status: "ok" }), { status: 200 });
    if (url.endsWith("/api/v1/server")) {
      return new Response(
        JSON.stringify({
          name: "Perf Test",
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
          expires_at: "2026-12-25T01:00:00Z",
        }),
        { status: 200 },
      );
    }
    return new Response("not found", { status: 404 });
  };

  const controllerWithFetch = new MumboWebClientController({
    transport: voiceTransport,
    roomFactory: voiceFactory,
    fetchImpl: fetchMock,
    localMicPreview: voicePreview,
  });
  controllerWithFetch.setDisplayName("Alice");
  controllerWithFetch.setIdentity("alice");
  await controllerWithFetch.connectToServer("http://127.0.0.1:8080");
  await controllerWithFetch.joinChannel("root");

  let voiceMainUpdates = 0;
  let voiceSpeakingUpdates = 0;
  controllerWithFetch.subscribe(() => {
    voiceMainUpdates += 1;
  });
  controllerWithFetch.subscribeSpeakingState(() => {
    voiceSpeakingUpdates += 1;
  });
  const baseMain = voiceMainUpdates;
  const baseSpeaking = voiceSpeakingUpdates;

  // Distinct speaking update notifies speaking subscribers ONLY (0 App/ChatPane updates).
  getVoiceRoom()!.emit("activeSpeakersChanged", [{ identity: "bob" }]);
  assert.equal(voiceSpeakingUpdates - baseSpeaking, 1);
  assert.equal(voiceMainUpdates - baseMain, 0);

  // Duplicate / reordered speaking sets emit 0 notifications anywhere.
  getVoiceRoom()!.emit("activeSpeakersChanged", [{ identity: "bob" }, { identity: "bob" }]);
  assert.equal(voiceSpeakingUpdates - baseSpeaking, 1);
  assert.equal(voiceMainUpdates - baseMain, 0);

  // Another distinct speaking update notifies speaking subscribers only.
  getVoiceRoom()!.emit("activeSpeakersChanged", [{ identity: "carol" }, { identity: "bob" }]);
  assert.equal(voiceSpeakingUpdates - baseSpeaking, 2);
  assert.equal(voiceMainUpdates - baseMain, 0);

  // Order-insensitive equality check.
  assert.equal(areSpeakerSetsEqual(["bob", "carol"], ["carol", "bob", "bob"]), true);
  assert.equal(areSpeakerSetsEqual(["bob"], ["carol"]), false);

  // Disconnecting clears the shared message tokenization cache (DM privacy invariant).
  tokenizeMessageWithCache(messageTokenCache, "decrypted secret DM", undefined, false, undefined);
  assert.ok(messageTokenCache.size > 0);
  await controllerWithFetch.disconnectServer();
  assert.equal(messageTokenCache.size, 0);

  unsubMain();
  unsubMic();
  unsubSpeaking();
  assert.ok(speakingUpdates >= 1);
  assert.ok(speakingEvents.length >= 1);
  controllerWithFetch.dispose();
  controller.dispose();
});

test("createRafCoalescer coalesces burst calls into one frame flush and PASSIVE_SCROLL_LISTENER_OPTIONS is passive", () => {
  assert.deepEqual(PASSIVE_SCROLL_LISTENER_OPTIONS, { passive: true });

  let nextId = 1;
  const queued = new Map<number, (ts: number) => void>();
  let flushed = 0;

  const coalescer = createRafCoalescer(
    () => {
      flushed += 1;
    },
    {
      requestFrame: (cb) => {
        const id = nextId++;
        queued.set(id, cb);
        return id;
      },
      cancelFrame: (id) => {
        queued.delete(id);
      },
    },
  );

  for (let i = 0; i < 10; i += 1) {
    coalescer.schedule();
  }
  assert.equal(coalescer.isPending(), true);
  assert.equal(queued.size, 1);
  assert.equal(flushed, 0);

  const firstCb = queued.values().next().value;
  queued.clear();
  firstCb?.(16);
  assert.equal(flushed, 1);
  assert.equal(coalescer.isPending(), false);

  // Cancel prevents pending flush from firing.
  coalescer.schedule();
  assert.equal(queued.size, 1);
  coalescer.cancel();
  assert.equal(queued.size, 0);
  assert.equal(coalescer.isPending(), false);
  // Scheduling after cancel is a no-op.
  coalescer.schedule();
  assert.equal(queued.size, 0);
});

test("row equality helpers skip unrelated updates and invalidate only affected rows", () => {
  const entryA: ChatMessageEntry = {
    id: "m1",
    channelId: "ch1",
    kind: "chat",
    senderId: "bob",
    senderName: "Bob",
    body: "hello",
    attachmentIds: ["att-1"],
    sentAtIso: "2026-12-26T00:00:00Z",
    status: "sent",
  };
  const groups = groupChatMessages([entryA], "alice");
  const att1: Attachment = {
    id: "att-1",
    mime_type: "image/png",
    width: 100,
    height: 100,
    size_bytes: 123,
    url: "/api/v1/attachments/att-1",
    thumb_url: "/api/v1/attachments/att-1/thumb",
    created_at: "2026-12-26T00:00:00Z",
  };
  const att2: Attachment = { ...att1, id: "att-2" };
  const readyState: OriginalDownloadState = { status: "ready", objectUrl: "blob:1" };
  const downloadingState: OriginalDownloadState = { status: "downloading" };

  const baseGroupProps: ChatGroupRowComparable = {
    group: groups[0],
    isDirectMode: false,
    selfIdentity: "alice",
    locale: "en-US",
    cacheEpoch: 1,
    retentionSeconds: null,
    isVoiceCallActive: true,
    isDeafened: false,
    ignoredIdentities: [],
    displayNameByIdentity: { bob: "Bob" },
    presenceAvatarUrlByIdentity: {},
    attachmentsById: { "att-1": att1 },
    originalDownloadStatesById: { "att-1": readyState },
    watermarksByMessageId: {},
    channelReadCursors: [],
    directPeerReceiptsByPeer: {},
    participants: [],
    historySenderNames: { bob: "Bob" },
  };

  // Unrelated attachment or unrelated message watermark keeps group row equal.
  assert.equal(
    areChatGroupRowPropsEqual(baseGroupProps, {
      ...baseGroupProps,
      attachmentsById: { "att-1": att1, "att-2": att2 },
      originalDownloadStatesById: { "att-1": readyState, "att-2": downloadingState },
      watermarksByMessageId: { m999: [] },
    }),
    true,
  );

  // Updating this group's referenced attachment invalidates the row.
  assert.equal(
    areChatGroupRowPropsEqual(baseGroupProps, {
      ...baseGroupProps,
      originalDownloadStatesById: { "att-1": downloadingState },
    }),
    false,
  );

  // Participant row equality isolates speaking ring changes to the speaking user.
  const aliceRow: ParticipantRowComparable = {
    channelId: "ch1",
    identity: "alice",
    displayName: "Alice",
    isSelf: true,
    isMuted: false,
    isTalking: false,
    canDragMove: false,
    hasFailedAvatar: false,
    isDraggingThis: false,
    depth: 0,
  };
  const bobRow: ParticipantRowComparable = {
    ...aliceRow,
    identity: "bob",
    displayName: "Bob",
    isSelf: false,
  };
  assert.equal(areParticipantRowPropsEqual(aliceRow, { ...aliceRow, isTalking: true }), false);
  assert.equal(areParticipantRowPropsEqual(bobRow, { ...bobRow }), true);

  // Channel row equality ignores unrelated speaking/telemetry state.
  const chRow: ChannelRowComparable = {
    channelId: "ch1",
    name: "Lobby",
    description: "",
    maxUsers: 0,
    memberCount: 2,
    e2eeEnabled: true,
    e2eeMode: "required",
    depth: 0,
    hasChildren: true,
    isExpanded: true,
    isSelected: true,
    isCurrent: true,
    isSwitching: false,
    liveCount: 0,
    unreadCount: 0,
    mentionUnreadCount: 0,
    isDropTarget: false,
    isDropDenied: false,
  };
  assert.equal(areChannelRowPropsEqual(chRow, { ...chRow }), true);
  assert.equal(areChannelRowPropsEqual(chRow, { ...chRow, unreadCount: 3 }), false);

  // Compile-time type check helper confirming WebAppViewState compatibility.
  const assertStateType = (s: Pick<WebAppViewState, "activeSpeakerIds" | "localMicPreview">) => s;
  assert.equal(typeof assertStateType, "function");
});

test("theme.css removes per-row backdrop-filter inside .chat-scroll while preserving static glass chrome and containment", () => {
  const css = readFileSync(join(WEB_ROOT, "src/styles/theme.css"), "utf8");

  const forbiddenBlurSelectors = [
    ".chat-bubble",
    ".chat-sender",
    ".chat-system-pill",
    ".chat-attachment-card",
    ".chat-typing-bubble",
    ".chat-stack-counter",
    ".chat-stack-grid-btn",
    ".chat-stack-chevron",
    ".chat-original-badge",
  ];
  for (const selector of forbiddenBlurSelectors) {
    const bodies = extractCssRuleBodies(css, selector);
    assert.ok(bodies.length > 0, `Expected CSS rule for ${selector}`);
    for (const body of bodies) {
      assert.equal(
        /backdrop-filter\s*:/i.test(body),
        false,
        `${selector} inside .chat-scroll must not declare backdrop-filter`,
      );
    }
  }

  const groupBlockBodies = extractCssRuleBodies(css, ".chat-group-block");
  assert.ok(groupBlockBodies.length > 0, "Expected CSS rule for .chat-group-block");
  const combinedGroupBlock = groupBlockBodies.join("\n");
  assert.match(combinedGroupBlock, /content-visibility\s*:\s*auto/);
  assert.match(combinedGroupBlock, /contain-intrinsic-size\s*:/);

  const chatScrollBodies = extractCssRuleBodies(css, ".chat-scroll");
  assert.ok(chatScrollBodies.length > 0, "Expected CSS rule for .chat-scroll");
  const combinedChatScroll = chatScrollBodies.join("\n");
  assert.match(combinedChatScroll, /overscroll-behavior-y\s*:\s*contain/);
  assert.match(combinedChatScroll, /touch-action\s*:\s*pan-y/);

  const swipeRevealBodies = extractCssRuleBodies(css, ".chat-scroll.revealing-timestamps .chat-group");
  assert.ok(swipeRevealBodies.length > 0, "Expected CSS rule for .chat-scroll.revealing-timestamps .chat-group");
  const combinedSwipeReveal = swipeRevealBodies.join("\n");
  assert.match(combinedSwipeReveal, /transition\s*:\s*none/);
  assert.match(combinedSwipeReveal, /translate3d\(\s*var\(--swipe-offset-x/);

  const retainedGlassSelectors = [
    ".app-toolbar",
    ".chat-header",
    ".dm-thread-header",
    ".chat-composer-field",
    ".glass-modal",
  ];
  for (const selector of retainedGlassSelectors) {
    const bodies = extractCssRuleBodies(css, selector);
    assert.ok(bodies.length > 0, `Expected CSS rule for ${selector}`);
    assert.ok(
      bodies.some((b) => /backdrop-filter\s*:/i.test(b)),
      `Static glass chrome ${selector} must retain backdrop-filter`,
    );
  }
});

test("passive scroll listener, token cache clearing, and AudioMeterBar placement invariants", () => {
  const chatSrc = readFileSync(join(WEB_ROOT, "src/app/ChatPane.tsx"), "utf8");
  const channelTreeSrc = readFileSync(join(WEB_ROOT, "src/app/ChannelTreePane.tsx"), "utf8");
  const appSrc = readFileSync(join(WEB_ROOT, "src/app/App.tsx"), "utf8");
  const controllerSrc = readFileSync(join(WEB_ROOT, "src/app/client-controller.ts"), "utf8");

  assert.ok(chatSrc.includes("PASSIVE_SCROLL_LISTENER_OPTIONS"));
  assert.ok(chatSrc.includes("createRafCoalescer"));
  assert.ok(chatSrc.includes("--swipe-offset-x"));
  assert.ok(chatSrc.includes("tokenizeMessageWithCache"));
  assert.ok(channelTreeSrc.includes("PASSIVE_SCROLL_LISTENER_OPTIONS"));
  assert.ok(appSrc.includes("PASSIVE_SCROLL_LISTENER_OPTIONS"));
  assert.ok(appSrc.includes("subscribeLocalMicPreview"));
  assert.ok(appSrc.includes("subscribeSpeakingState"));
  assert.ok(controllerSrc.includes("clearMessageTokenCache()"));

  // AudioMeterBar remains strictly scoped to calibration surfaces.
  assert.equal(chatSrc.includes("AudioMeterBar"), false);
  assert.equal(channelTreeSrc.includes("AudioMeterBar"), false);
  assert.equal(appSrc.includes("AudioMeterBar"), false);
});
