import assert from "node:assert/strict";
import { test } from "node:test";

import {
  AUDIO_PREFS_STORAGE_KEY,
  CHANNEL_SWITCH_ERROR_MAX_LEN,
  CHAT_IMAGE_MAX_HEIGHT_PX,
  CHAT_IMAGE_MAX_WIDTH_PX,
  CHAT_PENDING_IMAGE_MAX_HEIGHT_PX,
  CHAT_PENDING_IMAGE_MAX_WIDTH_PX,
  DEFAULT_AUDIO_PREFERENCES,
  DEFAULT_VAD_LOWER_THRESHOLD,
  DEFAULT_VAD_UPPER_THRESHOLD,
  INITIAL_CHANNEL_SWITCH_STATE,
  INITIAL_SIDEBAR_SEARCH_STATE,
  INITIAL_WEB_APP_STATE,
  SIDEBAR_SEARCH_REVEAL_THRESHOLD_PX,
  SPLIT_ACTIVATE_WIDTH_PX,
  SPLIT_DEACTIVATE_WIDTH_PX,
  SYSTEM_DEFAULT_DEVICE_ID,
  VAD_THRESHOLD_SCALE_VERSION,
  amplitudeToNormalizedDbfs,
  applyPublicEvent,
  applyReadCursorUpdatedEvent,
  audioDevicePickerSelection,
  buildFilteredChannelTree,
  buildParticipantMapByChannel,
  canMoveParticipant,
  canSendComposerDraft,
  classifyLatencyTone,
  collectChannelGalleryAttachmentIds,
  computeImagePreviewSize,
  computeSplitViewEnabled,
  dbfsToNormalized,
  dedupeAndMergeMessages,
  describeMoveError,
  displayMeterLevelDbfs,
  formatAudioProfileBadge,
  formatChannelSwitchPhaseLabel,
  formatQoSRows,
  formatReadReceiptCaption,
  formattedDbfs,
  getConcentricSenderPillMetrics,
  getInitials,
  getUploadedAttachmentIds,
  groupChatMessages,
  hasChannelMovePermission,
  hasInFlightPendingAttachments,
  isChannelFull,
  loadAudioPreferences,
  normalizedToDbfs,
  reduceSidebarSearchState,
  resolveParticipantDragMove,
  resolveSelectedDeviceId,
  sanitizeAvatarUrl,
  sanitizeIdentity,
  sanitizeSwitchErrorMessage,
  saveAudioPreferences,
  shouldFallbackToAdminMove,
  snapVolumeGain,
  systemDefaultDeviceLabel,
  tokenizeSafeMessageLinks,
} from "../src/app/state.ts";
import { MumboWebClientController } from "../src/app/client-controller.ts";
import { LiveKitWebVoiceTransport } from "../src/livekit-transport.ts";
import type { AudioDeviceOption, ChatMessageEntry, PendingAttachmentState, StorageLike } from "../src/app/state.ts";
import type {
  Channel,
  LiveKitEventHandler,
  LiveKitRoomFactory,
  LiveKitRoomLike,
  PresenceParticipant,
} from "../src/index.ts";

const SAMPLE_CHANNELS: Channel[] = [
  {
    id: "root",
    parent_id: null,
    name: "Root",
    description: "",
    position: 0,
    max_users: 0,
    room_name: "mumbo-root",
    created_at: "2026-12-24T00:00:00Z",
  },
  {
    id: "lobby",
    parent_id: "root",
    name: "Lobby",
    description: "Main hangout",
    position: 1,
    max_users: 2,
    audio_profile: "music_hifi",
    room_name: "mumbo-lobby",
    created_at: "2026-12-24T00:00:00Z",
  },
  {
    id: "game",
    parent_id: "root",
    name: "Gaming",
    description: "Squad voice",
    position: 2,
    max_users: 8,
    audio_profile: "low_bandwidth",
    room_name: "mumbo-game",
    created_at: "2026-12-24T00:00:00Z",
  },
];

const SAMPLE_PARTICIPANTS: PresenceParticipant[] = [
  {
    identity: "bob",
    display_name: "Bob",
    channel_id: "lobby",
    room_name: "mumbo-lobby",
    is_muted: false,
    joined_at: "2026-12-24T00:01:00Z",
  },
  {
    identity: "alice",
    display_name: "Alice",
    channel_id: "lobby",
    room_name: "mumbo-lobby",
    is_muted: true,
    joined_at: "2026-12-24T00:00:30Z",
  },
  {
    identity: "ghost",
    display_name: "Hidden Recorder",
    channel_id: "lobby",
    room_name: "mumbo-lobby",
    is_muted: true,
    hidden: true,
    joined_at: "2026-12-24T00:00:00Z",
  },
];

test("classifyLatencyTone and isChannelFull follow NeoMumble design-tokens thresholds", () => {
  assert.equal(classifyLatencyTone(null), "unknown");
  assert.equal(classifyLatencyTone(-1), "unknown");
  assert.equal(classifyLatencyTone(42), "good");
  assert.equal(classifyLatencyTone(125), "good");
  assert.equal(classifyLatencyTone(126), "warn");
  assert.equal(classifyLatencyTone(250), "warn");
  assert.equal(classifyLatencyTone(251), "bad");

  assert.equal(isChannelFull({ max_users: 0 }, 50), false);
  assert.equal(isChannelFull({ max_users: 2 }, 1), false);
  assert.equal(isChannelFull({ max_users: 2 }, 2), true);
  assert.equal(isChannelFull({ max_users: 2 }, 3), true);
});

test("snapVolumeGain snaps magnetically to 1.0 and clamps to [0, 2]", () => {
  assert.equal(snapVolumeGain(1.02), 1.0);
  assert.equal(snapVolumeGain(0.976), 1.0);
  assert.equal(snapVolumeGain(1.05), 1.05);
  assert.equal(snapVolumeGain(0.5), 0.5);
  assert.equal(snapVolumeGain(-1), 0.0);
  assert.equal(snapVolumeGain(4.2), 2.0);
  assert.equal(snapVolumeGain(Number.NaN), 1.0);
});

test("computeSplitViewEnabled enforces ChannelView hysteresis (602px / 626px)", () => {
  assert.equal(SPLIT_DEACTIVATE_WIDTH_PX, 602);
  assert.equal(SPLIT_ACTIVATE_WIDTH_PX, 626);
  assert.equal(computeSplitViewEnabled(610, true), true);
  assert.equal(computeSplitViewEnabled(601, true), false);
  assert.equal(computeSplitViewEnabled(615, false), false);
  assert.equal(computeSplitViewEnabled(627, false), true);
});

test("participant map hides hidden users and channel filter matches participant names", () => {
  const byChan = buildParticipantMapByChannel(SAMPLE_PARTICIPANTS);
  assert.deepEqual(
    byChan.lobby.map((p) => p.identity),
    ["alice", "bob"],
  );

  const filtered = buildFilteredChannelTree(SAMPLE_CHANNELS, SAMPLE_PARTICIPANTS, "alice");
  assert.equal(filtered.length, 1);
  assert.equal(filtered[0].channel.id, "root");
  assert.deepEqual(
    filtered[0].children.map((c) => c.channel.id),
    ["lobby"],
  );
});

test("applyPublicEvent handles channel CRUD and presence updates deterministically", () => {
  const extra: Channel = {
    id: "music",
    parent_id: "root",
    name: "Music",
    description: "",
    position: 3,
    max_users: 4,
    room_name: "mumbo-music",
    created_at: "2026-12-24T00:05:00Z",
  };
  const created = applyPublicEvent(SAMPLE_CHANNELS, SAMPLE_PARTICIPANTS, {
    id: 1,
    timestamp: "2026-12-24T00:05:00Z",
    type: "channel_created",
    channel: extra,
  });
  assert.equal(created.channels.length, 4);

  const updated = applyPublicEvent(created.channels, created.participants, {
    id: 2,
    timestamp: "2026-12-24T00:06:00Z",
    type: "channel_updated",
    channel: { ...extra, name: "Studio" },
  });
  assert.equal(updated.channels.find((c) => c.id === "music")?.name, "Studio");

  const deleted = applyPublicEvent(updated.channels, updated.participants, {
    id: 3,
    timestamp: "2026-12-24T00:07:00Z",
    type: "channel_deleted",
    channel_id: "lobby",
  });
  assert.equal(deleted.channels.some((c) => c.id === "lobby"), false);
  assert.equal(deleted.participants.length, 0);

  const presence = applyPublicEvent(SAMPLE_CHANNELS, [], {
    id: 4,
    timestamp: "2026-12-24T00:08:00Z",
    type: "presence_updated",
    participants: SAMPLE_PARTICIPANTS.slice(0, 1),
  });
  assert.equal(presence.participants.length, 1);
});

test("groupChatMessages merges consecutive sender messages and deduplicates system pills", () => {
  const entries: ChatMessageEntry[] = [
    {
      id: "1",
      channelId: "lobby",
      kind: "system",
      senderId: "system",
      senderName: "System",
      body: "Joined Lobby",
      sentAtIso: "2026-12-24T10:00:00Z",
      status: "sent",
    },
    {
      id: "2",
      channelId: "lobby",
      kind: "system",
      senderId: "system",
      senderName: "System",
      body: "Joined Lobby",
      sentAtIso: "2026-12-24T10:00:01Z",
      status: "sent",
    },
    {
      id: "3",
      channelId: "lobby",
      kind: "chat",
      senderId: "alice",
      senderName: "Alice",
      body: "hello",
      sentAtIso: "2026-12-24T10:00:10Z",
      status: "sent",
    },
    {
      id: "4",
      channelId: "lobby",
      kind: "chat",
      senderId: "alice",
      senderName: "Alice",
      body: "same minute",
      sentAtIso: "2026-12-24T10:00:40Z",
      status: "sent",
    },
    {
      id: "5",
      channelId: "lobby",
      kind: "chat",
      senderId: "alice",
      senderName: "Alice",
      body: "next minute",
      sentAtIso: "2026-12-24T10:01:05Z",
      status: "sent",
    },
  ];
  const groups = groupChatMessages(entries, "alice");
  assert.equal(groups.length, 2);
  assert.equal(groups[0].kind, "system");
  assert.equal(groups[1].isSelf, true);
  assert.equal(groups[1].items.length, 3);
  assert.equal(groups[1].items[0].showTimestamp, false);
  assert.equal(groups[1].items[1].showTimestamp, true);
  assert.equal(groups[1].items[2].showTimestamp, true);
});

test("tokenizeSafeMessageLinks, QoS formatting, badges, and identity helpers", () => {
  const segments = tokenizeSafeMessageLinks(
    "See https://example.com/docs and javascript:alert(1) here",
  );
  assert.deepEqual(segments, [
    { type: "text", value: "See " },
    { type: "link", value: "https://example.com/docs" },
    { type: "text", value: " and javascript:alert(1) here" },
  ]);

  const rows = formatQoSRows({
    connection_quality: "excellent",
    rtt_ms: 18.4,
    jitter_ms: 1.2,
    packet_loss_ratio: 0.0025,
    bitrate_kbps: 48.0,
    audio_codec: "opus",
    transport_type: "udp",
    ice_state: "connected",
    updated_at: "2026-12-24T10:00:00Z",
  });
  assert.equal(rows.find((r) => r.label === "RTT")?.value, "18.4 ms");
  assert.equal(rows.find((r) => r.label === "RTT")?.tone, "good");
  assert.equal(rows.find((r) => r.label === "Packet Loss")?.value, "0.25%");
  assert.equal(rows.find((r) => r.label === "Codec")?.value, "OPUS");
  assert.equal(formatQoSRows(null).find((r) => r.label === "Quality")?.value, "Unavailable");

  assert.equal(formatAudioProfileBadge("music_hifi"), "Hi-Fi");
  assert.equal(formatAudioProfileBadge("low_bandwidth"), "Low BW");
  assert.equal(formatAudioProfileBadge("voice"), null);

  assert.equal(sanitizeIdentity("Alice Wonder!"), "alice-wonder");
  assert.match(sanitizeIdentity("   "), /^guest-/);
  assert.equal(getInitials("Alice Wonder"), "AW");
  assert.equal(getInitials("Bob"), "BO");
  assert.equal(getInitials(""), "?");
});

test("logarithmic dBFS conversions, default thresholds, and legacy linear threshold migration", () => {
  assert.equal(dbfsToNormalized(0), 1.0);
  assert.equal(dbfsToNormalized(-60), 0.0);
  assert.equal(dbfsToNormalized(-45), 0.25);
  assert.equal(dbfsToNormalized(-30), 0.5);
  assert.equal(dbfsToNormalized(Number.NaN), 0.0);

  assert.equal(normalizedToDbfs(1.0), 0);
  assert.equal(normalizedToDbfs(0.5), -30);
  assert.equal(normalizedToDbfs(0.25), -45);
  assert.equal(normalizedToDbfs(0.0), -60);
  assert.equal(normalizedToDbfs(Number.POSITIVE_INFINITY), -60);

  assert.equal(amplitudeToNormalizedDbfs(1.0), 1.0);
  assert.equal(amplitudeToNormalizedDbfs(0.0), 0.0);
  assert.equal(amplitudeToNormalizedDbfs(-0.5), 0.0);
  assert.equal(amplitudeToNormalizedDbfs(Number.NaN), 0.0);
  assert.ok(Math.abs(amplitudeToNormalizedDbfs(0.1) - (40 / 60)) < 1e-6);
  assert.equal(displayMeterLevelDbfs(0, 0), 0);
  assert.equal(displayMeterLevelDbfs(0.5, 1.0), 1.0);

  assert.equal(formattedDbfs(1.0), "0 dBFS");
  assert.equal(formattedDbfs(0.5), "-30 dBFS");
  assert.equal(formattedDbfs(0.25), "-45 dBFS");
  assert.equal(formattedDbfs(0.0), "-60 dBFS");
  assert.equal(formattedDbfs(0.0, { showInfinityAtFloor: true }), "-∞ dBFS");

  assert.equal(DEFAULT_AUDIO_PREFERENCES.vadLowerThreshold, DEFAULT_VAD_LOWER_THRESHOLD);
  assert.equal(DEFAULT_AUDIO_PREFERENCES.vadUpperThreshold, DEFAULT_VAD_UPPER_THRESHOLD);
  assert.equal(DEFAULT_AUDIO_PREFERENCES.vadLowerThreshold, 0.25);
  assert.equal(DEFAULT_AUDIO_PREFERENCES.vadUpperThreshold, 0.5);
  assert.equal(DEFAULT_AUDIO_PREFERENCES.audioBitrateBps, 128_000);
  assert.equal(DEFAULT_AUDIO_PREFERENCES.hiResAudioEnabled, false);
  assert.equal(DEFAULT_AUDIO_PREFERENCES.autoGainControlEnabled, true);

  // Legacy unversioned linear thresholds migrate cleanly to log-dBFS defaults.
  const store = new Map<string, string>();
  const storage: StorageLike = {
    getItem: (k) => store.get(k) ?? null,
    setItem: (k, v) => {
      store.set(k, v);
    },
  };
  storage.setItem(
    AUDIO_PREFS_STORAGE_KEY,
    JSON.stringify({
      vadLowerThreshold: 0.08,
      vadUpperThreshold: 0.25,
      audioBitrateBps: 192_000,
    }),
  );
  const migrated = loadAudioPreferences(storage);
  assert.equal(migrated.vadThresholdScaleVersion, VAD_THRESHOLD_SCALE_VERSION);
  assert.equal(migrated.vadLowerThreshold, 0.25);
  assert.equal(migrated.vadUpperThreshold, 0.5);
  assert.equal(migrated.audioBitrateBps, 192_000);

  // Subsequent versioned loads preserve custom log-dBFS thresholds.
  saveAudioPreferences(
    { ...migrated, vadLowerThreshold: 0.3, vadUpperThreshold: 0.6, hiResAudioEnabled: true },
    storage,
  );
  const reloaded = loadAudioPreferences(storage);
  assert.equal(reloaded.vadLowerThreshold, 0.3);
  assert.equal(reloaded.vadUpperThreshold, 0.6);
  assert.equal(reloaded.hiResAudioEnabled, true);
});

test("System Default device picker helpers never return blank and fall back cleanly", () => {
  const devices: AudioDeviceOption[] = [
    { deviceId: "mic-a", label: "Built-in Mic", kind: "audioinput", isDefault: true },
    { deviceId: "mic-b", label: "USB Mic", kind: "audioinput" },
  ];

  assert.equal(systemDefaultDeviceLabel([]), "System Default");
  assert.equal(systemDefaultDeviceLabel(devices), "System Default (Built-in Mic)");
  assert.equal(
    systemDefaultDeviceLabel([
      { deviceId: "default", label: "Default", kind: "audioinput", isDefault: true },
    ]),
    "System Default",
  );

  assert.equal(audioDevicePickerSelection(null, devices), SYSTEM_DEFAULT_DEVICE_ID);
  assert.equal(audioDevicePickerSelection("", devices), SYSTEM_DEFAULT_DEVICE_ID);
  assert.equal(audioDevicePickerSelection("mic-b", devices), "mic-b");
  assert.equal(audioDevicePickerSelection("unplugged-mic", devices), SYSTEM_DEFAULT_DEVICE_ID);
  assert.equal(audioDevicePickerSelection("mic-b", []), SYSTEM_DEFAULT_DEVICE_ID);

  assert.equal(resolveSelectedDeviceId(SYSTEM_DEFAULT_DEVICE_ID, devices), null);
  assert.equal(resolveSelectedDeviceId("mic-b", devices), "mic-b");
  assert.equal(resolveSelectedDeviceId("unplugged-mic", devices), null);
});

test("chat state supports attachmentIds, pendingAttachmentsByChannel, and composer gating", () => {
  assert.deepEqual(INITIAL_WEB_APP_STATE.attachmentsById, {});
  assert.deepEqual(INITIAL_WEB_APP_STATE.pendingAttachmentsByChannel, {});

  const attA = "att_0123456789abcdef0123456789abcdef";
  const attB = "att_fedcba9876543210fedcba9876543210";

  const uploaded: PendingAttachmentState = {
    localId: "p-1",
    channelId: "lobby",
    filename: "shot.jpg",
    mimeType: "image/jpeg",
    previewUrl: "blob:p1",
    status: "uploaded",
    progress: 1,
    attachment: {
      id: attA,
      mime_type: "image/jpeg",
      width: 1200,
      height: 800,
      size_bytes: 51200,
      url: `/api/v1/attachments/${attA}`,
      thumb_url: `/api/v1/attachments/${attA}?variant=thumb`,
      created_at: "2026-12-25T00:00:00Z",
    },
  };
  const uploading: PendingAttachmentState = {
    localId: "p-2",
    channelId: "lobby",
    filename: "next.png",
    mimeType: "image/png",
    previewUrl: "blob:p2",
    status: "uploading",
    progress: 0.5,
  };

  assert.deepEqual(getUploadedAttachmentIds([uploaded, uploading]), [attA]);
  assert.equal(hasInFlightPendingAttachments([uploaded]), false);
  assert.equal(hasInFlightPendingAttachments([uploaded, uploading]), true);
  // Image-only send allowed once uploaded, blocked while in flight.
  assert.equal(canSendComposerDraft("", [uploaded]), true);
  assert.equal(canSendComposerDraft("hello", [uploaded, uploading]), false);
  assert.equal(canSendComposerDraft("   ", []), false);

  const entries: ChatMessageEntry[] = [
    {
      id: "m1",
      channelId: "lobby",
      kind: "chat",
      senderId: "alice",
      senderName: "Alice",
      body: "",
      attachmentIds: [attA],
      sentAtIso: "2026-12-25T10:00:00Z",
      status: "sent",
    },
    {
      id: "m2",
      channelId: "lobby",
      kind: "chat",
      senderId: "alice",
      senderName: "Alice",
      body: "follow-up",
      attachmentIds: [attA, attB, "bad-id"],
      sentAtIso: "2026-12-25T10:00:10Z",
      status: "sent",
    },
  ];
  const groups = groupChatMessages(entries, "alice");
  assert.equal(groups.length, 1);
  assert.deepEqual(groups[0].items[0].entry.attachmentIds, [attA]);
  assert.deepEqual(collectChannelGalleryAttachmentIds(entries), [attA, attB]);
});

test("channelSwitch initial state, phase labels, and error redaction/cap match Apple benchmark", () => {
  assert.deepEqual(INITIAL_WEB_APP_STATE.channelSwitch, INITIAL_CHANNEL_SWITCH_STATE);
  assert.equal(INITIAL_CHANNEL_SWITCH_STATE.phase, "idle");
  assert.equal(INITIAL_CHANNEL_SWITCH_STATE.generation, 0);
  assert.equal(INITIAL_CHANNEL_SWITCH_STATE.progress, 0);
  assert.equal(formatChannelSwitchPhaseLabel("requesting_token"), "Preparing…");
  assert.equal(formatChannelSwitchPhaseLabel("connecting_media"), "Connecting…");
  assert.equal(formatChannelSwitchPhaseLabel("finalizing"), "Finalizing…");
  assert.equal(formatChannelSwitchPhaseLabel("ready"), "Connected");
  assert.equal(formatChannelSwitchPhaseLabel("failed"), "Switch failed");
  assert.equal(formatChannelSwitchPhaseLabel("idle"), "");

  const fakeJwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhbGljZSJ9.signaturepart";
  const cleaned = sanitizeSwitchErrorMessage(
    `Join failed\nwith token ${fakeJwt}\tand Bearer secretTok123\n${"x".repeat(400)}`,
    ["secretTok123"],
  );
  assert.equal(cleaned.includes("\n"), false);
  assert.equal(cleaned.includes("\t"), false);
  assert.equal(cleaned.includes(fakeJwt), false);
  assert.equal(cleaned.includes("secretTok123"), false);
  assert.ok(cleaned.length <= CHANNEL_SWITCH_ERROR_MAX_LEN);

  // URL query-param and key-value secrets must be scrubbed too.
  const urlCleaned = sanitizeSwitchErrorMessage(
    "Connect failed for wss://lk.example.com/rtc?token=rawQTok&access_token=acc123&api_key=ak999&secret=sec777&key=k555&sig=s333&stream_key=sk111",
  );
  for (const leaked of ["rawQTok", "acc123", "ak999", "sec777", "k555", "s333", "sk111"]) {
    assert.equal(urlCleaned.includes(leaked), false, `expected ${leaked} to be redacted in: ${urlCleaned}`);
  }
  assert.ok(urlCleaned.includes("token=[REDACTED]"));

  // URL fragments, bracketed pairs, and quoted values with spaces must be scrubbed too.
  for (const sample of [
    { input: "wss://lk.example.com/rtc#token=fragSecret", leak: "fragSecret" },
    { input: "https://example.com/#access_token=fragAcc&id_token=fragId", leak: "fragAcc" },
    { input: "https://example.com/#access_token=fragAcc&id_token=fragId", leak: "fragId" },
    { input: "https://example.com/?x=1#sig=fragSig", leak: "fragSig" },
    { input: "auth failed [token=brkSecret]", leak: "brkSecret" },
    { input: 'bad token="spaced secret"', leak: "spaced secret" },
  ]) {
    const out = sanitizeSwitchErrorMessage(sample.input);
    assert.equal(out.includes(sample.leak), false, `expected ${sample.leak} redacted in: ${out}`);
    assert.ok(out.includes("[REDACTED]"), `expected [REDACTED] marker in: ${out}`);
  }
});

class MockSwitchRoom implements LiveKitRoomLike {
  disconnectCalls = 0;
  connectCalls: Array<{ url: string; token: string }> = [];
  private readonly handlers = new Map<string, Set<LiveKitEventHandler>>();
  readonly localParticipant = {
    identity: "alice",
    audioTrackPublications: new Map(),
    setMicrophoneEnabled: async () => {},
  };

  async connect(url: string, token: string): Promise<void> {
    this.connectCalls.push({ url, token });
  }
  async disconnect(): Promise<void> {
    this.disconnectCalls += 1;
  }
  on(event: string, handler: LiveKitEventHandler): void {
    const set = this.handlers.get(event) ?? new Set<LiveKitEventHandler>();
    set.add(handler);
    this.handlers.set(event, set);
  }
  off(event: string, handler: LiveKitEventHandler): void {
    this.handlers.get(event)?.delete(handler);
  }
}

test("MumboWebClientController enforces A->B->C latest-wins switching and non-blocking serverConnectGen-guarded refresh", async () => {
  const rooms: MockSwitchRoom[] = [];
  const roomFactory: LiveKitRoomFactory = {
    createRoom: () => {
      const r = new MockSwitchRoom();
      rooms.push(r);
      return r;
    },
  };

  const pendingTokenResolvers = new Map<string, (res: Response) => void>();
  const slowRefreshResolvers: Array<(res: Response) => void> = [];
  let refreshCount = 0;

  const jsonResponse = (body: unknown, status = 200) =>
    new Response(JSON.stringify(body), {
      status,
      headers: { "Content-Type": "application/json" },
    });

  const channels: Channel[] = [
    {
      id: "ch-a",
      parent_id: null,
      name: "Studio A",
      description: "",
      position: 0,
      max_users: 0,
      room_name: "mumbo-studio-a",
      created_at: "2026-12-25T00:00:00Z",
    },
    {
      id: "ch-b",
      parent_id: null,
      name: "Studio B",
      description: "",
      position: 1,
      max_users: 0,
      room_name: "mumbo-studio-b",
      created_at: "2026-12-25T00:00:00Z",
    },
    {
      id: "ch-c",
      parent_id: null,
      name: "Voice Lounge",
      description: "",
      position: 2,
      max_users: 0,
      room_name: "mumbo-voice-lounge",
      created_at: "2026-12-25T00:00:00Z",
    },
  ];

  const fetchImpl: typeof fetch = async (input) => {
    const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    if (url.endsWith("/healthz")) return jsonResponse({ status: "ok" });
    if (url.endsWith("/api/v1/server")) {
      return jsonResponse({ name: "Demo Server", root_channel_id: "ch-a" });
    }
    if (url.endsWith("/api/v1/channels")) {
      refreshCount += 1;
      if (refreshCount > 1) {
        return new Promise<Response>((resolve) => {
          slowRefreshResolvers.push(resolve);
        });
      }
      return jsonResponse({ channels });
    }
    if (url.endsWith("/api/v1/presence")) {
      return jsonResponse({ participants: [] });
    }
    const tokenMatch = url.match(/\/api\/v1\/channels\/([^/]+)\/token$/);
    if (tokenMatch) {
      const chId = decodeURIComponent(tokenMatch[1]);
      return new Promise<Response>((resolve) => {
        pendingTokenResolvers.set(chId, resolve);
      });
    }
    return jsonResponse({}, 404);
  };

  const transport = new LiveKitWebVoiceTransport({ roomFactory });
  const controller = new MumboWebClientController({
    transport,
    fetchImpl,
    storage: null,
  });

  try {
    controller.setDisplayName("Alice");
    const connected = await controller.connectToServer("http://127.0.0.1:8080");
    assert.equal(connected, true);

    const waitForTokenRequest = async (channelId: string): Promise<void> => {
      for (let i = 0; i < 50; i += 1) {
        if (pendingTokenResolvers.has(channelId)) return;
        await new Promise((r) => setTimeout(r, 1));
      }
      throw new Error(`Timed out waiting for token request for ${channelId}`);
    };

    // Kick off rapid A -> B -> C switches, letting each reach requestJoinToken so
    // stale in-flight tokens actually resolve out of order against the winner C.
    const switchA = controller.joinChannel("ch-a");
    assert.equal(controller.getState().channelSwitch.phase, "requesting_token");
    assert.equal(controller.getState().channelSwitch.targetChannelId, "ch-a");
    assert.equal(controller.getState().channelSwitch.targetChannelName, "Studio A");
    await waitForTokenRequest("ch-a");

    const switchB = controller.joinChannel("ch-b");
    assert.equal(controller.getState().channelSwitch.targetChannelId, "ch-b");
    await waitForTokenRequest("ch-b");

    const switchC = controller.joinChannel("ch-c");
    assert.equal(controller.getState().channelSwitch.targetChannelId, "ch-c");
    assert.equal(controller.getState().channelSwitch.targetChannelName, "Voice Lounge");
    await waitForTokenRequest("ch-c");

    // Start a slow refresh mid-switch; it must NOT block C or clear channelSwitch.
    const refreshPromise = controller.refreshServerData();
    assert.equal(controller.getState().channelSwitch.phase, "requesting_token");
    assert.equal(controller.getState().channelSwitch.targetChannelId, "ch-c");

    // Resolve stale A and B tokens out of order after C starts.
    pendingTokenResolvers.get("ch-a")?.(
      jsonResponse({
        url: "wss://lk.example.com",
        token: "tok-a",
        channel_id: "ch-a",
        room_name: "mumbo-studio-a",
        identity: "alice",
        display_name: "Alice",
      }),
    );
    pendingTokenResolvers.get("ch-b")?.(
      jsonResponse({
        url: "wss://lk.example.com",
        token: "tok-b",
        channel_id: "ch-b",
        room_name: "mumbo-studio-b",
        identity: "alice",
        display_name: "Alice",
      }),
    );
    assert.equal(await switchA, false);
    assert.equal(await switchB, false);
    assert.equal(rooms.length, 0);

    // Now resolve winning C token.
    pendingTokenResolvers.get("ch-c")?.(
      jsonResponse({
        url: "wss://lk.example.com",
        token: "tok-c",
        channel_id: "ch-c",
        room_name: "mumbo-voice-lounge",
        identity: "alice",
        display_name: "Alice",
      }),
    );
    assert.equal(await switchC, true);
    assert.equal(rooms.length, 1);
    assert.equal(controller.getState().joinedChannelId, "ch-c");
    assert.equal(controller.getState().joinedRoomName, "mumbo-voice-lounge");
    assert.equal(controller.getState().channelSwitch.phase, "ready");
    assert.equal(controller.getState().channelSwitch.targetChannelName, "Voice Lounge");

    // Disconnect server BEFORE slow refresh resolves: stale refresh must be discarded.
    await controller.disconnectServer();
    assert.equal(controller.getState().channelSwitch.phase, "idle");
    assert.equal(controller.getState().serverConnected, false);
    assert.equal(controller.getState().channels.length, 0);

    assert.equal(slowRefreshResolvers.length, 1);
    slowRefreshResolvers[0](
      jsonResponse({
        channels: [
          {
            id: "stale",
            parent_id: null,
            name: "Stale Channel",
            description: "",
            position: 0,
            max_users: 0,
            room_name: "mumbo-stale",
            created_at: "2026-12-25T00:00:00Z",
          },
        ],
      }),
    );
    await refreshPromise;
    assert.equal(controller.getState().channels.length, 0);
  } finally {
    controller.dispose();
  }
});

test("MumboWebClientController clears phantom room on failed warm switch, tears down cancelled connect, and aborts on leaveChannel", async () => {
  const rooms: MockSwitchRoom[] = [];
  let failNextConnect = false;
  let shouldHoldConnect = false;
  const heldResolvers: Array<() => void> = [];
  let failTokenChannel: string | null = null;

  const roomFactory: LiveKitRoomFactory = {
    createRoom: () => {
      const r = new MockSwitchRoom();
      const origConnect = r.connect.bind(r);
      r.connect = async (url, token) => {
        if (failNextConnect) {
          failNextConnect = false;
          throw new Error("sfu unreachable?token=leakMe123");
        }
        await origConnect(url, token);
        if (shouldHoldConnect) {
          shouldHoldConnect = false;
          await new Promise<void>((resolve) => {
            heldResolvers.push(resolve);
          });
        }
      };
      rooms.push(r);
      return r;
    },
  };

  const jsonResponse = (body: unknown, status = 200) =>
    new Response(JSON.stringify(body), {
      status,
      headers: { "Content-Type": "application/json" },
    });

  const channels: Channel[] = [
    {
      id: "ch-a",
      parent_id: null,
      name: "Studio A",
      description: "",
      position: 0,
      max_users: 0,
      room_name: "mumbo-studio-a",
      created_at: "2026-12-25T00:00:00Z",
    },
    {
      id: "ch-b",
      parent_id: null,
      name: "Studio B",
      description: "",
      position: 1,
      max_users: 0,
      room_name: "mumbo-studio-b",
      created_at: "2026-12-25T00:00:00Z",
    },
  ];

  const deferredTokenResolvers = new Map<string, (res: Response) => void>();
  let deferTokenFor: string | null = null;

  const fetchImpl: typeof fetch = async (input) => {
    const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    if (url.endsWith("/healthz")) return jsonResponse({ status: "ok" });
    if (url.endsWith("/api/v1/server")) {
      return jsonResponse({ name: "Demo Server", root_channel_id: "ch-a" });
    }
    if (url.endsWith("/api/v1/channels")) return jsonResponse({ channels });
    if (url.endsWith("/api/v1/presence")) return jsonResponse({ participants: [] });
    const match = url.match(/\/api\/v1\/channels\/([^/]+)\/token$/);
    if (match) {
      const chId = decodeURIComponent(match[1]);
      if (chId === failTokenChannel) {
        return jsonResponse({ error: { code: "denied", message: "token fetch failed?api_key=badKey" } }, 500);
      }
      if (chId === deferTokenFor) {
        return new Promise<Response>((resolve) => {
          deferredTokenResolvers.set(chId, resolve);
        });
      }
      return jsonResponse({
        url: "wss://lk.example.com",
        token: `tok-${chId}`,
        channel_id: chId,
        room_name: `mumbo-${chId}`,
        identity: "alice",
        display_name: "Alice",
      });
    }
    return jsonResponse({}, 404);
  };

  const transport = new LiveKitWebVoiceTransport({ roomFactory });
  const controller = new MumboWebClientController({
    transport,
    fetchImpl,
    storage: null,
  });

  try {
    controller.setDisplayName("Alice");
    await controller.connectToServer("http://127.0.0.1:8080");

    // 1. Join A cleanly, then switch A -> B where B fails inside session.connect().
    //    Must NOT leave phantom joinedChannelId: "ch-a".
    assert.equal(await controller.joinChannel("ch-a"), true);
    assert.equal(controller.getState().joinedChannelId, "ch-a");
    failNextConnect = true;
    assert.equal(await controller.joinChannel("ch-b"), false);
    assert.equal(controller.getState().joinedChannelId, null);
    assert.equal(controller.getState().joinedRoomName, null);
    assert.equal(controller.getState().channelSwitch.phase, "failed");
    assert.equal(controller.getState().channelSwitch.errorMessage?.includes("leakMe123"), false);

    // 2. Cancelled switch A in session.connect() when superseding B fails in requestJoinToken():
    //    A must disconnect cleanly instead of staying live as a hot mic.
    shouldHoldConnect = true;
    const switchAPromise = controller.joinChannel("ch-a");
    for (let i = 0; i < 50 && heldResolvers.length === 0; i += 1) {
      await new Promise((r) => setTimeout(r, 1));
    }
    assert.equal(heldResolvers.length, 1);
    const roomA = rooms[rooms.length - 1];
    const disconnectCallsBefore = roomA.disconnectCalls;

    failTokenChannel = "ch-b";
    assert.equal(await controller.joinChannel("ch-b"), false);
    assert.equal(controller.getState().channelSwitch.errorMessage?.includes("badKey"), false);
    failTokenChannel = null;

    heldResolvers[0]();
    assert.equal(await switchAPromise, false);
    assert.ok(roomA.disconnectCalls > disconnectCallsBefore, "cancelled room A must be disconnected");
    assert.equal(controller.getState().joinedChannelId, null);

    // 3. leaveChannel() aborts an in-flight switch and resets channelSwitch to idle.
    shouldHoldConnect = false;
    deferTokenFor = "ch-b";
    const switchWhileLeaving = controller.joinChannel("ch-b");
    for (let i = 0; i < 50 && !deferredTokenResolvers.has("ch-b"); i += 1) {
      await new Promise((r) => setTimeout(r, 1));
    }
    assert.equal(controller.getState().channelSwitch.phase, "requesting_token");
    await controller.leaveChannel();
    assert.equal(controller.getState().channelSwitch.phase, "idle");
    deferredTokenResolvers.get("ch-b")?.(
      jsonResponse({
        url: "wss://lk.example.com",
        token: "tok-late-b",
        channel_id: "ch-b",
        room_name: "mumbo-ch-b",
        identity: "alice",
        display_name: "Alice",
      }),
    );
    assert.equal(await switchWhileLeaving, false);
    assert.equal(controller.getState().joinedChannelId, null);

    // 4. Cancelled switch A finishing session.connect() must NOT disconnect succeeding switch B.
    deferTokenFor = null;
    shouldHoldConnect = true;
    const staleSwitchA = controller.joinChannel("ch-a");
    for (let i = 0; i < 50 && heldResolvers.length < 2; i += 1) {
      await new Promise((r) => setTimeout(r, 1));
    }
    assert.equal(heldResolvers.length, 2);
    shouldHoldConnect = false;
    assert.equal(await controller.joinChannel("ch-b"), true);
    const winningRoomB = rooms[rooms.length - 1];
    const roomBDisconnectsBefore = winningRoomB.disconnectCalls;
    heldResolvers[1]();
    assert.equal(await staleSwitchA, false);
    assert.equal(winningRoomB.disconnectCalls, roomBDisconnectsBefore);
    assert.equal(controller.getState().joinedChannelId, "ch-b");
  } finally {
    controller.dispose();
  }
});

test("computeImagePreviewSize preserves natural aspect ratios within bounded limits and rejects invalid inputs", () => {
  assert.equal(CHAT_IMAGE_MAX_WIDTH_PX, 280);
  assert.equal(CHAT_IMAGE_MAX_HEIGHT_PX, 240);
  assert.equal(CHAT_PENDING_IMAGE_MAX_WIDTH_PX, 84);
  assert.equal(CHAT_PENDING_IMAGE_MAX_HEIGHT_PX, 58);

  // 16:9 landscape fits maxWidth 280
  assert.deepEqual(computeImagePreviewSize(640, 360), { width: 280, height: 158 });
  // 9:16 portrait fits maxHeight 240
  assert.deepEqual(computeImagePreviewSize(300, 520), { width: 138, height: 240 });
  // 1:1 square fits maxHeight 240
  assert.deepEqual(computeImagePreviewSize(360, 360), { width: 240, height: 240 });
  // Small image never upscales past 1x by default
  assert.deepEqual(computeImagePreviewSize(120, 80), { width: 120, height: 80 });
  // Pending thumbnail bounds 84x58
  assert.deepEqual(
    computeImagePreviewSize(400, 200, {
      maxWidth: CHAT_PENDING_IMAGE_MAX_WIDTH_PX,
      maxHeight: CHAT_PENDING_IMAGE_MAX_HEIGHT_PX,
    }),
    { width: 84, height: 42 },
  );
  // Invalid dimensions return null safely
  for (const [w, h] of [
    [0, 100],
    [100, 0],
    [-10, 100],
    [Number.NaN, 100],
    [100, Number.POSITIVE_INFINITY],
    [null, 100],
    [undefined, undefined],
  ] as const) {
    assert.equal(computeImagePreviewSize(w, h), null);
  }
});

test("read receipts, DM fail-closed isolation, dedupeAndMergeMessages, and caption formatting", () => {
  const merged = dedupeAndMergeMessages(
    [
      {
        id: "uuid-1",
        channelId: "lobby",
        kind: "chat",
        senderId: "alice",
        senderName: "Alice",
        body: "hi",
        sentAtIso: "2026-12-26T00:00:01Z",
        status: "pending",
      },
    ],
    [
      {
        id: "msg_1",
        seq: 1,
        clientMsgId: "uuid-1",
        channelId: "lobby",
        kind: "chat",
        senderId: "alice",
        senderName: "Alice",
        body: "hi",
        sentAtIso: "2026-12-26T00:00:01Z",
        status: "sent",
      },
      {
        id: "msg_2",
        seq: 2,
        channelId: "lobby",
        kind: "chat",
        senderId: "maya",
        senderName: "Maya",
        body: "hey",
        sentAtIso: "2026-12-26T00:00:02Z",
        status: "sent",
      },
    ],
  );
  assert.equal(merged.length, 2);
  assert.equal(merged[0].id, "msg_1");
  assert.equal(merged[0].status, "sent");
  assert.equal(merged[0].seq, 1);

  // Fail-closed DM check: non-participant ignored, empty identity ignored.
  const deniedThirdParty = applyReadCursorUpdatedEvent({
    payload: {
      scope: "direct",
      identity: "maya",
      peer_identity: "bob",
      last_read_message_id: "dm_1",
      last_read_seq: 1,
      updated_at: "2026-12-26T00:00:03Z",
    },
    localIdentity: "alice",
    readCursorsByChannel: {},
    directReadCursorsByPeer: {},
    directPeerReceiptsByPeer: {},
    unreadCountByChannel: {},
    unreadCountByPeer: {},
  });
  assert.equal(deniedThirdParty.applied, false);
  assert.deepEqual(deniedThirdParty.directPeerReceiptsByPeer, {});

  const deniedEmptySelf = applyReadCursorUpdatedEvent({
    payload: {
      scope: "direct",
      identity: "maya",
      peer_identity: "alice",
      last_read_message_id: "dm_1",
      last_read_seq: 1,
      updated_at: "2026-12-26T00:00:03Z",
    },
    localIdentity: "",
    readCursorsByChannel: {},
    directReadCursorsByPeer: {},
    directPeerReceiptsByPeer: {},
    unreadCountByChannel: {},
    unreadCountByPeer: {},
  });
  assert.equal(deniedEmptySelf.applied, false);

  const acceptedPeer = applyReadCursorUpdatedEvent({
    payload: {
      scope: "direct",
      identity: "maya",
      peer_identity: "alice",
      last_read_message_id: "dm_5",
      last_read_seq: 5,
      updated_at: "2026-12-26T00:00:05Z",
    },
    localIdentity: "alice",
    readCursorsByChannel: {},
    directReadCursorsByPeer: {},
    directPeerReceiptsByPeer: {},
    unreadCountByChannel: {},
    unreadCountByPeer: {},
  });
  assert.equal(acceptedPeer.applied, true);
  assert.equal(acceptedPeer.directPeerReceiptsByPeer.maya?.last_read_message_id, "dm_5");
  assert.equal("unread_count" in (acceptedPeer.directPeerReceiptsByPeer.maya ?? {}), false);

  assert.equal(
    formatReadReceiptCaption({
      scope: "direct",
      status: "sent",
      isLatestSentOutgoing: true,
      messageId: "dm_5",
      messageSeq: 5,
      selfIdentity: "alice",
      peerReceipt: acceptedPeer.directPeerReceiptsByPeer.maya,
    }).text,
    "Read",
  );
  assert.equal(
    formatReadReceiptCaption({
      scope: "channel",
      status: "sent",
      isLatestSentOutgoing: true,
      messageId: "msg_1",
      messageSeq: 1,
      selfIdentity: "alice",
      channelCursors: [
        { identity: "alice", channel_id: "lobby", last_read_message_id: "msg_1", last_read_seq: 1, unread_count: 0, updated_at: "" },
        { identity: "maya", channel_id: "lobby", last_read_message_id: "msg_1", last_read_seq: 1, unread_count: 0, updated_at: "" },
        { identity: "sam", channel_id: "lobby", last_read_message_id: "msg_2", last_read_seq: 2, unread_count: 0, updated_at: "" },
      ],
    }).text,
    "Read by 2",
  );
});

test("MumboWebClientController guards late cross-server/identity responses, SSE freshness, leaveChannel abort, and stale unread preservation", async () => {
  const holders: {
    sseCtrl: ReadableStreamDefaultController<Uint8Array> | null;
    resolveHistory: ((res: Response) => void) | null;
    resolveDm: ((res: Response) => void) | null;
    resolveRefresh: ((res: Response) => void) | null;
  } = {
    sseCtrl: null,
    resolveHistory: null,
    resolveDm: null,
    resolveRefresh: null,
  };
  const sseRequests: Array<{ url: string; auth: string | null; signal: AbortSignal | null | undefined }> = [];
  let holdNextHistory = false;
  let holdNextDm = false;
  let holdNextRefresh = false;
  const encoder = new TextEncoder();

  const fetchImpl: typeof fetch = async (input, init) => {
    const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    const headers = new Headers(init?.headers);

    if (url.endsWith("/healthz")) {
      return new Response(JSON.stringify({ status: "ok" }), { status: 200 });
    }
    if (url.endsWith("/api/v1/server")) {
      return new Response(
        JSON.stringify({
          name: url.includes("srv-b") ? "Server B" : "Server A",
          version: "1.0.0",
          protocol_version: "1",
          livekit_url: "ws://127.0.0.1:7880",
          root_channel_id: "lobby",
          channel_count: 2,
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/api/v1/channels")) {
      if (holdNextRefresh) {
        holdNextRefresh = false;
        return new Promise<Response>((resolve) => {
          holders.resolveRefresh = resolve;
        });
      }
      return new Response(
        JSON.stringify({
          channels: [
            { id: "lobby", parent_id: null, name: "Lobby", description: "", position: 0, max_users: 0, room_name: "m-lobby", created_at: "2026-12-26T00:00:00Z", unread_count: 0 },
            { id: "side", parent_id: null, name: "Side", description: "", position: 1, max_users: 0, room_name: "m-side", created_at: "2026-12-26T00:00:00Z", unread_count: 2 },
          ],
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/api/v1/presence")) {
      return new Response(JSON.stringify({ participants: [] }), { status: 200 });
    }
    if (url.includes("/api/v1/channels/lobby/token")) {
      return new Response(
        JSON.stringify({
          url: "ws://127.0.0.1:7880",
          token: url.includes("srv-b") ? "jwt-srv-b" : "jwt-srv-a",
          channel_id: "lobby",
          room_name: "m-lobby",
          identity: "alice",
          display_name: "Alice",
          expires_at: "2026-12-26T01:00:00Z",
        }),
        { status: 200 },
      );
    }
    if (url.includes("/api/v1/events")) {
      sseRequests.push({ url, auth: headers.get("authorization"), signal: init?.signal });
      const body = new ReadableStream<Uint8Array>({
        start(ctrl) {
          holders.sseCtrl = ctrl;
        },
      });
      return new Response(body, { status: 200, headers: { "Content-Type": "text/event-stream" } });
    }
    if (url.includes("/api/v1/channels/") && url.includes("/messages")) {
      if (holdNextHistory) {
        holdNextHistory = false;
        return new Promise<Response>((resolve) => {
          holders.resolveHistory = resolve;
        });
      }
      return new Response(JSON.stringify({ messages: [], has_more: false }), { status: 200 });
    }
    if (url.includes("/api/v1/channels/") && url.includes("/read-cursors")) {
      return new Response(JSON.stringify({ channel_id: "lobby", read_cursors: [], total_readers: 0 }), { status: 200 });
    }
    if (url.includes("/api/v1/channels/") && url.includes("/read-cursor")) {
      return new Response(
        JSON.stringify({
          identity: "alice",
          channel_id: "side",
          last_read_message_id: "msg_10",
          last_read_seq: 10,
          unread_count: 0,
          updated_at: "2026-12-26T00:05:00Z",
        }),
        { status: 200 },
      );
    }
    if (url.includes("/api/v1/direct-messages/maya")) {
      if (holdNextDm) {
        holdNextDm = false;
        return new Promise<Response>((resolve) => {
          holders.resolveDm = resolve;
        });
      }
      return new Response(JSON.stringify({ messages: [], has_more: false }), { status: 200 });
    }
    if (url.includes("/live")) {
      return new Response(
        JSON.stringify({ channel_id: "lobby", room_name: "m-lobby", e2ee_enabled: false, whip_available: false, max_concurrent_streams: 2, active_count: 0, streams: [] }),
        { status: 200 },
      );
    }
    return new Response("{}", { status: 200 });
  };

  const roomFactory: LiveKitRoomFactory = {
    createRoom: () => ({
      localParticipant: {
        identity: "alice",
        setMicrophoneEnabled: async () => undefined,
        publishData: async () => undefined,
      },
      connect: async () => undefined,
      disconnect: async () => undefined,
      on: () => undefined,
      off: () => undefined,
    }),
  };
  const transport = new LiveKitWebVoiceTransport({ roomFactory });
  const controller = new MumboWebClientController({
    transport,
    fetchImpl,
    readCursorDebounceMs: 5,
  });

  try {
    controller.setDisplayName("Alice");
    controller.setIdentity("alice");
    assert.equal(await controller.connectToServer("http://srv-a.test"), true);
    assert.equal(await controller.joinChannel("lobby"), true);
    await new Promise((r) => setTimeout(r, 15));

    // Authenticated SSE used Bearer header only, never query string.
    const authSse = sseRequests[sseRequests.length - 1];
    assert.equal(authSse.auth, "Bearer jwt-srv-a");
    assert.equal(authSse.url.includes("jwt-srv-a"), false);

    // 1. read_cursor_updated bumps eventSequenceApplied so a concurrent stale refreshServerData is dropped.
    holdNextRefresh = true;
    const staleRefreshPromise = controller.refreshServerData();
    await new Promise((r) => setTimeout(r, 5));
    holders.sseCtrl?.enqueue(
      encoder.encode(
        `id: 99\nevent: read_cursor_updated\ndata: ${JSON.stringify({
          id: 99,
          timestamp: "2026-12-26T00:02:00Z",
          type: "read_cursor_updated",
          channel_id: "lobby",
          identity: "maya",
          read_cursor: {
            scope: "channel",
            identity: "maya",
            channel_id: "lobby",
            last_read_message_id: "msg_99",
            last_read_seq: 99,
            updated_at: "2026-12-26T00:02:00Z",
          },
        })}\n\n`,
      ),
    );
    await new Promise((r) => setTimeout(r, 15));
    holders.resolveRefresh?.(
      new Response(
        JSON.stringify({
          channels: [
            { id: "lobby", parent_id: null, name: "Stale Name", description: "", position: 0, max_users: 0, room_name: "m-lobby", created_at: "2026-12-26T00:00:00Z", unread_count: 88 },
          ],
        }),
        { status: 200 },
      ),
    );
    await staleRefreshPromise;
    assert.equal(controller.getState().channels[0]?.name, "Lobby", "Stale refreshServerData must be dropped after read_cursor_updated");
    assert.equal(controller.getState().unreadCountByChannel.lobby, 0);

    // 2. Stale history response with cursor behind local reported cursor must preserve unread count.
    controller.scheduleMarkChannelRead("side", "msg_10", 10);
    await new Promise((r) => setTimeout(r, 20));
    assert.equal(controller.getState().unreadCountByChannel.side, 0);
    holdNextHistory = true;
    const staleSideHistory = controller.loadChannelHistory("side");
    await new Promise((r) => setTimeout(r, 5));
    holders.resolveHistory?.(
      new Response(
        JSON.stringify({
          messages: [],
          has_more: false,
          read_cursor: {
            identity: "alice",
            channel_id: "side",
            last_read_message_id: "msg_2",
            last_read_seq: 2,
            unread_count: 9,
            updated_at: "2026-12-26T00:00:00Z",
          },
        }),
        { status: 200 },
      ),
    );
    await staleSideHistory;
    assert.equal(controller.getState().unreadCountByChannel.side, 0, "Stale cursor unread_count must not overwrite fresher local unread count");

    // 3. Cross-server / identity late response drop for loadDirectMessages & loadChannelHistory.
    holdNextDm = true;
    const staleDm = controller.loadDirectMessages("maya");
    await new Promise((r) => setTimeout(r, 5));
    controller.setIdentity("bob");
    holders.resolveDm?.(
      new Response(
        JSON.stringify({
          messages: [
            {
              id: "dm_leak",
              seq: 1,
              client_msg_id: "u1",
              scope: "direct",
              sender_identity: "maya",
              recipient_identity: "alice",
              body: "private",
              format: "plain",
              created_at: "2026-12-26T00:01:00Z",
            },
          ],
          has_more: false,
        }),
        { status: 200 },
      ),
    );
    assert.equal(await staleDm, false);
    assert.equal(controller.getState().directMessagesByPeer.maya, undefined, "Late DM response after identity switch must be dropped");

    // 4. leaveChannel() immediately aborts authenticated SSE stream and clears Bearer token + read-receipt caches.
    controller.setIdentity("alice");
    assert.equal(await controller.joinChannel("lobby"), true);
    await new Promise((r) => setTimeout(r, 10));
    const liveSseBeforeLeave = sseRequests[sseRequests.length - 1];
    assert.equal(liveSseBeforeLeave.auth, "Bearer jwt-srv-a");
    await controller.leaveChannel();
    assert.equal(liveSseBeforeLeave.signal?.aborted, true, "leaveChannel() must immediately abort authenticated SSE stream");
    assert.equal(controller.getState().eventStreamState, "closed");
    assert.deepEqual(controller.getState().readCursorsByChannel, {});
    assert.deepEqual(controller.getState().directPeerReceiptsByPeer, {});
  } finally {
    controller.dispose();
  }
});

test("rework guards: sendChatMessage drops stale post-switch response, duplicate message_created skips unread bump, failed joinChannel stops SSE", async () => {
  const holders: {
    sseCtrl: ReadableStreamDefaultController<Uint8Array> | null;
    resolveSend: ((res: Response) => void) | null;
    roomConnectCalls: number;
    failNextConnect: boolean;
  } = {
    sseCtrl: null,
    resolveSend: null,
    roomConnectCalls: 0,
    failNextConnect: false,
  };
  const sseRequests: Array<{ url: string; auth: string | null; signal: AbortSignal | null | undefined }> = [];
  const encoder = new TextEncoder();

  const fetchImpl: typeof fetch = async (input, init) => {
    const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    const headers = new Headers(init?.headers);

    if (url.endsWith("/healthz")) {
      return new Response(JSON.stringify({ status: "ok" }), { status: 200 });
    }
    if (url.endsWith("/api/v1/server")) {
      return new Response(
        JSON.stringify({
          name: "Server A",
          version: "1.0.0",
          protocol_version: "1",
          livekit_url: "ws://127.0.0.1:7880",
          root_channel_id: "lobby",
          channel_count: 2,
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/api/v1/channels")) {
      return new Response(
        JSON.stringify({
          channels: [
            { id: "lobby", parent_id: null, name: "Lobby", description: "", position: 0, max_users: 0, room_name: "m-lobby", created_at: "2026-12-26T00:00:00Z", unread_count: 0 },
            { id: "side", parent_id: null, name: "Side", description: "", position: 1, max_users: 0, room_name: "m-side", created_at: "2026-12-26T00:00:00Z", unread_count: 0 },
          ],
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/api/v1/presence")) {
      return new Response(JSON.stringify({ participants: [] }), { status: 200 });
    }
    if (url.includes("/token")) {
      return new Response(
        JSON.stringify({
          url: "ws://127.0.0.1:7880",
          token: url.includes("side") ? "jwt-side" : "jwt-lobby",
          channel_id: url.includes("side") ? "side" : "lobby",
          room_name: url.includes("side") ? "m-side" : "m-lobby",
          identity: "alice",
          display_name: "Alice",
          expires_at: "2026-12-26T01:00:00Z",
        }),
        { status: 200 },
      );
    }
    if (url.includes("/api/v1/events")) {
      sseRequests.push({ url, auth: headers.get("authorization"), signal: init?.signal });
      const body = new ReadableStream<Uint8Array>({
        start(ctrl) {
          holders.sseCtrl = ctrl;
        },
      });
      return new Response(body, { status: 200, headers: { "Content-Type": "text/event-stream" } });
    }
    if (url.includes("/api/v1/channels/lobby/messages") && init?.method === "POST") {
      return new Promise<Response>((resolve) => {
        holders.resolveSend = resolve;
      });
    }
    if (url.includes("/messages")) {
      return new Response(JSON.stringify({ messages: [], has_more: false }), { status: 200 });
    }
    if (url.includes("/read-cursors")) {
      return new Response(JSON.stringify({ channel_id: "lobby", read_cursors: [], total_readers: 0 }), { status: 200 });
    }
    if (url.includes("/live")) {
      return new Response(
        JSON.stringify({ channel_id: "lobby", room_name: "m-lobby", e2ee_enabled: false, whip_available: false, max_concurrent_streams: 2, active_count: 0, streams: [] }),
        { status: 200 },
      );
    }
    return new Response("{}", { status: 200 });
  };

  const roomFactory: LiveKitRoomFactory = {
    createRoom: () => ({
      localParticipant: {
        identity: "alice",
        setMicrophoneEnabled: async () => undefined,
        publishData: async () => undefined,
      },
      connect: async () => {
        holders.roomConnectCalls += 1;
        if (holders.failNextConnect) {
          holders.failNextConnect = false;
          throw new Error("boom media connect");
        }
      },
      disconnect: async () => undefined,
      on: () => undefined,
      off: () => undefined,
    }),
  };
  const transport = new LiveKitWebVoiceTransport({ roomFactory });
  const controller = new MumboWebClientController({
    transport,
    fetchImpl,
    readCursorDebounceMs: 5,
  });

  try {
    controller.setDisplayName("Alice");
    controller.setIdentity("alice");
    assert.equal(await controller.connectToServer("http://srv-a.test"), true);
    assert.equal(await controller.joinChannel("lobby"), true);
    await new Promise((r) => setTimeout(r, 10));

    // 1. Duplicate/replayed message_created for unselected channel must NOT inflate unread badge.
    const emitSideMsg = (sseId: number) => {
      holders.sseCtrl?.enqueue(
        encoder.encode(
          `id: ${sseId}\nevent: message_created\ndata: ${JSON.stringify({
            id: sseId,
            timestamp: "2026-12-26T00:01:00Z",
            type: "message_created",
            channel_id: "side",
            message: {
              id: "msg_dup_1",
              seq: 1,
              client_msg_id: "uuid-dup-1",
              scope: "channel",
              channel_id: "side",
              sender_identity: "maya",
              body: "Hello once",
              format: "plain",
              created_at: "2026-12-26T00:01:00Z",
            },
          })}\n\n`,
        ),
      );
    };
    emitSideMsg(201);
    emitSideMsg(202);
    await new Promise((r) => setTimeout(r, 20));
    assert.equal(controller.getState().unreadCountByChannel.side, 1, "Replayed message_created must not inflate unread count");

    // 2. Late sendChatMessage response after identity switch must NOT re-insert into cleared messagesByChannel.
    const sendPromise = controller.sendChatMessage("stale outgoing");
    await new Promise((r) => setTimeout(r, 10));
    controller.setIdentity("bob");
    holders.resolveSend?.(
      new Response(
        JSON.stringify({
          message: {
            id: "msg_stale_sent",
            seq: 9,
            client_msg_id: "uuid-stale",
            scope: "channel",
            channel_id: "lobby",
            sender_identity: "alice",
            body: "stale outgoing",
            format: "plain",
            created_at: "2026-12-26T00:02:00Z",
          },
          deduplicated: false,
        }),
        { status: 201 },
      ),
    );
    await sendPromise;
    assert.equal(controller.getState().messagesByChannel.lobby, undefined, "Late sendChatMessage response must be dropped after scope change");

    // 3. Failed joinChannel after replacedActiveSession stops Bearer SSE immediately.
    controller.setIdentity("alice");
    assert.equal(await controller.joinChannel("lobby"), true);
    await new Promise((r) => setTimeout(r, 10));
    const activeSse = sseRequests[sseRequests.length - 1];
    assert.equal(activeSse.auth, "Bearer jwt-lobby");
    holders.failNextConnect = true;
    assert.equal(await controller.joinChannel("side"), false);
    assert.equal(activeSse.signal?.aborted, true, "Failed joinChannel after replacedActiveSession must abort Bearer SSE");
    assert.equal(controller.getState().eventStreamState, "closed");
  } finally {
    controller.dispose();
  }
});

test("getConcentricSenderPillMetrics enforces D = H - 2p and exact semicircle center", () => {
  for (const h of [20, 24, 32, 40]) {
    const m = getConcentricSenderPillMetrics(h, 3, 1);
    assert.equal(m.height, h);
    assert.equal(m.padding, 3);
    assert.equal(m.borderWidth, 1);
    assert.equal(m.innerPadding, 2);
    assert.equal(m.borderWidth + m.innerPadding, m.padding);
    assert.equal(m.radius, h / 2);
    assert.equal(m.avatarDiameter, h - 2 * m.padding);
    assert.equal(m.avatarRadius, m.radius - m.padding);
    assert.equal(m.centerX, m.radius);
    assert.equal(m.centerY, m.radius);
  }
  const clamped = getConcentricSenderPillMetrics(10, 3, 1);
  assert.equal(clamped.height, 18);
  assert.equal(clamped.avatarDiameter, 12);
});

test("reduceSidebarSearchState handles pull-to-reveal, Ctrl/Cmd+F, query pinning, blur, and Escape", () => {
  let s = INITIAL_SIDEBAR_SEARCH_STATE;
  assert.equal(s.shouldShowBar, false);

  // Sub-threshold pull remains hidden
  s = reduceSidebarSearchState(s, { type: "pull", offsetPx: SIDEBAR_SEARCH_REVEAL_THRESHOLD_PX - 1 });
  assert.equal(s.shouldShowBar, false);
  assert.equal(s.focused, false);

  // Threshold pull reveals without focusing
  s = reduceSidebarSearchState(s, { type: "pull", offsetPx: SIDEBAR_SEARCH_REVEAL_THRESHOLD_PX });
  assert.equal(s.shouldShowBar, true);
  assert.equal(s.focused, false);

  // Blur while empty collapses
  s = reduceSidebarSearchState(s, { type: "blur" });
  assert.equal(s.shouldShowBar, false);

  // Shortcut reveals and focuses
  s = reduceSidebarSearchState(s, { type: "shortcut_focus" });
  assert.equal(s.shouldShowBar, true);
  assert.equal(s.focused, true);

  // Non-empty query stays pinned after blur & blank tap
  s = reduceSidebarSearchState(s, { type: "query_change", query: "ops" });
  s = reduceSidebarSearchState(s, { type: "blur" });
  assert.equal(s.shouldShowBar, true);
  assert.equal(s.focused, false);
  s = reduceSidebarSearchState(s, { type: "blank_tap" });
  assert.equal(s.shouldShowBar, true);

  // Escape clears, blurs, and collapses
  s = reduceSidebarSearchState(s, { type: "escape" });
  assert.equal(s.shouldShowBar, false);
  assert.equal(s.focused, false);
  assert.equal(s.query, "");
});

test("drag-to-move routing, ACL move default false, and avatar URL sanitization", () => {
  const permsBase = {
    traverse: true,
    enter: true,
    speak: true,
    text_message: true,
    screen_share: false,
    screen_share_audio: false,
    camera: false,
    write_acl: false,
  };
  const chNoPerm: Channel = { ...SAMPLE_CHANNELS[0], id: "c0", my_permissions: undefined };
  const chOmittedMove: Channel = { ...SAMPLE_CHANNELS[1], id: "c1", my_permissions: { ...permsBase } };
  const chMoveA: Channel = { ...SAMPLE_CHANNELS[1], id: "c2", my_permissions: { ...permsBase, move: true } };
  const chMoveB: Channel = { ...SAMPLE_CHANNELS[2], id: "c3", my_permissions: { ...permsBase, move: true } };
  const channels = [chNoPerm, chOmittedMove, chMoveA, chMoveB];

  assert.equal(hasChannelMovePermission(chNoPerm), false);
  assert.equal(hasChannelMovePermission(chOmittedMove), false);
  assert.equal(hasChannelMovePermission(chMoveA), true);

  // Same channel always rejected (even for self or moderator)
  assert.deepEqual(
    resolveParticipantDragMove({
      sourceChannelId: "c2",
      targetChannelId: "c2",
      identity: "alice",
      selfIdentity: "alice",
      channels,
      canModerateParticipants: true,
    }),
    { allowed: false, mode: "none", reason: "same_channel" },
  );

  // Self drop routes to self_join regardless of move ACL
  assert.deepEqual(
    resolveParticipantDragMove({
      sourceChannelId: "c0",
      targetChannelId: "c1",
      identity: "alice",
      selfIdentity: "alice",
      channels,
    }),
    { allowed: true, mode: "self_join" },
  );

  // Peer drop requires move on BOTH source and target (unless moderator)
  assert.deepEqual(
    resolveParticipantDragMove({
      sourceChannelId: "c2",
      targetChannelId: "c3",
      identity: "bob",
      selfIdentity: "alice",
      channels,
    }),
    { allowed: true, mode: "peer_move" },
  );
  assert.deepEqual(
    resolveParticipantDragMove({
      sourceChannelId: "c2",
      targetChannelId: "c1",
      identity: "bob",
      selfIdentity: "alice",
      channels,
    }),
    { allowed: false, mode: "none", reason: "unauthorized" },
  );
  assert.equal(
    canMoveParticipant({
      participantIdentity: "bob",
      selfIdentity: "alice",
      sourceChannelId: "c2",
      targetChannelId: "c1",
      channels,
      canModerateParticipants: true,
    }),
    true,
  );

  // Avatar URL sanitization blocks javascript:/data:/protocol-relative URLs
  assert.equal(sanitizeAvatarUrl("/avatars/maya.png"), "/avatars/maya.png");
  assert.equal(sanitizeAvatarUrl("https://example.invalid/a.png"), "https://example.invalid/a.png");
  assert.equal(sanitizeAvatarUrl("javascript:alert(1)"), null);
  assert.equal(sanitizeAvatarUrl("data:image/svg+xml,<svg/>"), null);
  assert.equal(sanitizeAvatarUrl("//evil.example/a.png"), null);

  // Moderator fallback predicate
  assert.equal(shouldFallbackToAdminMove({ canModerateParticipants: false, activeJoinToken: null }), false);
  assert.equal(shouldFallbackToAdminMove({ canModerateParticipants: true, activeJoinToken: null }), true);
  assert.equal(
    shouldFallbackToAdminMove({
      canModerateParticipants: true,
      activeJoinToken: "jwt",
      aclError: { status: 403, code: "move_permission_denied" },
    }),
    true,
  );
  assert.equal(
    shouldFallbackToAdminMove({
      canModerateParticipants: true,
      activeJoinToken: "jwt",
      aclError: { status: 403, code: "channel_password_required" },
    }),
    false,
  );
  assert.equal(
    describeMoveError({ status: 403, code: "channel_password_required", message: "pw=topsecret" }, ["topsecret"]).includes("topsecret"),
    false,
  );
});

test("moveParticipant moderator fallback (no token + 403 move_permission_denied) and stale-scope drop", async () => {
  const permsMove = {
    traverse: true,
    enter: true,
    speak: true,
    text_message: true,
    screen_share: false,
    screen_share_audio: false,
    camera: false,
    write_acl: false,
    move: true,
  };
  const testChannels: Channel[] = [
    { ...SAMPLE_CHANNELS[1], id: "lobby", room_name: "mumbo-lobby", my_permissions: permsMove },
    { ...SAMPLE_CHANNELS[2], id: "ops", room_name: "mumbo-ops", my_permissions: permsMove },
  ];
  const calls: Array<{ url: string; auth: string | null }> = [];
  let aclMode: "ok" | "denied" | "pw_required" | "deferred" = "ok";
  const deferredHolder: { resolve: ((res: Response) => void) | null } = { resolve: null };

  const fetchImpl: typeof fetch = async (input, init) => {
    const url = String(input);
    const auth = new Headers(init?.headers).get("authorization");
    calls.push({ url, auth });
    if (url.endsWith("/healthz")) {
      return new Response(JSON.stringify({ status: "ok" }), { status: 200 });
    }
    if (url.endsWith("/api/v1/server")) {
      return new Response(
        JSON.stringify({
          name: "Test Server",
          version: "0.1.0",
          protocol_version: "1",
          livekit_url: "ws://127.0.0.1:7880",
          root_channel_id: "lobby",
          channel_count: 2,
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/api/v1/channels")) {
      return new Response(JSON.stringify({ channels: testChannels }), { status: 200 });
    }
    if (url.endsWith("/api/v1/presence")) {
      return new Response(JSON.stringify({ participants: SAMPLE_PARTICIPANTS }), { status: 200 });
    }
    if (url.endsWith("/api/v1/events")) {
      return new Response(new ReadableStream(), {
        status: 200,
        headers: { "Content-Type": "text/event-stream" },
      });
    }
    if (url.includes("/api/v1/channels/lobby/token")) {
      return new Response(
        JSON.stringify({
          url: "ws://127.0.0.1:7880",
          token: "jwt-alice-lobby",
          channel_id: "lobby",
          room_name: "mumbo-lobby",
          identity: "alice",
          display_name: "Alice",
          expires_at: "2026-12-31T00:00:00Z",
        }),
        { status: 200 },
      );
    }
    if (url.includes("/api/v1/channels/lobby/participants/bob/move")) {
      if (aclMode === "deferred") {
        return new Promise<Response>((resolve) => {
          deferredHolder.resolve = resolve;
        });
      }
      if (aclMode === "denied") {
        return new Response(
          JSON.stringify({ error: { code: "move_permission_denied", message: "No move ACL" } }),
          { status: 403 },
        );
      }
      if (aclMode === "pw_required") {
        return new Response(
          JSON.stringify({ error: { code: "channel_password_required", message: "Password required" } }),
          { status: 403 },
        );
      }
      return new Response(
        JSON.stringify({
          room_name: "mumbo-lobby",
          identity: "bob",
          action: "move",
          ok: true,
          target_channel_id: "ops",
          destination_room: "mumbo-ops",
          move_mode: "rpc_switch",
        }),
        { status: 200 },
      );
    }
    if (url.includes("/api/v1/admin/rooms/mumbo-lobby/participants/bob/move")) {
      return new Response(
        JSON.stringify({
          room_name: "mumbo-lobby",
          identity: "bob",
          action: "move",
          ok: true,
          target_channel_id: "ops",
          destination_room: "mumbo-ops",
          move_mode: "sfu_move",
        }),
        { status: 200 },
      );
    }
    return new Response(JSON.stringify({ messages: [], has_more: false, streams: [] }), { status: 200 });
  };

  const fakeRoom = (): LiveKitRoomLike => {
    const handlers = new Map<string, Set<LiveKitEventHandler>>();
    return {
      localParticipant: {
        identity: "alice",
        name: "Alice",
        setMicrophoneEnabled: async () => undefined,
      },
      remoteParticipants: new Map(),
      connect: async () => undefined,
      disconnect: async () => undefined,
      on: (event, fn) => {
        const set = handlers.get(event) ?? new Set();
        set.add(fn);
        handlers.set(event, set);
      },
      off: (event, fn) => {
        handlers.get(event)?.delete(fn);
      },
    };
  };
  const roomFactory: LiveKitRoomFactory = { createRoom: () => fakeRoom() };
  const transport = new LiveKitWebVoiceTransport({ roomFactory });
  const controller = new MumboWebClientController({ transport, fetchImpl });

  try {
    controller.setIdentity("alice");
    controller.setDisplayName("Alice");
    await controller.connectToServer("http://127.0.0.1:8080");

    // 1. No activeJoinToken + canModerateParticipants=true -> admin fallback with NO error toast flash.
    controller.setAdminSession({ canModerate: true, token: "adm-tok-1" });
    const modNoToken = await controller.moveParticipant("lobby", "ops", "bob");
    assert.deepEqual(modNoToken, { ok: true, mode: "admin_move" });
    assert.equal(
      controller.getState().toasts.some((t) => t.tone === "error"),
      false,
      "Moderator fallback without token must not flash error toast",
    );

    // 2. Join channel so activeJoinToken exists, ACL returns 403 move_permission_denied -> clean admin fallback.
    await controller.joinChannel("lobby");
    aclMode = "denied";
    const modDeniedFallback = await controller.moveParticipant("lobby", "ops", "bob");
    assert.deepEqual(modDeniedFallback, { ok: true, mode: "admin_move" });
    assert.equal(
      controller.getState().toasts.some((t) => t.tone === "error"),
      false,
      "Moderator fallback on 403 move_permission_denied must not flash error toast",
    );
    const adminCalls = calls.filter((c) => c.url.includes("/api/v1/admin/rooms/mumbo-lobby/participants/bob/move"));
    assert.equal(adminCalls.length, 2);
    assert.equal(adminCalls[1].auth, "Bearer adm-tok-1");

    // 3. Password required returns passwordRequired: true with NO error toast flash.
    controller.setAdminSession({ canModerate: false, token: null });
    aclMode = "pw_required";
    const pwRes = await controller.moveParticipant("lobby", "ops", "bob");
    assert.equal(pwRes.ok, false);
    assert.equal(pwRes.passwordRequired, true);
    assert.equal(controller.getState().toasts.some((t) => t.tone === "error"), false);

    // 4. Stale-scope drop: changing identity while move is in flight discards result silently.
    const toastCountBefore = controller.getState().toasts.length;
    aclMode = "deferred";
    const stalePromise = controller.moveParticipant("lobby", "ops", "bob");
    await new Promise((r) => setTimeout(r, 10));
    controller.setIdentity("charlie");
    deferredHolder.resolve?.(
      new Response(
        JSON.stringify({
          room_name: "mumbo-lobby",
          identity: "bob",
          action: "move",
          ok: true,
          target_channel_id: "ops",
        }),
        { status: 200 },
      ),
    );
    const staleRes = await stalePromise;
    assert.deepEqual(staleRes, { ok: false, stale: true });
    assert.equal(controller.getState().toasts.length, toastCountBefore);
  } finally {
    controller.dispose();
  }
});

test("connectToServer runs endpoints concurrently, pre-warms LiveKit, handles speculative token safely, and records privacy-safe lastJoinTiming", async () => {
  const jsonResponse = (body: unknown, status = 200) =>
    new Response(JSON.stringify(body), {
      status,
      headers: { "Content-Type": "application/json" },
    });
  const startedEndpoints: string[] = [];
  const prewarmUrls: string[] = [];
  let tokenFetchCount = 0;
  let resolveHealthz!: () => void;
  let resolveServerInfo!: () => void;
  let resolveChannels!: () => void;
  let resolvePresence!: () => void;
  let specShouldFail = false;

  const fetchImpl: typeof fetch = async (input) => {
    const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    if (url.endsWith("/healthz")) {
      startedEndpoints.push("healthz");
      await new Promise<void>((r) => {
        resolveHealthz = r;
      });
      return jsonResponse({ status: "ok" });
    }
    if (url.endsWith("/api/v1/server")) {
      startedEndpoints.push("server");
      await new Promise<void>((r) => {
        resolveServerInfo = r;
      });
      return jsonResponse({
        name: "Fast Server",
        version: "1.0.0",
        protocol_version: "1",
        livekit_url: "wss://lk.fast.example",
        root_channel_id: "lobby",
        channel_count: 1,
      });
    }
    if (url.endsWith("/api/v1/channels")) {
      startedEndpoints.push("channels");
      await new Promise<void>((r) => {
        resolveChannels = r;
      });
      return jsonResponse({
        channels: [
          {
            id: "lobby",
            parent_id: null,
            name: "Lobby",
            description: "",
            position: 0,
            max_users: 0,
            room_name: "mumbo-lobby",
            created_at: "2026-12-26T00:00:00Z",
          },
        ],
      });
    }
    if (url.endsWith("/api/v1/presence")) {
      startedEndpoints.push("presence");
      await new Promise<void>((r) => {
        resolvePresence = r;
      });
      return jsonResponse({ participants: [] });
    }
    if (url.endsWith("/api/v1/channels/lobby/token")) {
      tokenFetchCount += 1;
      if (specShouldFail) {
        return jsonResponse({ error: { code: "password_required", message: "Locked" } }, 403);
      }
      return new Response(
        JSON.stringify({
          url: "wss://lk.fast.example",
          token: "super-secret-jwt-token-xyz",
          channel_id: "lobby",
          room_name: "mumbo-lobby",
          identity: "alice",
          display_name: "Alice",
          expires_at: "2026-12-26T01:00:00Z",
        }),
        {
          status: 200,
          headers: {
            "Content-Type": "application/json",
            "Server-Timing": "acl;dur=0.4, conflict;dur=0.9, mint;dur=1.3",
          },
        },
      );
    }
    return jsonResponse({}, 404);
  };

  let createdRooms = 0;
  const transport = new LiveKitWebVoiceTransport({
    roomFactory: {
      createRoom: () => {
        createdRooms += 1;
        return {
          localParticipant: {
            identity: "alice",
            audioTrackPublications: new Map(),
            setMicrophoneEnabled: async () => {},
          },
          prepareConnection: async (url: string) => {
            prewarmUrls.push(url);
          },
          connect: async () => {},
          disconnect: async () => {},
          on: () => {},
          off: () => {},
          registerTextStreamHandler: () => {},
          unregisterTextStreamHandler: () => {},
        };
      },
    },
  });

  const controller = new MumboWebClientController({
    transport,
    fetchImpl,
    storage: null,
  });

  try {
    controller.setDisplayName("Alice");
    // 1) Normal cold-start connectToServer runs all 4 requests concurrently and never fetches token.
    const connectPromise = controller.connectToServer("http://127.0.0.1:8080");
    await new Promise((r) => setTimeout(r, 1));
    assert.deepEqual(startedEndpoints.sort(), ["channels", "healthz", "presence", "server"]);
    assert.equal(tokenFetchCount, 0);

    // Pre-warm fires as soon as /api/v1/server resolves, before /healthz finishes!
    resolveServerInfo();
    await new Promise((r) => setTimeout(r, 1));
    assert.deepEqual(prewarmUrls, ["wss://lk.fast.example"]);

    resolveChannels();
    resolvePresence();
    resolveHealthz();
    assert.equal(await connectPromise, true);
    assert.equal(tokenFetchCount, 0);
    assert.equal(typeof controller.getLastJoinTiming()?.serverConnectMs, "number");

    // 2) Speculative token fetch for explicit autoJoinChannelId is consumed once by joinChannel().
    startedEndpoints.length = 0;
    const specConnect = controller.connectToServer("http://127.0.0.1:8080", {
      autoJoinChannelId: "lobby",
    });
    await new Promise((r) => setTimeout(r, 1));
    resolveServerInfo();
    resolveChannels();
    resolvePresence();
    resolveHealthz();
    assert.equal(await specConnect, true);
    assert.equal(tokenFetchCount, 1);

    assert.equal(await controller.joinChannel("lobby"), true);
    assert.equal(tokenFetchCount, 1, "speculative token should be consumed without duplicate fetch");

    const timing = controller.getLastJoinTiming();
    assert.ok(timing);
    assert.equal(timing.serverAclMs, 0.4);
    assert.equal(timing.serverConflictMs, 0.9);
    assert.equal(timing.serverMintMs, 1.3);
    assert.equal(typeof timing.tokenMintMs, "number");
    assert.equal(typeof timing.roomConnectMs, "number");
    assert.equal(typeof timing.timeToEnterMs, "number");
    assert.equal(typeof timing.totalReadyMs, "number");
    const serialized = JSON.stringify(timing);
    assert.ok(!serialized.includes("super-secret-jwt-token-xyz"));
    assert.ok(!serialized.includes("alice"));
    assert.ok(!serialized.includes("lk.fast.example"));
    assert.ok(createdRooms >= 2);

    // 3) Failing speculative token (e.g. password-gated 403) does not fail connectToServer().
    specShouldFail = true;
    const fallbackConnect = controller.connectToServer("http://127.0.0.1:8080", {
      autoJoinChannelId: "lobby",
    });
    await new Promise((r) => setTimeout(r, 1));
    resolveServerInfo();
    resolveChannels();
    resolvePresence();
    resolveHealthz();
    assert.equal(await fallbackConnect, true);
    assert.equal(await controller.joinChannel("lobby"), false);
  } finally {
    controller.dispose();
  }
});
