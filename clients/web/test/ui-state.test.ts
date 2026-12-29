import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { test } from "node:test";

import {
  AUDIO_PREFS_STORAGE_KEY,
  AVATAR_INITIAL_FALLBACK_PALETTE,
  CHANNEL_SWITCH_ERROR_MAX_LEN,
  CHANNEL_SWITCH_PROGRESS,
  CHAT_AUTO_FOLD_MESSAGE_WINDOW,
  CHAT_AUTO_SCROLL_THRESHOLD_PX,
  clearRememberedImageSizes,
  estimateChatGroupHeight,
  foldTimelineEntries,
  rememberImageSize,
  resolveChatImageSize,
  resolveScrollToBottomState,
  shouldScheduleAutoFold,
  CHAT_IMAGE_MAX_HEIGHT_PX,
  CHAT_IMAGE_MAX_WIDTH_PX,
  CHAT_PENDING_IMAGE_MAX_HEIGHT_PX,
  CHAT_PENDING_IMAGE_MAX_WIDTH_PX,
  CHAT_SCROLL_TO_BOTTOM_REVEAL_THRESHOLD_PX,
  DEFAULT_AUDIO_PREFERENCES,
  DEFAULT_VAD_LOWER_THRESHOLD,
  DEFAULT_VAD_UPPER_THRESHOLD,
  INITIAL_CHANNEL_SWITCH_STATE,
  INITIAL_SIDEBAR_SEARCH_STATE,
  INITIAL_WEB_APP_STATE,
  READ_RECEIPT_UI_STYLE,
  SIDEBAR_SEARCH_COOLDOWN_MS,
  SIDEBAR_SEARCH_DISMISS_THRESHOLD_PX,
  SIDEBAR_SEARCH_REVEAL_THRESHOLD_PX,
  SIDEBAR_SEARCH_WHEEL_IDLE_RESET_MS,
  SIDEBAR_SEARCH_WHEEL_REVEAL_THRESHOLD_PX,
  SPLIT_ACTIVATE_WIDTH_PX,
  SPLIT_DEACTIVATE_WIDTH_PX,
  SYSTEM_DEFAULT_DEVICE_ID,
  TOOLBAR_PILL_METRICS,
  TOOLBAR_PILL_ORDER,
  VAD_THRESHOLD_SCALE_VERSION,
  amplitudeToNormalizedDbfs,
  applyPublicEvent,
  applyReadCursorUpdatedEvent,
  applyTypingUpdatedEvent,
  areChannelRowPropsEqual,
  audioDevicePickerSelection,
  buildFilteredChannelTree,
  buildHistorySenderNames,
  buildLegacyTypingNamesByChannel,
  buildParticipantMapByChannel,
  buildReaderInspectorModel,
  canMoveParticipant,
  canSendComposerDraft,
  centeringLeavesBottom,
  classifyChannelPresentationKind,
  classifyLatencyTone,
  clearTypingForMessage,
  collectChannelGalleryAttachmentIds,
  compareReaders,
  computeImagePreviewSize,
  computeSplitViewEnabled,
  computeWatermarkReadersByMessage,
  dbfsToNormalized,
  dedupeAndMergeMessages,
  describeMoveError,
  displayMeterLevelDbfs,
  formatAudioProfileBadge,
  formatChannelSwitchPhaseLabel,
  formatQoSRows,
  formatReadReceiptCaption,
  formatReadTimestampHHmm,
  formatReaderSummary,
  formattedDbfs,
  getAvatarInitialFallbackColor,
  getAvatarSingleInitial,
  getChannelRowPresentation,
  getConcentricSenderPillMetrics,
  getInitials,
  getReadReceiptLabels,
  getUploadedAttachmentIds,
  groupChatMessages,
  hasChannelMovePermission,
  hasInFlightPendingAttachments,
  isChannelEnterable,
  isChannelFull,
  loadAudioPreferences,
  mergeChannelReadCursors,
  mergeReadReceiptMetadata,
  nextTypingExpiryMs,
  normalizedToDbfs,
  pruneExpiredTyping,
  readersForMessage,
  reduceSidebarSearchState,
  resolveChannelRowAction,
  resolveParticipantDragMove,
  resolveReaderDisplayName,
  resolveSelectedDeviceId,
  resolveTypingDisplayName,
  sanitizeAvatarUrl,
  sanitizeIdentity,
  sanitizeSwitchErrorMessage,
  saveAudioPreferences,
  shouldFallbackToAdminMove,
  sliceReaderAvatarStack,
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

test("Issue #565 who-read receipts: tokens, 6-color WCAG AA palette, 5-step name fallback, non-regressive metadata merge, watermarks, summaries, and inspector", () => {
  // 1. Exact Apple #562 layout metrics.
  assert.equal(READ_RECEIPT_UI_STYLE.miniAvatarSize, 16);
  assert.equal(READ_RECEIPT_UI_STYLE.miniAvatarOverlap, -4);
  assert.equal(READ_RECEIPT_UI_STYLE.miniAvatarRingWidth, 1.5);
  assert.equal(READ_RECEIPT_UI_STYLE.maxVisibleMiniAvatars, 5);
  assert.equal(READ_RECEIPT_UI_STYLE.overflowCapsuleHeight, 16);
  assert.equal(READ_RECEIPT_UI_STYLE.overflowCapsuleMinWidth, 20);
  assert.equal(READ_RECEIPT_UI_STYLE.inspectorAvatarSize, 28);
  assert.equal(READ_RECEIPT_UI_STYLE.popoverWidth, 280);
  assert.equal(READ_RECEIPT_UI_STYLE.popoverMaxHeight, 340);

  // 2. Exact 6-color WCAG AA (>= 4.5:1 with #FFFFFF) initial fallback palette.
  assert.deepEqual(AVATAR_INITIAL_FALLBACK_PALETTE, [
    "#1E62D0",
    "#2E7D32",
    "#6A1B9A",
    "#B7472A",
    "#00695C",
    "#455A64",
  ]);
  const relLum = (hex: string) => {
    const r = parseInt(hex.slice(1, 3), 16) / 255;
    const g = parseInt(hex.slice(3, 5), 16) / 255;
    const b = parseInt(hex.slice(5, 7), 16) / 255;
    const lin = (v: number) => (v <= 0.03928 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4);
    return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b);
  };
  for (const hex of AVATAR_INITIAL_FALLBACK_PALETTE) {
    const ratio = (1.0 + 0.05) / (relLum(hex) + 0.05);
    assert.ok(ratio >= 4.5, `${hex} white-text contrast must be >= 4.5:1 (got ${ratio.toFixed(2)})`);
  }
  assert.equal(
    getAvatarInitialFallbackColor("maya"),
    getAvatarInitialFallbackColor("maya"),
  );
  assert.equal(getAvatarSingleInitial("maya"), "M");
  assert.equal(getAvatarSingleInitial("", "alex"), "A");
  assert.equal(getAvatarSingleInitial("", ""), "?");

  // 3. 5-step display name fallback chain.
  const presence: PresenceParticipant[] = [
    { identity: "maya", display_name: "Maya Presence", channel_id: "lobby", room_name: "r", is_muted: false, joined_at: "" },
  ];
  const entries: ChatMessageEntry[] = [
    { id: "m1", channelId: "lobby", kind: "chat", senderId: "maya", senderName: "Maya History", body: "hi", sentAtIso: "2026-12-26T17:30:00Z", status: "sent", seq: 1 },
    { id: "m2", channelId: "lobby", kind: "chat", senderId: "alice", senderName: "Alice", body: "yo", sentAtIso: "2026-12-26T17:31:00Z", status: "sent", seq: 2 },
    { id: "m3", channelId: "lobby", kind: "chat", senderId: "alex", senderName: "Alex", body: "cool", sentAtIso: "2026-12-26T17:32:00Z", status: "sent", seq: 3 },
    { id: "m4", channelId: "lobby", kind: "system", senderId: "sys", senderName: "System", body: "joined", sentAtIso: "2026-12-26T17:33:00Z", status: "sent", seq: 4 },
  ];
  const historyNames = buildHistorySenderNames(entries);
  assert.equal(
    resolveReaderDisplayName({
      identity: "maya",
      cursorDisplayName: "Maya Cursor",
      socialAliases: { maya: "Maya Alias" },
      presenceParticipants: presence,
      historySenderNames: historyNames,
    }),
    "Maya Alias",
  );
  assert.equal(
    resolveReaderDisplayName({
      identity: "maya",
      cursorDisplayName: "Maya Cursor",
      presenceParticipants: presence,
      historySenderNames: historyNames,
    }),
    "Maya Cursor",
  );
  assert.equal(
    resolveReaderDisplayName({
      identity: "maya",
      presenceParticipants: presence,
      historySenderNames: historyNames,
    }),
    "Maya Presence",
  );
  assert.equal(
    resolveReaderDisplayName({
      identity: "maya",
      historySenderNames: historyNames,
    }),
    "Maya History",
  );
  assert.equal(resolveReaderDisplayName({ identity: "raw_id" }), "raw_id");

  // 4. Non-regressive metadata merge (clears avatar_etag when has_avatar === false).
  const preserved = mergeReadReceiptMetadata(
    { display_name: "Maya", has_avatar: true, avatar_etag: "etag-1" },
    { display_name: "  ", avatar_etag: undefined },
  );
  assert.equal(preserved.changed, false);
  assert.equal(preserved.display_name, "Maya");
  assert.equal(preserved.has_avatar, true);
  assert.equal(preserved.avatar_etag, "etag-1");

  const cleared = mergeReadReceiptMetadata(
    { display_name: "Maya", has_avatar: true, avatar_etag: "etag-1" },
    { has_avatar: false, avatar_etag: "stale" },
  );
  assert.equal(cleared.changed, true);
  assert.equal(cleared.has_avatar, false);
  assert.equal(cleared.avatar_etag, undefined);

  const mergedCursors = mergeChannelReadCursors(
    [{ identity: "maya", channel_id: "lobby", last_read_message_id: "m2", last_read_seq: 2, unread_count: 0, updated_at: "2026-12-26T17:40:00Z", display_name: "Maya", has_avatar: true, avatar_etag: "etag-1" }],
    [{ identity: "maya", channel_id: "lobby", last_read_message_id: "m1", last_read_seq: 1, unread_count: 0, updated_at: "2026-12-26T17:39:00Z", has_avatar: false }],
  );
  assert.equal(mergedCursors[0].last_read_message_id, "m2", "must never regress cursor position");
  assert.equal(mergedCursors[0].display_name, "Maya", "must preserve display_name");
  assert.equal(mergedCursors[0].has_avatar, false, "must apply has_avatar: false");
  assert.equal("avatar_etag" in mergedCursors[0], false, "must clear avatar_etag when has_avatar is false");

  // 5. Watermark placement & deterministic sorting (updatedAt DESC -> displayName ASC -> identity ASC).
  const cursors = [
    { identity: "zoe", channel_id: "lobby", last_read_message_id: "m1", last_read_seq: 1, unread_count: 0, updated_at: "2026-12-26T17:35:00Z", display_name: "Zoe" },
    { identity: "bob", channel_id: "lobby", last_read_message_id: "m3", last_read_seq: 3, unread_count: 0, updated_at: "2026-12-26T17:42:00Z", display_name: "Bob" },
    { identity: "alex", channel_id: "lobby", last_read_message_id: "m3", last_read_seq: 3, unread_count: 0, updated_at: "2026-12-26T17:42:00Z", display_name: "Alex" },
    { identity: "kai", channel_id: "lobby", last_read_message_id: "m2", last_read_seq: 2, unread_count: 0, updated_at: "2026-12-26T17:40:00Z", display_name: "Kai" },
    { identity: "alice", channel_id: "lobby", last_read_message_id: "m3", last_read_seq: 3, unread_count: 0, updated_at: "2026-12-26T17:45:00Z", display_name: "Alice" },
  ];
  const watermarks = computeWatermarkReadersByMessage({
    entries,
    cursors,
    excludingIdentity: "alice",
    presenceParticipants: presence,
    historySenderNames: historyNames,
  });
  assert.deepEqual(watermarks.m1?.map((r) => r.identity), ["zoe"]);
  // alex authored m3, so alex's watermark (17:42) lands on m2 ahead of kai (17:40)!
  assert.deepEqual(watermarks.m2?.map((r) => r.identity), ["alex", "kai"]);
  assert.deepEqual(watermarks.m3?.map((r) => r.identity), ["bob"]);
  assert.equal(compareReaders({ identity: "b", displayName: "Bob", lastReadMessageID: "m1", readAt: "2026-12-26T17:42:00Z" }, { identity: "a", displayName: "Alex", lastReadMessageID: "m1", readAt: "2026-12-26T17:42:00Z" }) > 0, true);

  // 6. Stack slicing (max 5 + +N) & localized EN/zh-Hans summaries.
  const sevenReaders = ["Maya", "Alex", "Sam", "Lin", "Noah", "Priya", "Zoe"].map((n, i) => ({
    identity: n.toLowerCase(),
    displayName: n,
    lastReadMessageID: "m3",
    readAt: `2026-12-26T17:4${i}:00Z`,
  }));
  const slice = sliceReaderAvatarStack(sevenReaders);
  assert.equal(slice.visible.length, 5);
  assert.equal(slice.overflowCount, 2);
  assert.equal(formatReaderSummary([], "en"), "");
  assert.equal(formatReaderSummary(sevenReaders.slice(0, 1), "en"), "Read by Maya");
  assert.equal(formatReaderSummary(sevenReaders.slice(0, 2), "en"), "Read by Maya, Alex");
  assert.equal(formatReaderSummary(sevenReaders, "en"), "Read by Maya, Alex +5");
  assert.equal(formatReaderSummary(sevenReaders.slice(0, 1), "zh-Hans"), "Maya 已读");
  assert.equal(formatReaderSummary(sevenReaders.slice(0, 2), "zh-Hans"), "Maya、Alex 已读");
  assert.equal(formatReaderSummary(sevenReaders, "zh-Hans"), "Maya、Alex 等 7 人已读");

  const zhLabels = getReadReceiptLabels("zh-Hans");
  assert.equal(zhLabels.readByMenuItem, "查看已读人员");
  assert.equal(zhLabels.emptyReaders, "暂无已读人员");
  assert.equal(zhLabels.readBySection(4), "已读 (4)");
  assert.equal(zhLabels.notYetReadSection(2), "频道内未读 (2)");
  assert.equal(formatReadTimestampHHmm(undefined), null);
  assert.equal(formatReadTimestampHHmm("not-a-date"), null);
  assert.match(formatReadTimestampHHmm("2026-12-26T17:42:00Z") ?? "", /^\d{2}:\d{2}$/);

  // 7. Inspector model: channel includes unreadParticipants; DM strictly omits unreadParticipants.
  const channelModel = buildReaderInspectorModel({
    entry: entries[1], // m2 by alice
    channelReadCursors: cursors,
    channelParticipants: [
      { identity: "alice", display_name: "Alice", channel_id: "lobby", room_name: "r", is_muted: false, joined_at: "" },
      { identity: "bob", display_name: "Bob", channel_id: "lobby", room_name: "r", is_muted: false, joined_at: "" },
      { identity: "omar", display_name: "Omar", channel_id: "lobby", room_name: "r", is_muted: false, joined_at: "" },
    ],
    localIdentity: "alice",
    presenceParticipants: presence,
    historySenderNames: historyNames,
  });
  assert.equal(channelModel.isDirectMessage, false);
  assert.deepEqual(channelModel.unreadParticipants.map((p) => p.identity), ["omar"]);
  assert.ok(readersForMessage({ cursors, messageId: "m2", messageSeq: 2, excludingIdentity: "alice" }).length >= 2);

  const dmEntry: ChatMessageEntry = {
    id: "dm_1",
    channelId: "lobby",
    kind: "chat",
    senderId: "alice",
    senderName: "Alice",
    recipientIdentity: "maya",
    body: "secret",
    sentAtIso: "2026-12-26T17:37:00Z",
    status: "sent",
    variant: "pm",
    seq: 1,
  };
  const dmModel = buildReaderInspectorModel({
    entry: dmEntry,
    directPeerReceipt: {
      identity: "maya",
      last_read_message_id: "dm_1",
      last_read_seq: 1,
      updated_at: "2026-12-26T17:42:00Z",
      display_name: "Maya",
      has_avatar: false,
    },
    channelParticipants: [
      { identity: "omar", display_name: "Omar", channel_id: "lobby", room_name: "r", is_muted: false, joined_at: "" },
    ],
    localIdentity: "alice",
  });
  assert.equal(dmModel.isDirectMessage, true);
  assert.equal(dmModel.readers.length, 1);
  assert.equal(dmModel.unreadParticipants.length, 0, "DM must never show Not yet read in channel");

  // 8. Static anti-regression invariants on new/updated Web UI files.
  const webRoot = join(import.meta.dirname, "..");
  const compSrc = readFileSync(join(webRoot, "src/app/ReadReceiptComponents.tsx"), "utf8");
  const chatSrc = readFileSync(join(webRoot, "src/app/ChatPane.tsx"), "utf8");
  const cssSrc = readFileSync(join(webRoot, "src/styles/theme.css"), "utf8");
  assert.equal(/dangerouslySetInnerHTML/.test(compSrc), false);
  assert.equal(/dangerouslySetInnerHTML/.test(chatSrc), false);
  assert.equal(/https?:\/\//.test(compSrc), false, "zero CDN URLs in ReadReceiptComponents");
  assert.equal(/https?:\/\/fonts\.googleapis|cdn\.jsdelivr|unpkg\.com|cdnjs\.cloudflare/i.test(cssSrc), false);
  assert.ok(compSrc.includes('role="dialog"'));
  assert.ok(compSrc.includes('"Escape"'));
  assert.ok(cssSrc.includes(".reader-inspector-popover"));
  assert.ok(cssSrc.includes(".reader-overflow-capsule"));
});

test("Issue #565 join-time cursor refresh, mark-read re-fire on selected channel, and scoped avatar cache", async () => {
  const putReadCalls: Array<{ channelId: string; msgId: string }> = [];
  let cursorGetCount = 0;
  let avatarFetchCount = 0;
  let ghostAvatarCount = 0;
  let failNextMayaAvatarWith: (() => Promise<Response>) | null = null;
  const avatarAuthHeaders: Array<string | null> = [];
  const avatarIfNoneMatchHeaders: Array<string | null> = [];
  const revokedUrls: string[] = [];
  let nextObjId = 1;

  const fetchImpl: typeof fetch = async (input, init) => {
    const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    const headers = new Headers(init?.headers);
    if (url.endsWith("/healthz")) return new Response(JSON.stringify({ status: "ok" }), { status: 200 });
    if (url.endsWith("/api/v1/server")) {
      return new Response(
        JSON.stringify({ name: "Test", version: "1", protocol_version: "1", livekit_url: "ws://127.0.0.1:7880", root_channel_id: "root", channel_count: 1 }),
        { status: 200 },
      );
    }
    if (url.endsWith("/api/v1/channels")) {
      return new Response(
        JSON.stringify({
          channels: [
            { id: "lobby", parent_id: null, name: "Lobby", description: "", position: 0, max_users: 0, room_name: "m-lobby", created_at: "2026-12-26T00:00:00Z" },
          ],
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/api/v1/presence")) return new Response(JSON.stringify({ participants: [] }), { status: 200 });
    if (url.includes("/live")) {
      return new Response(
        JSON.stringify({ channel_id: "lobby", room_name: "m-lobby", e2ee_enabled: false, whip_available: false, max_concurrent_streams: 2, active_count: 0, streams: [] }),
        { status: 200 },
      );
    }
    if (url.endsWith("/token")) {
      return new Response(
        JSON.stringify({ url: "ws://127.0.0.1:7880", token: "jwt-565", channel_id: "lobby", room_name: "m-lobby", identity: "alice", display_name: "Alice", expires_at: "2027-01-01T00:00:00Z" }),
        { status: 200 },
      );
    }
    if (url.includes("/api/v1/events")) {
      const stream = new ReadableStream<Uint8Array>({ start() {} });
      return new Response(stream, { status: 200, headers: { "Content-Type": "text/event-stream" } });
    }
    if (url.includes("/messages")) {
      return new Response(
        JSON.stringify({
          messages: [
            {
              id: "msg_42",
              seq: 42,
              client_msg_id: "c42",
              scope: "channel",
              channel_id: "lobby",
              sender_identity: "maya",
              sender_display_name: "Maya",
              body: "Welcome!",
              format: "plain",
              created_at: "2026-12-26T17:30:00Z",
            },
          ],
          has_more: false,
        }),
        { status: 200 },
      );
    }
    if (url.includes("/read-cursors")) {
      cursorGetCount += 1;
      return new Response(
        JSON.stringify({
          channel_id: "lobby",
          read_cursors: [
            {
              identity: "maya",
              channel_id: "lobby",
              last_read_message_id: "msg_42",
              last_read_seq: 42,
              unread_count: 0,
              updated_at: "2026-12-26T17:42:00Z",
              display_name: "Maya",
              has_avatar: true,
              avatar_etag: "etag-maya",
            },
          ],
          total_readers: 1,
        }),
        { status: 200 },
      );
    }
    if (url.includes("/read-cursor") && init?.method === "PUT") {
      const parsed = JSON.parse(String(init.body)) as { last_read_message_id: string };
      putReadCalls.push({ channelId: "lobby", msgId: parsed.last_read_message_id });
      return new Response(
        JSON.stringify({
          identity: "alice",
          channel_id: "lobby",
          last_read_message_id: parsed.last_read_message_id,
          last_read_seq: 42,
          unread_count: 0,
          updated_at: "2026-12-26T17:43:00Z",
        }),
        { status: 200 },
      );
    }
    if (url.includes("/api/v1/users/maya/avatar")) {
      avatarFetchCount += 1;
      avatarAuthHeaders.push(headers.get("authorization"));
      const inm = headers.get("if-none-match");
      avatarIfNoneMatchHeaders.push(inm);
      if (failNextMayaAvatarWith) {
        const fn = failNextMayaAvatarWith;
        failNextMayaAvatarWith = null;
        return fn();
      }
      // Enforce real Go server MatchesIfNoneMatch semantics: quote-stripped ETag returns 304.
      if (inm && inm.replace(/^"|"$/g, "") === "etag-maya") {
        return new Response(null, { status: 304, headers: { ETag: '"etag-maya"' } });
      }
      return new Response(new Uint8Array([1, 2, 3, 4]), {
        status: 200,
        headers: { "Content-Type": "image/png", ETag: '"etag-maya"' },
      });
    }
    if (url.includes("/api/v1/users/ghost/avatar")) {
      ghostAvatarCount += 1;
      return new Response(null, { status: 404 });
    }
    return new Response("not found", { status: 404 });
  };

  const fakeRoom: LiveKitRoomLike = {
    localParticipant: {
      identity: "alice",
      setMicrophoneEnabled: async () => undefined,
      sendText: async () => undefined,
    },
    remoteParticipants: new Map(),
    on: () => fakeRoom,
    off: () => fakeRoom,
    connect: async () => undefined,
    disconnect: async () => undefined,
    registerTextStreamHandler: () => undefined,
    unregisterTextStreamHandler: () => undefined,
  };
  const roomFactory: LiveKitRoomFactory = {
    createRoom: () => fakeRoom,
  };
  const controller = new MumboWebClientController({
    transport: new LiveKitWebVoiceTransport({ roomFactory }),
    fetchImpl,
    readCursorDebounceMs: 5,
    createObjectUrl: () => `blob:test-avatar-${nextObjId++}`,
    revokeObjectUrl: (url) => {
      revokedUrls.push(url);
    },
  });

  try {
    controller.setIdentity("alice");
    assert.equal(await controller.connectToServer("http://srv-565.test"), true);
    // Channel is already selected before joining; history loaded without token.
    controller.selectChannel("lobby");
    await new Promise((r) => setTimeout(r, 15));
    assert.equal(putReadCalls.length, 0, "must not PUT read cursor without join token");

    // Pre-join avatar load short-circuits cleanly without hitting 401.
    assert.equal(await controller.loadUserAvatarUrl("maya", "etag-maya"), null);
    assert.equal(avatarFetchCount, 0, "must not fetch user avatar without active join token");

    // Joining the already-selected channel refreshes read cursors AND re-fires mark-read
    // after the post-join deferral window (~250–300 ms, Issue #970).
    assert.equal(await controller.joinChannel("lobby"), true);
    await new Promise((r) => setTimeout(r, 340));
    assert.ok(cursorGetCount >= 1, "joinChannel must refresh channel read cursors");
    assert.ok(putReadCalls.some((c) => c.msgId === "msg_42"), "joinChannel must re-fire mark-read on latest message");
    const mayaCursor = controller.getState().readCursorsByChannel.lobby?.find((c) => c.identity === "maya");
    assert.equal(mayaCursor?.display_name, "Maya");
    assert.equal(mayaCursor?.has_avatar, true);
    assert.equal(mayaCursor?.avatar_etag, "etag-maya");

    // Avatar cache uses Bearer header, never sends If-None-Match on cold cache,
    // deduplicates cached fetches, negative-caches 404s, sends If-None-Match on warm cache,
    // returns null if a fetch fails after scope change, and revokes on identity switch.
    const url1 = await controller.loadUserAvatarUrl("maya", "etag-maya");
    const url2 = await controller.loadUserAvatarUrl("maya", "etag-maya");
    assert.equal(url1, "blob:test-avatar-1");
    assert.equal(url2, "blob:test-avatar-1");
    assert.equal(avatarFetchCount, 1);
    assert.equal(avatarAuthHeaders[0], "Bearer jwt-565");
    assert.equal(avatarIfNoneMatchHeaders[0], null, "cold cache must NOT send cursor ETag in If-None-Match");

    // Warm cache with a new knownETag sends existing cached ETag and preserves URL on 304.
    const url3 = await controller.loadUserAvatarUrl("maya", "etag-maya-v2");
    assert.equal(url3, "blob:test-avatar-1");
    assert.equal(avatarFetchCount, 2);
    assert.equal(avatarIfNoneMatchHeaders[1], '"etag-maya"');

    assert.equal(await controller.loadUserAvatarUrl("ghost"), null);
    assert.equal(await controller.loadUserAvatarUrl("ghost"), null);
    assert.equal(ghostAvatarCount, 1, "404 avatar should be negative-cached");

    // Failed fetch that rejects after identity switch must NOT return stale/revoked object URL.
    const rejectHolder: { reject: ((err: Error) => void) | null } = { reject: null };
    failNextMayaAvatarWith = () =>
      new Promise<Response>((_resolve, reject) => {
        rejectHolder.reject = reject;
      });
    const staleAvatarPromise = controller.loadUserAvatarUrl("maya", "etag-maya-v3");
    await new Promise((r) => setTimeout(r, 5));
    controller.setIdentity("bob");
    assert.ok(revokedUrls.includes("blob:test-avatar-1"), "switching identity must revoke cached avatar URLs");
    rejectHolder.reject?.(new Error("network reset"));
    assert.equal(await staleAvatarPromise, null, "catch after scope change must return null");
    assert.equal(controller.getCachedUserAvatarUrl("maya"), null);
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

test("Issue #617: pull-up-to-hide sidebar search cooldown, toolbar pill order, red badges, and self accent tokens", () => {
  assert.equal(CHAT_AUTO_SCROLL_THRESHOLD_PX, 24);
  assert.equal(CHAT_SCROLL_TO_BOTTOM_REVEAL_THRESHOLD_PX, 120);
  assert.equal(SIDEBAR_SEARCH_DISMISS_THRESHOLD_PX, 18);
  assert.equal(SIDEBAR_SEARCH_WHEEL_REVEAL_THRESHOLD_PX, 24);
  assert.equal(SIDEBAR_SEARCH_COOLDOWN_MS, 280);
  assert.equal(SIDEBAR_SEARCH_WHEEL_IDLE_RESET_MS, 180);

  // Pull-down reveals at t=1000, pull-up blocked within 280ms cooldown, allowed after cooldown.
  let s = INITIAL_SIDEBAR_SEARCH_STATE;
  s = reduceSidebarSearchState(s, { type: "pull", offsetPx: SIDEBAR_SEARCH_REVEAL_THRESHOLD_PX, nowMs: 1000 });
  assert.equal(s.shouldShowBar, true);
  s = reduceSidebarSearchState(s, { type: "pull_dismiss", offsetPx: -SIDEBAR_SEARCH_DISMISS_THRESHOLD_PX, nowMs: 1100 });
  assert.equal(s.shouldShowBar, true, "cooldown must prevent immediate dismissal");
  s = reduceSidebarSearchState(s, { type: "pull_dismiss", offsetPx: -SIDEBAR_SEARCH_DISMISS_THRESHOLD_PX, nowMs: 1300 });
  assert.equal(s.shouldShowBar, false, "pull-up past threshold after cooldown must dismiss");

  // Non-empty query blocks pull-up dismissal even after cooldown.
  s = reduceSidebarSearchState(s, { type: "pull", offsetPx: SIDEBAR_SEARCH_REVEAL_THRESHOLD_PX, nowMs: 2000 });
  s = reduceSidebarSearchState(s, { type: "query_change", query: "lobby", nowMs: 2050 });
  s = reduceSidebarSearchState(s, { type: "pull_dismiss", offsetPx: -SIDEBAR_SEARCH_DISMISS_THRESHOLD_PX, nowMs: 3000 });
  assert.equal(s.shouldShowBar, true, "non-empty query must keep search bar pinned");

  // Toolbar concentric pill order [Deafen | Mute | Leave] & metrics.
  assert.deepEqual(TOOLBAR_PILL_ORDER, ["deafen", "mute", "leave"]);
  assert.deepEqual(TOOLBAR_PILL_METRICS, { heightPx: 36, radiusPx: 18, slotWidthPx: 36, gapPx: 0 });

  const webRoot = join(import.meta.dirname, "..");
  const appSrc = readFileSync(join(webRoot, "src/app/App.tsx"), "utf8");
  const pillMatch = appSrc.match(/class="toolbar-pill-group"[\s\S]*?<\/div>/);
  assert.ok(pillMatch, "Expected .toolbar-pill-group in App.tsx");
  const deafenIdx = pillMatch[0].indexOf("toggleDeafened");
  const muteIdx = pillMatch[0].indexOf("toggleMuted");
  const leaveIdx = pillMatch[0].indexOf("leaveChannel");
  assert.ok(deafenIdx > 0 && muteIdx > deafenIdx && leaveIdx > muteIdx, "Expected [Deafen | Mute | Leave] order");

  // Red circular unread badges WCAG AA >= 4.5:1 & Light/Dark self-accent tokens.
  const cssSrc = readFileSync(join(webRoot, "src/styles/theme.css"), "utf8");
  assert.ok(cssSrc.includes("--self-accent: #0070b8;"));
  assert.ok(cssSrc.includes("--self-accent: #64d2ff;"));
  assert.ok(cssSrc.includes("--unread-badge-bg: #d70015;"));
  assert.ok(cssSrc.includes("--unread-badge-bg: #d93025;"));
  const channelBadgeRule = cssSrc.match(/\.channel-unread-badge\s*\{[^}]*\}/)?.[0] ?? "";
  const scrollBadgeRule = cssSrc.match(/\.chat-scroll-badge\s*\{[^}]*\}/)?.[0] ?? "";
  const dmBadgeRule = cssSrc.match(/\.dm-unread-badge\s*\{[^}]*\}/)?.[0] ?? "";
  assert.ok(channelBadgeRule.includes("var(--unread-badge-bg)"));
  assert.ok(scrollBadgeRule.includes("var(--unread-badge-bg)"));
  assert.ok(cssSrc.includes("--dm-unread-bg: var(--unread-badge-bg);"));
  assert.ok(!cssSrc.includes("--dm-unread-bg: #1d4ed8;"));
  assert.ok(cssSrc.includes("--dm-unread-fg: #ffffff;"));
  assert.ok(
    /background\s*:\s*var\(--(?:dm-unread-bg|unread-badge-bg)\)/.test(dmBadgeRule),
    "Expected .dm-unread-badge background to bind to --dm-unread-bg or --unread-badge-bg",
  );
  assert.ok(dmBadgeRule.includes("var(--dm-unread-fg)"));
  // Non-goals: keep DM back button, incoming @user pill, and amber @ unread badge untouched.
  assert.ok(cssSrc.includes("--dm-back-fg: #1d4ed8;"));
  assert.ok(cssSrc.includes("--dm-back-fg: #93c5fd;"));
  assert.ok(cssSrc.includes("--mention-user-pill-fg: #1d4ed8;"));
  assert.ok(cssSrc.includes("--mention-user-pill-fg: #93c5fd;"));
  assert.ok(cssSrc.includes("--mention-badge-bg: #b45309;"));

  const contrastVsWhite = (hex: string) => {
    const ch = (v: number) => {
      const n = v / 255;
      return n <= 0.03928 ? n / 12.92 : ((n + 0.055) / 1.055) ** 2.4;
    };
    const r = parseInt(hex.slice(1, 3), 16);
    const g = parseInt(hex.slice(3, 5), 16);
    const b = parseInt(hex.slice(5, 7), 16);
    const lum = 0.2126 * ch(r) + 0.7152 * ch(g) + 0.0722 * ch(b);
    return 1.05 / (lum + 0.05);
  };
  assert.ok(contrastVsWhite("#d70015") >= 4.5);
  assert.ok(contrastVsWhite("#d93025") >= 4.5);
  assert.ok(contrastVsWhite("#0070b8") >= 4.5);
});

test("Issue #631 typing state: self/ignored filter, fail-closed DM guard, TTL clamping & expiry, message auto-clear, and display name fallback", () => {
  const nowMs = Date.parse("2026-12-26T12:00:00Z");

  // Display name fallback chain: local alias -> payload display_name -> presence -> history -> identity.
  assert.equal(
    resolveTypingDisplayName({
      identity: "bob",
      payloadDisplayName: "Bob Payload",
      socialAliases: { bob: "Bobby Alias" },
      presenceParticipants: [{ identity: "bob", display_name: "Bob Presence", channel_id: "c1", room_name: "r1", is_muted: false, joined_at: "" }],
      historySenderNames: { bob: "Bob History" },
    }),
    "Bobby Alias",
  );
  assert.equal(
    resolveTypingDisplayName({
      identity: "bob",
      payloadDisplayName: "Bob Payload",
      presenceParticipants: [{ identity: "bob", display_name: "Bob Presence", channel_id: "c1", room_name: "r1", is_muted: false, joined_at: "" }],
      historySenderNames: { bob: "Bob History" },
    }),
    "Bob Payload",
  );
  assert.equal(
    resolveTypingDisplayName({
      identity: "bob",
      presenceParticipants: [{ identity: "bob", display_name: "Bob Presence", channel_id: "c1", room_name: "r1", is_muted: false, joined_at: "" }],
      historySenderNames: { bob: "Bob History" },
    }),
    "Bob Presence",
  );
  assert.equal(
    resolveTypingDisplayName({
      identity: "bob",
      historySenderNames: { bob: "Bob History" },
    }),
    "Bob History",
  );
  assert.equal(resolveTypingDisplayName({ identity: "bob" }), "bob");

  // Ignores self and ignored identities.
  let res = applyTypingUpdatedEvent({
    payload: {
      scope: "channel",
      identity: "alice",
      channel_id: "lobby",
      is_typing: true,
      updated_at: "2026-12-26T12:00:00Z",
    },
    localIdentity: "alice",
    ignoredIdentities: ["mallory"],
    typingByChannel: {},
    typingByDirectPeer: {},
    nowMs,
  });
  assert.equal(res.applied, false);
  assert.deepEqual(res.typingByChannel, {});

  res = applyTypingUpdatedEvent({
    payload: {
      scope: "channel",
      identity: "mallory",
      channel_id: "lobby",
      is_typing: true,
      updated_at: "2026-12-26T12:00:00Z",
    },
    localIdentity: "alice",
    ignoredIdentities: ["mallory"],
    typingByChannel: res.typingByChannel,
    typingByDirectPeer: res.typingByDirectPeer,
    nowMs,
  });
  assert.equal(res.applied, false);

  // Fail-closed bidirectional DM guard rejects unrelated pairs and empty localIdentity.
  res = applyTypingUpdatedEvent({
    payload: {
      scope: "direct",
      identity: "carol",
      peer_identity: "dave",
      is_typing: true,
      updated_at: "2026-12-26T12:00:00Z",
    },
    localIdentity: "alice",
    typingByChannel: {},
    typingByDirectPeer: {},
    nowMs,
  });
  assert.equal(res.applied, false);
  assert.deepEqual(res.typingByDirectPeer, {});

  res = applyTypingUpdatedEvent({
    payload: {
      scope: "direct",
      identity: "bob",
      peer_identity: "alice",
      is_typing: true,
      updated_at: "2026-12-26T12:00:00Z",
    },
    localIdentity: "",
    typingByChannel: {},
    typingByDirectPeer: {},
    nowMs,
  });
  assert.equal(res.applied, false);
  assert.deepEqual(res.typingByDirectPeer, {});

  // Accepts valid DM typing and clamps TTL to [2000, 10000] ms.
  res = applyTypingUpdatedEvent({
    payload: {
      scope: "direct",
      identity: "bob",
      peer_identity: "alice",
      is_typing: true,
      expires_at: "2026-12-26T12:00:00.500Z",
      updated_at: "2026-12-26T12:00:00Z",
      display_name: "Bob",
      has_avatar: false,
      avatar_etag: "drop-me",
    },
    localIdentity: "alice",
    typingByChannel: {},
    typingByDirectPeer: {},
    nowMs,
  });
  assert.equal(res.applied, true);
  assert.equal(res.typingByDirectPeer.bob?.length, 1);
  assert.equal(res.typingByDirectPeer.bob[0].expiresAtMs, nowMs + 2000);
  assert.equal(res.typingByDirectPeer.bob[0].avatarETag, undefined);

  // Excess TTL clamps to 10000ms.
  res = applyTypingUpdatedEvent({
    payload: {
      scope: "channel",
      identity: "carol",
      channel_id: "lobby",
      is_typing: true,
      expires_at: "2026-12-26T12:01:00Z",
      updated_at: "2026-12-26T12:00:01Z",
      display_name: "Carol",
    },
    localIdentity: "alice",
    typingByChannel: res.typingByChannel,
    typingByDirectPeer: res.typingByDirectPeer,
    nowMs,
  });
  assert.equal(res.typingByChannel.lobby?.[0].expiresAtMs, nowMs + 10000);
  assert.equal(nextTypingExpiryMs(res.typingByChannel, res.typingByDirectPeer), nowMs + 2000);
  assert.deepEqual(buildLegacyTypingNamesByChannel(res.typingByChannel), { lobby: ["Carol"] });

  // Deterministic sort: updatedAt DESC, displayName ASC, identity ASC.
  res = applyTypingUpdatedEvent({
    payload: {
      scope: "channel",
      identity: "zoe",
      channel_id: "lobby",
      is_typing: true,
      updated_at: "2026-12-26T12:00:02Z",
      display_name: "Zoe",
    },
    localIdentity: "alice",
    typingByChannel: res.typingByChannel,
    typingByDirectPeer: res.typingByDirectPeer,
    nowMs,
  });
  res = applyTypingUpdatedEvent({
    payload: {
      scope: "channel",
      identity: "amy",
      channel_id: "lobby",
      is_typing: true,
      updated_at: "2026-12-26T12:00:02Z",
      display_name: "Amy",
    },
    localIdentity: "alice",
    typingByChannel: res.typingByChannel,
    typingByDirectPeer: res.typingByDirectPeer,
    nowMs,
  });
  assert.deepEqual(
    res.typingByChannel.lobby?.map((e) => e.identity),
    ["amy", "zoe", "carol"],
  );

  // Expired expires_at <= nowMs rejects and removes existing entry instead of extending.
  res = applyTypingUpdatedEvent({
    payload: {
      scope: "direct",
      identity: "bob",
      peer_identity: "alice",
      is_typing: true,
      expires_at: "2026-12-26T12:00:00Z",
      updated_at: "2026-12-26T12:00:00Z",
    },
    localIdentity: "alice",
    typingByChannel: res.typingByChannel,
    typingByDirectPeer: res.typingByDirectPeer,
    nowMs,
  });
  assert.equal(res.applied, true);
  assert.equal(res.typingByDirectPeer.bob, undefined);

  // Auto-clear on incoming channel and DM messages.
  const cleared = clearTypingForMessage({
    scope: "channel",
    channelId: "lobby",
    senderIdentity: "carol",
    typingByChannel: res.typingByChannel,
    typingByDirectPeer: res.typingByDirectPeer,
  });
  assert.equal(cleared.changed, true);
  assert.deepEqual(
    cleared.typingByChannel.lobby?.map((e) => e.identity),
    ["amy", "zoe"],
  );

  const dmActive = applyTypingUpdatedEvent({
    payload: {
      scope: "direct",
      identity: "bob",
      peer_identity: "alice",
      is_typing: true,
      updated_at: "2026-12-26T12:00:00Z",
    },
    localIdentity: "alice",
    typingByChannel: {},
    typingByDirectPeer: {},
    nowMs,
  });
  const dmCleared = clearTypingForMessage({
    scope: "direct",
    peerIdentity: "bob",
    senderIdentity: "bob",
    typingByChannel: dmActive.typingByChannel,
    typingByDirectPeer: dmActive.typingByDirectPeer,
  });
  assert.equal(dmCleared.changed, true);
  assert.equal(dmCleared.typingByDirectPeer.bob, undefined);

  // Deterministic pruning clears expired entries.
  const pruned = pruneExpiredTyping(
    cleared.typingByChannel,
    dmActive.typingByDirectPeer,
    nowMs + 10000,
  );
  assert.equal(pruned.changed, true);
  assert.deepEqual(pruned.typingByChannel, {});
  assert.deepEqual(pruned.typingByDirectPeer, {});

  // applyPublicEvent passes typing_updated through cleanly.
  const pub = applyPublicEvent([], [], {
    id: 0,
    timestamp: "2026-12-26T12:00:00Z",
    type: "typing_updated",
    typing: {
      scope: "channel",
      identity: "bob",
      channel_id: "lobby",
      is_typing: true,
      updated_at: "2026-12-26T12:00:00Z",
    },
  });
  assert.equal(pub.typingUpdated?.identity, "bob");
});

test("Issue #706: jump button tolerance, timeline folding, and stable image heights", () => {
  assert.deepEqual(resolveScrollToBottomState(0), { locked: true, showButton: false });
  assert.deepEqual(resolveScrollToBottomState(24), { locked: true, showButton: false });
  assert.deepEqual(resolveScrollToBottomState(151), { locked: false, showButton: false });
  assert.deepEqual(resolveScrollToBottomState(152), { locked: false, showButton: true });
  // Hidden from the click until the jump animation lands.
  assert.deepEqual(resolveScrollToBottomState(4000, true), { locked: true, showButton: false });

  const entries = Array.from({ length: 120 }, (_, i) => i);
  const folded = foldTimelineEntries(entries, CHAT_AUTO_FOLD_MESSAGE_WINDOW);
  assert.equal(folded.foldedCount, 70);
  assert.equal(folded.visible[0], 70);
  assert.equal(folded.visible.length, 50);
  assert.equal(foldTimelineEntries(entries, 150).visible, entries);

  const settled = { isLockedToBottom: true, isQuickLookOpen: false, windowLimit: 100, entryCount: 120 };
  assert.equal(shouldScheduleAutoFold(settled), true);
  assert.equal(shouldScheduleAutoFold({ ...settled, isLockedToBottom: false }), false);
  assert.equal(shouldScheduleAutoFold({ ...settled, isQuickLookOpen: true }), false);
  assert.equal(shouldScheduleAutoFold({ ...settled, windowLimit: 50 }), false);

  clearRememberedImageSizes();
  assert.equal(resolveChatImageSize("img"), null);
  rememberImageSize("img", 560, 480);
  assert.deepEqual(resolveChatImageSize("img"), { width: 280, height: 240 });
  assert.deepEqual(resolveChatImageSize("img", { width: 100, height: 50 }), { width: 100, height: 50 });
  for (let i = 0; i < 512; i += 1) rememberImageSize(`other-${i}`, 10, 10);
  assert.equal(resolveChatImageSize("img"), null, "oldest entry is evicted past 512");
  clearRememberedImageSizes();

  const groups = groupChatMessages(
    [
      {
        id: "m1",
        channelId: "c",
        kind: "chat",
        senderId: "me",
        senderName: "Me",
        body: "",
        attachmentIds: ["a"],
        sentAtIso: "2026-12-26T10:00:00Z",
        status: "sent",
      },
    ],
    "me",
  );
  const small = estimateChatGroupHeight(groups[0], { a: { width: 280, height: 60 } });
  const tall = estimateChatGroupHeight(groups[0], { a: { width: 280, height: 240 } });
  assert.equal(tall - small, 180);
});

test("Issue #706: channel switch progress is monotonic and keeps moving while media connects", async () => {
  let finishConnect: () => void = () => {};
  const controller = new MumboWebClientController({
    transport: new LiveKitWebVoiceTransport({
      roomFactory: { createRoom: () => new MockSwitchRoom() },
    }),
    fetchImpl: async () => new Response("{}", { status: 404 }),
  });
  const internals = controller as unknown as {
    api: unknown;
    session: { connect: () => Promise<void> };
    acquireJoinToken: () => Promise<unknown>;
  };
  try {
    internals.api = {};
    internals.acquireJoinToken = async () => ({
      url: "wss://lk.example.com",
      token: "tok",
      channel_id: "ch-a",
      room_name: "mumbo-a",
      identity: "alice",
      display_name: "Alice",
    });
    internals.session.connect = () => new Promise<void>((resolve) => (finishConnect = resolve));

    const seen: number[] = [];
    const unsubscribe = controller.subscribeChannelSwitch((sw) => {
      if (sw.phase !== "idle") seen.push(sw.progress);
    });
    const join = controller.joinChannel("ch-a");
    await new Promise((r) => setTimeout(r, 380));
    finishConnect();
    await join;
    unsubscribe();

    for (let i = 1; i < seen.length; i += 1) assert.ok(seen[i] >= seen[i - 1], "never regresses");
    for (const milestone of [0.15, 0.28, 0.4, 0.5, 0.57, 0.64, 0.96, 1]) {
      assert.ok(seen.includes(milestone), `expected ${milestone} in ${[...new Set(seen)]}`);
    }
    assert.ok(Math.max(...CHANNEL_SWITCH_PROGRESS.connectingSteps) < CHANNEL_SWITCH_PROGRESS.finalizing);
    const settled = seen.length;
    await new Promise((r) => setTimeout(r, 150));
    assert.equal(seen.length, settled, "steps stop once media is connected");
  } finally {
    controller.dispose();
  }
});

test("channel tree 4-state presentation classification and interaction gating match Apple benchmark (#758)", () => {
  const basePerms = {
    traverse: true,
    enter: true,
    speak: true,
    text_message: true,
    screen_share: true,
    screen_share_audio: true,
    camera: true,
    write_acl: false,
  };

  // Missing my_permissions defaults to enterable to prevent false lockouts.
  assert.equal(isChannelEnterable({ my_permissions: undefined }), true);
  assert.equal(classifyChannelPresentationKind({ my_permissions: undefined }, false), "channel");
  assert.equal(classifyChannelPresentationKind({ my_permissions: undefined }, true), "channel");
  assert.equal(
    classifyChannelPresentationKind({ my_permissions: undefined, has_password: true }, false),
    "passwordChannel",
  );

  // Enterable open & password channels.
  assert.equal(isChannelEnterable({ my_permissions: basePerms }), true);
  assert.equal(classifyChannelPresentationKind({ my_permissions: basePerms }, false), "channel");
  assert.equal(
    classifyChannelPresentationKind({ my_permissions: basePerms, has_password: true }, false),
    "passwordChannel",
  );
  assert.equal(
    classifyChannelPresentationKind({ my_permissions: basePerms, has_password: true }, true),
    "passwordChannel",
  );

  // Restricted (enter == false) overrides has_password and splits by sub-channels.
  const restrictedPerms = { ...basePerms, enter: false };
  assert.equal(isChannelEnterable({ my_permissions: restrictedPerms }), false);
  assert.equal(
    classifyChannelPresentationKind({ my_permissions: restrictedPerms, has_password: true }, true),
    "categoryFolder",
  );
  assert.equal(
    classifyChannelPresentationKind({ my_permissions: restrictedPerms, has_password: true }, false),
    "restrictedChannel",
  );

  // Presentation tokens match Apple 4-state spec.
  const channelPres = getChannelRowPresentation("channel");
  assert.equal(channelPres.isEnterable, true);
  assert.equal(channelPres.showsJoinAction, true);
  assert.equal(channelPres.usesCardSurfaceWhenUnselected, true);
  assert.equal(channelPres.showsTrailingPasswordBadge, false);
  assert.equal(channelPres.showsTrailingRestrictedBadge, false);
  assert.equal(channelPres.leadingIcon, "hash");

  const passwordPres = getChannelRowPresentation("passwordChannel");
  assert.equal(passwordPres.isEnterable, true);
  assert.equal(passwordPres.showsJoinAction, true);
  assert.equal(passwordPres.showsTrailingPasswordBadge, true);
  assert.equal(passwordPres.showsTrailingRestrictedBadge, false);
  assert.equal(passwordPres.leadingIcon, "hash");

  const folderExpanded = getChannelRowPresentation("categoryFolder", true);
  assert.equal(folderExpanded.isEnterable, false);
  assert.equal(folderExpanded.isCategoryFolder, true);
  assert.equal(folderExpanded.showsJoinAction, false);
  assert.equal(folderExpanded.usesCardSurfaceWhenUnselected, false);
  assert.equal(folderExpanded.showsTrailingPasswordBadge, false);
  assert.equal(folderExpanded.showsTrailingRestrictedBadge, false);
  assert.equal(folderExpanded.leadingIcon, "folder");
  assert.equal(folderExpanded.restingOpacity, 1.0);
  assert.equal(getChannelRowPresentation("categoryFolder", false).leadingIcon, "folder-fill");

  const restrictedPres = getChannelRowPresentation("restrictedChannel");
  assert.equal(restrictedPres.isEnterable, false);
  assert.equal(restrictedPres.isCategoryFolder, false);
  assert.equal(restrictedPres.showsJoinAction, false);
  assert.equal(restrictedPres.usesCardSurfaceWhenUnselected, false);
  assert.equal(restrictedPres.showsTrailingPasswordBadge, false);
  assert.equal(restrictedPres.showsTrailingRestrictedBadge, false);
  assert.equal(restrictedPres.leadingIcon, "lock-slash");
  assert.equal(restrictedPres.restingOpacity, 0.78);

  // Pointer & keyboard interaction gating: non-enterable nodes never join.
  for (const kind of ["channel", "passwordChannel"] as const) {
    assert.equal(resolveChannelRowAction(kind, "click"), "select");
    assert.equal(resolveChannelRowAction(kind, "dblclick"), "join");
    assert.equal(resolveChannelRowAction(kind, "enter"), "join");
    assert.equal(resolveChannelRowAction(kind, "space"), "select");
  }
  assert.equal(resolveChannelRowAction("categoryFolder", "click"), "toggle_collapse");
  assert.equal(resolveChannelRowAction("categoryFolder", "dblclick"), "none");
  assert.equal(resolveChannelRowAction("categoryFolder", "enter"), "toggle_collapse");
  assert.equal(resolveChannelRowAction("categoryFolder", "space"), "toggle_collapse");

  assert.equal(resolveChannelRowAction("restrictedChannel", "click"), "select");
  assert.equal(resolveChannelRowAction("restrictedChannel", "dblclick"), "none");
  assert.equal(resolveChannelRowAction("restrictedChannel", "enter"), "select");
  assert.equal(resolveChannelRowAction("restrictedChannel", "space"), "select");

  // Memoization comparator tracks presentationKind transitions.
  const baseRow = {
    channelId: "c1",
    name: "Events",
    description: "",
    maxUsers: 0,
    memberCount: 0,
    e2eeEnabled: false,
    presentationKind: "categoryFolder" as const,
    depth: 0,
    hasChildren: true,
    isExpanded: true,
    isSelected: false,
    isCurrent: false,
    isSwitching: false,
    liveCount: 0,
    unreadCount: 0,
    mentionUnreadCount: 0,
    isDropTarget: false,
    isDropDenied: false,
  };
  assert.equal(areChannelRowPropsEqual(baseRow, { ...baseRow }), true);
  assert.equal(
    areChannelRowPropsEqual(baseRow, { ...baseRow, presentationKind: "channel" }),
    false,
  );

  // Source contract checks: inline SVG, join gating, zero per-row backdrop-filter, zero CDN.
  const paneSrc = readFileSync(join(import.meta.dirname, "../src/app/ChannelTreePane.tsx"), "utf8");
  assert.match(paneSrc, /InlineIconFolder/);
  assert.match(paneSrc, /InlineIconLockSlash/);
  assert.match(paneSrc, /presentation\.showsJoinAction && \(/);
  assert.match(paneSrc, /presentation\.showsJoinAction && isSelected/);
  assert.match(paneSrc, /const hasSubChannels = node\.children\.length > 0;/);
  assert.doesNotMatch(paneSrc, /backdrop-filter/);
  assert.doesNotMatch(paneSrc, /https?:\/\//);

  const cssSrc = readFileSync(join(import.meta.dirname, "../src/styles/theme.css"), "utf8");
  const categoryBlock = cssSrc.match(/\.channel-row\.kind-category-folder\s*\{[^}]*\}/)?.[0] ?? "";
  const restrictedBlock = cssSrc.match(/\.channel-row\.kind-restricted\s*\{[^}]*\}/)?.[0] ?? "";
  assert.ok(categoryBlock.includes("background: transparent"));
  assert.ok(restrictedBlock.includes("background: transparent"));
  assert.ok(restrictedBlock.includes("opacity: 0.78"));
  assert.doesNotMatch(categoryBlock, /backdrop-filter/);
  assert.doesNotMatch(restrictedBlock, /backdrop-filter/);
});

test("Issue #706: editing an older message unlocks the timeline from the bottom", () => {
  const container = { top: 48, height: 700 };
  assert.equal(centeringLeavesBottom({ top: -900, height: 56 }, container, 1010), true);
  // Already near the bottom, or nothing left to scroll: stay locked.
  assert.equal(centeringLeavesBottom({ top: 520, height: 56 }, container, 1010), false);
  assert.equal(centeringLeavesBottom({ top: 60, height: 56 }, container, 0), false);
});
