import assert from "node:assert/strict";
import { test } from "node:test";

import {
  AUDIO_PREFS_STORAGE_KEY,
  DEFAULT_AUDIO_PREFERENCES,
  DEFAULT_VAD_LOWER_THRESHOLD,
  DEFAULT_VAD_UPPER_THRESHOLD,
  INITIAL_WEB_APP_STATE,
  SPLIT_ACTIVATE_WIDTH_PX,
  SPLIT_DEACTIVATE_WIDTH_PX,
  SYSTEM_DEFAULT_DEVICE_ID,
  VAD_THRESHOLD_SCALE_VERSION,
  amplitudeToNormalizedDbfs,
  applyPublicEvent,
  audioDevicePickerSelection,
  buildFilteredChannelTree,
  buildParticipantMapByChannel,
  canSendComposerDraft,
  classifyLatencyTone,
  collectChannelGalleryAttachmentIds,
  computeSplitViewEnabled,
  dbfsToNormalized,
  displayMeterLevelDbfs,
  formatAudioProfileBadge,
  formatQoSRows,
  formattedDbfs,
  getInitials,
  getUploadedAttachmentIds,
  groupChatMessages,
  hasInFlightPendingAttachments,
  isChannelFull,
  loadAudioPreferences,
  normalizedToDbfs,
  resolveSelectedDeviceId,
  sanitizeIdentity,
  saveAudioPreferences,
  snapVolumeGain,
  systemDefaultDeviceLabel,
  tokenizeSafeMessageLinks,
} from "../src/app/state.ts";
import type { AudioDeviceOption, ChatMessageEntry, PendingAttachmentState, StorageLike } from "../src/app/state.ts";
import type { Channel, PresenceParticipant } from "../src/index.ts";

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
