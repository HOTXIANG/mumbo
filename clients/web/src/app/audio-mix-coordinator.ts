/**
 * Pure, zero-DOM ADR-0009 server-mixed downlink audio coordinator for Mumbo Web.
 *
 * Implements:
 * - Deterministic downlink mode resolution (E2EE > mixer availability > client override > mixed)
 * - ~50 ms trailing debounce for non-split per-speaker volume (0.0..3.0) & mute sync (PUT/DELETE)
 * - Join & late-join hydration of persisted per-(server, remote_user) split/volume/mute preferences
 * - Anti-double-audio split-out (PUT { split: true } -> ACK -> subscribe raw track)
 *   and re-fold (mute & unsubscribe raw track FIRST -> PUT { split: false })
 * - Strictly scoped single-speaker ACK timeout / failure isolation (never drops room to Direct)
 * - Live in-room mixed <-> direct hot-switching with zero reconnect & 3s grace timeout
 * - Fail-closed E2EE, mixer-disconnect, mix-track-missing grace, and legacy server fallbacks
 *
 * Compatible with TypeScript `strict: true` + `verbatimModuleSyntax: true`
 * and Node 22+/24+ native type stripping.
 */

import {
  AUDIO_MIX_MAX_SPEAKERS,
  DEFAULT_AUDIO_MIX_CHANNELS,
  DEFAULT_AUDIO_MIX_SAMPLE_RATE_HZ,
  DEFAULT_AUDIO_MIXER_IDENTITY,
  buildDefaultMixTrackName,
  clampAudioMixVolume,
  isAudioMixE2EEForbiddenError,
  isAudioMixEndpointUnavailableError,
  isValidAudioMixSpeakerKey,
} from "../index.ts";
import type {
  AudioMixFallbackReason,
  AudioMixPreferences,
  AudioMixSyncState,
  DownlinkAudioMode,
  SpeakerMixPreferenceUpdate,
  TokenAudioMixConfig,
  UpdateAudioMixPreferencesRequest,
} from "../index.ts";
import type {
  AudioMixTransportEvent,
  DownlinkAudioRoutingDirective,
} from "../livekit-transport.ts";

export const DEFAULT_VOLUME_DEBOUNCE_MS = 50;
export const DEFAULT_SPEAKER_ACK_TIMEOUT_MS = 3_000;
export const DEFAULT_MODE_SWITCH_TIMEOUT_MS = 3_000;
export const DEFAULT_MIX_TRACK_MISSING_GRACE_MS = 3_000;
export const DEFAULT_ACK_POLL_INTERVAL_MS = 50;

export type SpeakerMixPhase =
  | "mixed"
  | "split_requested"
  | "raw_subscribing"
  | "split"
  | "fold_requested"
  | "fold_syncing";

export type AudioMixRoomTransition = "idle" | "switching_to_mixed" | "switching_to_direct";

export type AudioMixParticipantRoute = "server" | "local_track";

export interface CoordinatorSpeakerPreference {
  gain: number;
  muted: boolean;
}

export interface DownlinkAudioMixState {
  preferredMode: DownlinkAudioMode;
  effectiveMode: DownlinkAudioMode;
  reason: AudioMixFallbackReason;
  mixerIdentity: string;
  mixTrackName: string;
  sampleRateHz: number;
  channels: number;
  mixedTrackCount: number;
  splitCount: number;
  directTrackCount: number;
  splitIdentities: string[];
  pendingSplitIdentities: string[];
  failedSplitIdentities: Record<string, string>;
  isModeSwitchInFlight: boolean;
  syncState: AudioMixSyncState;
  revision: number;
  appliedRevision: number;
  isMixerHealthy: boolean;
  serverSupportsAudioMix: boolean;
  isE2EEChannel: boolean;
}

export const INITIAL_DOWNLINK_AUDIO_MIX_STATE: Readonly<DownlinkAudioMixState> = Object.freeze({
  preferredMode: "mixed",
  effectiveMode: "direct",
  reason: "mixer_unavailable",
  mixerIdentity: DEFAULT_AUDIO_MIXER_IDENTITY,
  mixTrackName: "",
  sampleRateHz: DEFAULT_AUDIO_MIX_SAMPLE_RATE_HZ,
  channels: DEFAULT_AUDIO_MIX_CHANNELS,
  mixedTrackCount: 0,
  splitCount: 0,
  directTrackCount: 0,
  splitIdentities: [],
  pendingSplitIdentities: [],
  failedSplitIdentities: {},
  isModeSwitchInFlight: false,
  syncState: "unavailable",
  revision: 0,
  appliedRevision: 0,
  isMixerHealthy: false,
  serverSupportsAudioMix: false,
  isE2EEChannel: false,
});

export interface AudioMixServerSync {
  getPreferences(channelId: string): Promise<AudioMixPreferences | null>;
  putPreferences(
    channelId: string,
    update: UpdateAudioMixPreferencesRequest,
  ): Promise<AudioMixPreferences | null>;
  deletePreferences(channelId: string): Promise<AudioMixPreferences | null>;
}

export interface AudioMixTransportDriver {
  applyDownlinkAudioRouting(directive: DownlinkAudioRoutingDirective): void | Promise<void>;
  prepareLocalFoldUnsubscribe(identity: string): Promise<void>;
}

export interface AudioMixTimerScheduler {
  setTimeout(fn: () => void, delayMs: number): unknown;
  clearTimeout(handle: unknown): void;
}

export interface AudioMixCoordinatorOptions {
  serverSync?: AudioMixServerSync | null;
  transportDriver?: AudioMixTransportDriver | null;
  scheduler?: AudioMixTimerScheduler;
  volumeDebounceMs?: number;
  speakerAckTimeoutMs?: number;
  modeSwitchTimeoutMs?: number;
  mixTrackMissingGraceMs?: number;
  ackPollIntervalMs?: number;
  onStateChange?: (state: DownlinkAudioMixState) => void;
  onRoutingChange?: (routing: DownlinkAudioRoutingDirective) => void;
  onAutoSplitForPlugins?: (identity: string) => void;
  onScopedSpeakerFailure?: (identity: string, message: string) => void;
}

export interface ConfigureChannelJoinInput {
  channelId: string;
  listenerIdentity: string;
  audioMix?: TokenAudioMixConfig | null;
  isE2EE: boolean;
  serverSupportsAudioMix: boolean;
  userPreferredMode: DownlinkAudioMode;
  persistedManualSplits: Iterable<string>;
  persistedAudioPreferences: Readonly<Record<string, CoordinatorSpeakerPreference>>;
  enabledPluginIdentities: Iterable<string>;
  initialRemoteIdentities?: Iterable<string>;
}

interface InternalSpeakerState {
  phase: SpeakerMixPhase;
  pendingSplitTargetRevision: number | null;
  pendingFoldTargetRevision: number | null;
  ackTimeoutHandle: unknown | null;
  scopedError: string | null;
}

const DEFAULT_SCHEDULER: AudioMixTimerScheduler = {
  setTimeout: (fn, delayMs) => globalThis.setTimeout(fn, delayMs),
  clearTimeout: (handle) => globalThis.clearTimeout(handle as ReturnType<typeof setTimeout>),
};

function isDefaultSpeakerAudio(pref: CoordinatorSpeakerPreference | undefined): boolean {
  if (!pref) return true;
  return !pref.muted && Math.abs(clampAudioMixVolume(pref.gain) - 1.0) < 1e-6;
}

function isKnownFallbackReason(reason: AudioMixFallbackReason): boolean {
  return (
    reason === "default" ||
    reason === "e2ee" ||
    reason === "mixer_unavailable" ||
    reason === "client_override"
  );
}

function shallowEqualRecord(
  a: Readonly<Record<string, string>>,
  b: Readonly<Record<string, string>>,
): boolean {
  const keysA = Object.keys(a);
  const keysB = Object.keys(b);
  if (keysA.length !== keysB.length) return false;
  for (const key of keysA) {
    if (a[key] !== b[key]) return false;
  }
  return true;
}

function shallowEqualStringArray(a: readonly string[], b: readonly string[]): boolean {
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    if (a[i] !== b[i]) return false;
  }
  return true;
}

function areStatesEqual(a: DownlinkAudioMixState, b: DownlinkAudioMixState): boolean {
  return (
    a.preferredMode === b.preferredMode &&
    a.effectiveMode === b.effectiveMode &&
    a.reason === b.reason &&
    a.mixerIdentity === b.mixerIdentity &&
    a.mixTrackName === b.mixTrackName &&
    a.sampleRateHz === b.sampleRateHz &&
    a.channels === b.channels &&
    a.mixedTrackCount === b.mixedTrackCount &&
    a.splitCount === b.splitCount &&
    a.directTrackCount === b.directTrackCount &&
    a.isModeSwitchInFlight === b.isModeSwitchInFlight &&
    a.syncState === b.syncState &&
    a.revision === b.revision &&
    a.appliedRevision === b.appliedRevision &&
    a.isMixerHealthy === b.isMixerHealthy &&
    a.serverSupportsAudioMix === b.serverSupportsAudioMix &&
    a.isE2EEChannel === b.isE2EEChannel &&
    shallowEqualStringArray(a.splitIdentities, b.splitIdentities) &&
    shallowEqualStringArray(a.pendingSplitIdentities, b.pendingSplitIdentities) &&
    shallowEqualRecord(a.failedSplitIdentities, b.failedSplitIdentities)
  );
}

function areStringSetsEqual(a: ReadonlySet<string>, b: ReadonlySet<string>): boolean {
  if (a.size !== b.size) return false;
  for (const item of a) {
    if (!b.has(item)) return false;
  }
  return true;
}

function areDirectivesEqual(
  a: DownlinkAudioRoutingDirective,
  b: DownlinkAudioRoutingDirective,
): boolean {
  return (
    a.mode === b.mode &&
    a.reason === b.reason &&
    a.mixerIdentity === b.mixerIdentity &&
    a.mixTrackName === b.mixTrackName &&
    a.subscribeMixTrack === b.subscribeMixTrack &&
    a.muteMixTrackPlayout === b.muteMixTrackPlayout &&
    areStringSetsEqual(a.subscribedRawIdentities, b.subscribedRawIdentities) &&
    areStringSetsEqual(a.locallyRoutedIdentities, b.locallyRoutedIdentities) &&
    areStringSetsEqual(a.locallyMutedForFoldIdentities, b.locallyMutedForFoldIdentities)
  );
}

export class AudioMixCoordinator {
  private readonly scheduler: AudioMixTimerScheduler;
  private serverSync: AudioMixServerSync | null;
  private transportDriver: AudioMixTransportDriver | null;

  readonly volumeDebounceMs: number;
  readonly speakerAckTimeoutMs: number;
  readonly modeSwitchTimeoutMs: number;
  readonly mixTrackMissingGraceMs: number;
  readonly ackPollIntervalMs: number;

  private readonly onStateChange?: (state: DownlinkAudioMixState) => void;
  private readonly onRoutingChange?: (routing: DownlinkAudioRoutingDirective) => void;
  private readonly onAutoSplitForPlugins?: (identity: string) => void;
  private readonly onScopedSpeakerFailure?: (identity: string, message: string) => void;

  private sessionGeneration = 0;
  private activeChannelId: string | null = null;
  private selfIdentity = "";
  private serverSupportsAudioMix = false;
  private isE2EEChannel = false;
  private isMixerHealthy = false;
  private userPreferredMode: DownlinkAudioMode = "mixed";
  private effectiveMode: DownlinkAudioMode = "direct";
  private effectiveReason: AudioMixFallbackReason = "mixer_unavailable";
  private mixerIdentity = DEFAULT_AUDIO_MIXER_IDENTITY;
  private mixTrackName = "";
  private sampleRateHz = DEFAULT_AUDIO_MIX_SAMPLE_RATE_HZ;
  private channels = DEFAULT_AUDIO_MIX_CHANNELS;

  private knownRemoteIdentities = new Set<string>();
  private manualSplitIdentities = new Set<string>();
  private enabledPluginIdentities = new Set<string>();
  private speakerPreferences = new Map<string, CoordinatorSpeakerPreference>();
  private speakerStates = new Map<string, InternalSpeakerState>();
  private syncedServerSpeakerKeys = new Set<string>();

  private latestKnownRevision = 0;
  private latestAppliedRevision = 0;
  private latestSyncState: AudioMixSyncState = "unavailable";

  private roomTransition: AudioMixRoomTransition = "idle";
  private pendingModeSwitchTargetRevision: number | null = null;
  private isMixTrackSubscribed = false;
  private isAckPollInFlight = false;
  private pendingResetAllToDefaults = false;

  private volumeDebounceHandle: unknown | null = null;
  private ackPollHandle: unknown | null = null;
  private modeSwitchTimeoutHandle: unknown | null = null;
  private mixTrackMissingGraceHandle: unknown | null = null;
  private disposed = false;

  private currentState: DownlinkAudioMixState = { ...INITIAL_DOWNLINK_AUDIO_MIX_STATE };
  private currentRouting: DownlinkAudioRoutingDirective = {
    mode: "direct",
    reason: "mixer_unavailable",
    mixerIdentity: DEFAULT_AUDIO_MIXER_IDENTITY,
    mixTrackName: "",
    subscribedRawIdentities: new Set<string>(),
    locallyRoutedIdentities: new Set<string>(),
    locallyMutedForFoldIdentities: new Set<string>(),
    subscribeMixTrack: false,
    muteMixTrackPlayout: false,
  };

  constructor(options: AudioMixCoordinatorOptions = {}) {
    this.scheduler = options.scheduler ?? DEFAULT_SCHEDULER;
    this.serverSync = options.serverSync ?? null;
    this.transportDriver = options.transportDriver ?? null;
    this.volumeDebounceMs = Math.max(0, options.volumeDebounceMs ?? DEFAULT_VOLUME_DEBOUNCE_MS);
    this.speakerAckTimeoutMs = Math.max(
      10,
      options.speakerAckTimeoutMs ?? DEFAULT_SPEAKER_ACK_TIMEOUT_MS,
    );
    this.modeSwitchTimeoutMs = Math.max(
      10,
      options.modeSwitchTimeoutMs ?? DEFAULT_MODE_SWITCH_TIMEOUT_MS,
    );
    this.mixTrackMissingGraceMs = Math.max(
      10,
      options.mixTrackMissingGraceMs ?? DEFAULT_MIX_TRACK_MISSING_GRACE_MS,
    );
    this.ackPollIntervalMs = Math.max(
      5,
      options.ackPollIntervalMs ?? DEFAULT_ACK_POLL_INTERVAL_MS,
    );
    this.onStateChange = options.onStateChange;
    this.onRoutingChange = options.onRoutingChange;
    this.onAutoSplitForPlugins = options.onAutoSplitForPlugins;
    this.onScopedSpeakerFailure = options.onScopedSpeakerFailure;
    this.recomputeAndEmit();
  }

  setServerSync(sync: AudioMixServerSync | null): void {
    this.serverSync = sync;
  }

  setTransportDriver(driver: AudioMixTransportDriver | null): void {
    this.transportDriver = driver;
  }

  getState(): DownlinkAudioMixState {
    return {
      ...this.currentState,
      splitIdentities: [...this.currentState.splitIdentities],
      pendingSplitIdentities: [...this.currentState.pendingSplitIdentities],
      failedSplitIdentities: { ...this.currentState.failedSplitIdentities },
    };
  }

  getRouting(): DownlinkAudioRoutingDirective {
    return this.currentRouting;
  }

  getRoomTransition(): AudioMixRoomTransition {
    return this.roomTransition;
  }

  getSpeakerPhase(identity: string): SpeakerMixPhase {
    return this.speakerStates.get(identity)?.phase ?? "mixed";
  }

  isManuallySplit(identity: string): boolean {
    return this.manualSplitIdentities.has(identity);
  }

  hasEnabledPlugins(identity: string): boolean {
    return this.enabledPluginIdentities.has(identity);
  }

  desiredSplit(identity: string): boolean {
    if (!this.isValidHumanSpeaker(identity)) return false;
    return this.manualSplitIdentities.has(identity) || this.enabledPluginIdentities.has(identity);
  }

  getParticipantRoute(identity: string): AudioMixParticipantRoute {
    if (this.effectiveMode === "direct") return "local_track";
    const state = this.speakerStates.get(identity);
    if (!state) return "server";
    switch (state.phase) {
      case "raw_subscribing":
      case "split":
      case "fold_requested":
        return "local_track";
      case "mixed":
      case "split_requested":
      case "fold_syncing":
        return "server";
    }
  }

  get canHotSwitchToMixed(): boolean {
    return (
      this.activeChannelId !== null &&
      !this.isE2EEChannel &&
      this.serverSupportsAudioMix &&
      this.isMixerHealthy
    );
  }

  updateServerCapabilities(supportsServerAudioMix: boolean): void {
    this.serverSupportsAudioMix = Boolean(supportsServerAudioMix);
    if (!this.serverSupportsAudioMix && this.activeChannelId === null) {
      this.isMixerHealthy = false;
      this.effectiveMode = "direct";
      this.effectiveReason = "mixer_unavailable";
      this.latestSyncState = "unavailable";
    } else if (this.serverSupportsAudioMix && this.activeChannelId === null) {
      this.isMixerHealthy = true;
      this.effectiveMode = this.userPreferredMode;
      this.effectiveReason = this.userPreferredMode === "mixed" ? "default" : "client_override";
      this.latestSyncState = "applied";
    }
    this.recomputeAndEmit();
  }

  setDisconnectedPreferenceState(params: {
    userPreferredMode: DownlinkAudioMode;
    manualSplitIdentities?: Iterable<string>;
    enabledPluginIdentities?: Iterable<string>;
  }): void {
    this.userPreferredMode = params.userPreferredMode === "direct" ? "direct" : "mixed";
    if (params.manualSplitIdentities) {
      this.manualSplitIdentities = this.sanitizeIdentities(params.manualSplitIdentities);
    }
    if (params.enabledPluginIdentities) {
      this.enabledPluginIdentities = this.sanitizeIdentities(params.enabledPluginIdentities);
    }
    if (this.activeChannelId === null) {
      if (this.serverSupportsAudioMix) {
        this.effectiveMode = this.userPreferredMode;
        this.effectiveReason = this.userPreferredMode === "mixed" ? "default" : "client_override";
        this.latestSyncState = "applied";
      }
      this.recomputeAndEmit();
    }
  }

  /**
   * Configures the coordinator BEFORE `room.connect()` using `JoinTokenResponse.audio_mix`.
   * Returns the initial declarative routing directive to apply to `LiveKitWebVoiceTransport`.
   */
  configureForChannelJoin(input: ConfigureChannelJoinInput): DownlinkAudioRoutingDirective {
    this.cancelAllTimers();
    this.sessionGeneration += 1;
    this.activeChannelId = input.channelId.trim() || null;
    this.selfIdentity = input.listenerIdentity.trim();
    this.serverSupportsAudioMix = Boolean(input.serverSupportsAudioMix);
    this.isE2EEChannel = Boolean(input.isE2EE) || input.audioMix?.reason === "e2ee";
    this.userPreferredMode = input.userPreferredMode === "direct" ? "direct" : "mixed";
    this.mixerIdentity =
      input.audioMix?.mixer_identity?.trim() || DEFAULT_AUDIO_MIXER_IDENTITY;
    this.mixTrackName =
      input.audioMix?.mix_track_name?.trim() || buildDefaultMixTrackName(this.selfIdentity);
    this.sampleRateHz = input.audioMix?.sample_rate_hz || DEFAULT_AUDIO_MIX_SAMPLE_RATE_HZ;
    this.channels = input.audioMix?.channels || DEFAULT_AUDIO_MIX_CHANNELS;

    this.manualSplitIdentities = this.sanitizeIdentities(input.persistedManualSplits);
    this.enabledPluginIdentities = this.sanitizeIdentities(input.enabledPluginIdentities);
    this.speakerPreferences = this.sanitizeSpeakerPreferences(input.persistedAudioPreferences);
    this.knownRemoteIdentities = this.sanitizeIdentities(input.initialRemoteIdentities ?? []);
    this.speakerStates.clear();
    this.syncedServerSpeakerKeys.clear();
    this.latestKnownRevision = 0;
    this.latestAppliedRevision = 0;
    this.roomTransition = "idle";
    this.pendingModeSwitchTargetRevision = null;
    this.isMixTrackSubscribed = false;
    this.isAckPollInFlight = false;
    this.pendingResetAllToDefaults = false;

    const audioMix = input.audioMix ?? null;
    // ADR-0009 §3 precedence: E2EE > mixer availability > client override > default mixed.
    if (this.isE2EEChannel) {
      this.isMixerHealthy = false;
      this.effectiveMode = "direct";
      this.effectiveReason = "e2ee";
      this.latestSyncState = "unavailable";
    } else if (audioMix) {
      if (audioMix.reason === "mixer_unavailable" || !isKnownFallbackReason(audioMix.reason)) {
        this.isMixerHealthy = false;
        this.effectiveMode = "direct";
        this.effectiveReason = audioMix.reason;
        this.latestSyncState = "unavailable";
      } else if (audioMix.reason === "client_override" || audioMix.mode === "direct") {
        this.isMixerHealthy = this.serverSupportsAudioMix;
        this.effectiveMode = "direct";
        this.effectiveReason = "client_override";
        this.latestSyncState = "applied";
      } else {
        this.isMixerHealthy = true;
        this.serverSupportsAudioMix = true;
        this.effectiveMode = "mixed";
        this.effectiveReason = "default";
        this.latestSyncState = "applied";
      }
    } else {
      // Legacy server or token without `audio_mix` -> silent direct fallback.
      this.isMixerHealthy = false;
      this.effectiveMode = "direct";
      this.effectiveReason = "mixer_unavailable";
      this.latestSyncState = "unavailable";
    }

    // Anti-double-audio on join: speakers that need split stay in `split_requested`
    // (raw track unsubscribed) until hydration PUT receives server ACK.
    if (this.effectiveMode === "mixed") {
      for (const id of this.hydrationSplitCandidates()) {
        this.speakerStates.set(id, {
          phase: "split_requested",
          pendingSplitTargetRevision: null,
          pendingFoldTargetRevision: null,
          ackTimeoutHandle: null,
          scopedError: null,
        });
      }
    }

    this.recomputeAndEmit(true);
    return this.currentRouting;
  }

  /**
   * Hydrates persisted per-(server, remote_user) volume, mute, manual split, and enabled FX
   * preferences to the server immediately after channel join.
   */
  hydrateAfterChannelJoin(remoteIdentities: Iterable<string> = []): void {
    for (const id of this.sanitizeIdentities(remoteIdentities)) {
      this.knownRemoteIdentities.add(id);
    }

    if (this.activeChannelId === null || this.effectiveMode !== "mixed") {
      this.recomputeAndEmit();
      return;
    }

    const desiredSplits = this.hydrationSplitCandidates();
    const newlyRequestedSplits = new Set<string>();
    for (const id of desiredSplits) {
      const existing = this.speakerStates.get(id);
      if (!existing || existing.phase === "mixed" || existing.phase === "split_requested") {
        this.speakerStates.set(id, {
          phase: "split_requested",
          pendingSplitTargetRevision: existing?.pendingSplitTargetRevision ?? null,
          pendingFoldTargetRevision: null,
          ackTimeoutHandle: existing?.ackTimeoutHandle ?? null,
          scopedError: null,
        });
        newlyRequestedSplits.add(id);
      }
    }

    const speakers = this.buildSpeakerPayloadMap(desiredSplits);
    this.recomputeAndEmit();

    if (Object.keys(speakers).length === 0) {
      return;
    }
    for (const id of newlyRequestedSplits) {
      this.armSpeakerAckTimeout(id);
    }
    this.sendPreferencesPut({
      mode: undefined,
      speakers,
      scopedSplitIdentities: newlyRequestedSplits,
      scopedFoldIdentities: new Set<string>(),
      isModeSwitch: null,
    });
  }

  handleRemoteParticipantJoined(identity: string): void {
    const trimmed = identity.trim();
    if (!this.isValidHumanSpeaker(trimmed)) return;
    const isNew = !this.knownRemoteIdentities.has(trimmed);
    this.knownRemoteIdentities.add(trimmed);

    if (this.activeChannelId === null) {
      this.recomputeAndEmit();
      return;
    }

    if (this.effectiveMode === "mixed") {
      if (this.desiredSplit(trimmed)) {
        const phase = this.getSpeakerPhase(trimmed);
        if (phase === "mixed" || phase === "fold_syncing") {
          this.reconcileSpeakerSplits(new Set([trimmed]));
          return;
        }
      } else {
        const pref = this.speakerPreferences.get(trimmed);
        if (!isDefaultSpeakerAudio(pref) && !this.syncedServerSpeakerKeys.has(trimmed)) {
          this.scheduleVolumeSyncDebounce();
        }
      }
    }

    if (isNew) {
      this.recomputeAndEmit();
    }
  }

  handleRemoteParticipantLeft(identity: string): void {
    const trimmed = identity.trim();
    if (!this.isValidHumanSpeaker(trimmed)) return;
    this.knownRemoteIdentities.delete(trimmed);
    const state = this.speakerStates.get(trimmed);
    if (state) {
      if (state.ackTimeoutHandle !== null) {
        this.scheduler.clearTimeout(state.ackTimeoutHandle);
      }
      this.speakerStates.delete(trimmed);
    }
    this.recomputeAndEmit();
  }

  handleRoomDisconnected(): void {
    this.cancelAllTimers();
    this.sessionGeneration += 1;
    this.activeChannelId = null;
    this.roomTransition = "idle";
    this.pendingModeSwitchTargetRevision = null;
    this.isMixTrackSubscribed = false;
    this.isAckPollInFlight = false;
    this.pendingResetAllToDefaults = false;
    this.isE2EEChannel = false;
    this.knownRemoteIdentities.clear();
    this.speakerStates.clear();
    this.syncedServerSpeakerKeys.clear();
    this.latestKnownRevision = 0;
    this.latestAppliedRevision = 0;
    if (!this.serverSupportsAudioMix) {
      this.effectiveMode = "direct";
      this.effectiveReason = "mixer_unavailable";
      this.isMixerHealthy = false;
      this.latestSyncState = "unavailable";
    } else {
      this.effectiveMode = this.userPreferredMode;
      this.effectiveReason = this.userPreferredMode === "mixed" ? "default" : "client_override";
      this.isMixerHealthy = true;
      this.latestSyncState = "applied";
    }
    this.recomputeAndEmit();
  }

  /**
   * Live in-room `mixed <-> direct` hot-switching via `PUT /api/v1/channels/{id}/audio-mix/preferences`
   * with zero LiveKit reconnect or token re-mint.
   */
  requestModeSwitch(targetMode: DownlinkAudioMode): void {
    const normalized: DownlinkAudioMode = targetMode === "direct" ? "direct" : "mixed";
    this.userPreferredMode = normalized;

    if (this.activeChannelId === null) {
      if (this.serverSupportsAudioMix) {
        this.effectiveMode = normalized;
        this.effectiveReason = normalized === "mixed" ? "default" : "client_override";
      }
      this.recomputeAndEmit();
      return;
    }

    if (normalized === "mixed") {
      if (this.isE2EEChannel || !this.serverSupportsAudioMix || !this.isMixerHealthy) {
        this.recomputeAndEmit();
        return;
      }
      if (this.effectiveMode === "mixed" && this.roomTransition === "idle") {
        this.recomputeAndEmit();
        return;
      }
      if (this.roomTransition === "switching_to_mixed") {
        return;
      }
      this.beginLiveSwitchToMixed();
    } else {
      if (this.effectiveMode === "direct" && this.roomTransition === "idle") {
        this.recomputeAndEmit();
        return;
      }
      this.beginLiveSwitchToDirect();
    }
  }

  private beginLiveSwitchToDirect(): void {
    this.cancelVolumeDebounce();
    this.cancelAckPoll();
    this.cancelModeSwitchTimeout();
    this.cancelMixTrackMissingGrace();
    this.cancelAllSpeakerAckTimeouts();

    this.roomTransition = "switching_to_direct";
    this.pendingModeSwitchTargetRevision = null;
    this.effectiveMode = "direct";
    this.effectiveReason = this.isE2EEChannel
      ? "e2ee"
      : this.isMixerHealthy
        ? "client_override"
        : "mixer_unavailable";
    this.isMixTrackSubscribed = false;
    this.speakerStates.clear();

    const speakers = this.buildSpeakerPayloadMap(this.allDesiredSplitIdentities());
    this.roomTransition = "idle";
    // Immediately unsubscribe mumbo-mix:<self> & subscribe raw tracks with local WebAudio gains.
    this.recomputeAndEmit();

    this.sendPreferencesPut({
      mode: "direct",
      speakers,
      scopedSplitIdentities: new Set<string>(),
      scopedFoldIdentities: new Set<string>(),
      isModeSwitch: "direct",
    });
  }

  private beginLiveSwitchToMixed(): void {
    this.cancelVolumeDebounce();
    this.cancelAckPoll();
    this.cancelModeSwitchTimeout();
    this.cancelMixTrackMissingGrace();

    this.roomTransition = "switching_to_mixed";
    this.pendingModeSwitchTargetRevision = null;

    // Keep effectiveMode === "direct" while waiting (zero dropped audio) and subscribe
    // mumbo-mix:<self> muted until server ACK + track subscribe both succeed.
    this.recomputeAndEmit();

    const expectedGen = this.sessionGeneration;
    this.modeSwitchTimeoutHandle = this.scheduler.setTimeout(() => {
      if (this.disposed || this.sessionGeneration !== expectedGen) return;
      this.modeSwitchTimeoutHandle = null;
      this.handleModeSwitchToMixedTimeout();
    }, this.modeSwitchTimeoutMs);

    const speakers = this.buildSpeakerPayloadMap(this.allDesiredSplitIdentities());
    this.sendPreferencesPut({
      mode: "mixed",
      speakers,
      scopedSplitIdentities: new Set<string>(),
      scopedFoldIdentities: new Set<string>(),
      isModeSwitch: "mixed",
    });
  }

  private tryCompleteModeSwitchToMixed(): void {
    if (
      this.roomTransition !== "switching_to_mixed" ||
      this.pendingModeSwitchTargetRevision === null ||
      this.latestAppliedRevision < this.pendingModeSwitchTargetRevision ||
      !this.isMixTrackSubscribed
    ) {
      return;
    }

    this.cancelModeSwitchTimeout();
    this.cancelAckPoll();
    this.roomTransition = "idle";
    this.pendingModeSwitchTargetRevision = null;
    this.effectiveMode = "mixed";
    this.effectiveReason = "default";
    this.latestSyncState = "applied";

    // Desired split speakers already have raw tracks subscribed from direct mode
    // and the server just acknowledged split:true at applied_revision >= targetRev.
    this.speakerStates.clear();
    for (const id of this.activeDesiredSplitIdentities()) {
      this.speakerStates.set(id, {
        phase: "split",
        pendingSplitTargetRevision: null,
        pendingFoldTargetRevision: null,
        ackTimeoutHandle: null,
        scopedError: null,
      });
    }

    this.recomputeAndEmit();
  }

  private handleModeSwitchToMixedTimeout(): void {
    if (this.roomTransition !== "switching_to_mixed") return;
    this.cancelModeSwitchTimeout();
    this.cancelAckPoll();
    this.roomTransition = "idle";
    this.pendingModeSwitchTargetRevision = null;
    this.isMixTrackSubscribed = false;
    this.effectiveMode = "direct";
    this.effectiveReason = this.isE2EEChannel
      ? "e2ee"
      : this.isMixerHealthy
        ? "client_override"
        : "mixer_unavailable";
    // Stay cleanly in direct mode with zero audio drop (raw tracks stayed subscribed).
    this.recomputeAndEmit();

    if (!this.isE2EEChannel && this.serverSupportsAudioMix && this.isMixerHealthy) {
      const speakers = this.buildSpeakerPayloadMap(this.allDesiredSplitIdentities());
      this.sendPreferencesPut({
        mode: "direct",
        speakers,
        scopedSplitIdentities: new Set<string>(),
        scopedFoldIdentities: new Set<string>(),
        isModeSwitch: null,
      });
    }
  }

  // --- Per-Speaker Volume, Mute, Manual Split, and Local FX ---

  setSpeakerVolume(identity: string, gain: number): void {
    const trimmed = identity.trim();
    if (!this.isValidHumanSpeaker(trimmed)) return;
    const prev = this.speakerPreferences.get(trimmed) ?? { gain: 1.0, muted: false };
    this.storeLocalSpeakerPreference(trimmed, {
      gain: clampAudioMixVolume(gain),
      muted: prev.muted,
    });
    if (
      this.activeChannelId !== null &&
      (this.effectiveMode === "mixed" || this.roomTransition === "switching_to_mixed")
    ) {
      this.pendingResetAllToDefaults = false;
      this.scheduleVolumeSyncDebounce();
    }
  }

  setSpeakerMuted(identity: string, muted: boolean): void {
    const trimmed = identity.trim();
    if (!this.isValidHumanSpeaker(trimmed)) return;
    const prev = this.speakerPreferences.get(trimmed) ?? { gain: 1.0, muted: false };
    this.storeLocalSpeakerPreference(trimmed, {
      gain: prev.gain,
      muted: Boolean(muted),
    });
    if (
      this.activeChannelId !== null &&
      (this.effectiveMode === "mixed" || this.roomTransition === "switching_to_mixed")
    ) {
      this.pendingResetAllToDefaults = false;
      this.scheduleVolumeSyncDebounce();
    }
  }

  resetSpeakerAudio(identity: string): void {
    const trimmed = identity.trim();
    if (!this.isValidHumanSpeaker(trimmed)) return;
    this.storeLocalSpeakerPreference(trimmed, { gain: 1.0, muted: false });
    if (
      this.activeChannelId !== null &&
      (this.effectiveMode === "mixed" || this.roomTransition === "switching_to_mixed")
    ) {
      const splitSet =
        this.roomTransition === "switching_to_mixed"
          ? this.allDesiredSplitIdentities()
          : this.currentSplitRequestSet();
      const remaining = this.buildSpeakerPayloadMap(splitSet);
      this.pendingResetAllToDefaults =
        Object.keys(remaining).length === 0 &&
        this.effectiveMode === "mixed" &&
        this.roomTransition === "idle";
      this.scheduleVolumeSyncDebounce();
    }
  }

  setManualSplit(identity: string, split: boolean): void {
    const trimmed = identity.trim();
    if (!this.isValidHumanSpeaker(trimmed)) return;
    if (split) {
      this.manualSplitIdentities.add(trimmed);
    } else {
      this.manualSplitIdentities.delete(trimmed);
    }

    if (this.activeChannelId === null) {
      this.recomputeAndEmit();
      return;
    }

    if (this.effectiveMode === "mixed") {
      this.reconcileSpeakerSplits(new Set([trimmed]));
    } else if (this.roomTransition === "switching_to_mixed") {
      const speakers = this.buildSpeakerPayloadMap(this.allDesiredSplitIdentities());
      this.sendPreferencesPut({
        mode: "mixed",
        speakers,
        scopedSplitIdentities: new Set<string>(),
        scopedFoldIdentities: new Set<string>(),
        isModeSwitch: "mixed",
      });
    } else {
      this.recomputeAndEmit();
    }
  }

  setEnabledPluginIdentities(identities: Iterable<string>): void {
    const next = this.sanitizeIdentities(identities);
    if (areStringSetsEqual(next, this.enabledPluginIdentities)) return;

    const added = new Set<string>();
    const removed = new Set<string>();
    for (const id of next) {
      if (!this.enabledPluginIdentities.has(id)) added.add(id);
    }
    for (const id of this.enabledPluginIdentities) {
      if (!next.has(id)) removed.add(id);
    }
    this.enabledPluginIdentities = next;

    if (this.activeChannelId === null) {
      this.recomputeAndEmit();
      return;
    }

    if (this.effectiveMode === "mixed") {
      for (const id of added) {
        if (!this.manualSplitIdentities.has(id)) {
          this.onAutoSplitForPlugins?.(id);
        }
      }
      const affected = new Set<string>([...added, ...removed]);
      this.reconcileSpeakerSplits(affected);
    } else if (this.roomTransition === "switching_to_mixed") {
      const speakers = this.buildSpeakerPayloadMap(this.allDesiredSplitIdentities());
      this.sendPreferencesPut({
        mode: "mixed",
        speakers,
        scopedSplitIdentities: new Set<string>(),
        scopedFoldIdentities: new Set<string>(),
        isModeSwitch: "mixed",
      });
    } else {
      this.recomputeAndEmit();
    }
  }

  resetServerPreferences(): void {
    if (this.activeChannelId === null || !this.serverSync) return;
    this.cancelVolumeDebounce();
    this.pendingResetAllToDefaults = false;
    this.dispatchDeletePreferences();
  }

  // --- Transport Events & Fallbacks ---

  handleTransportEvent(event: AudioMixTransportEvent): void {
    switch (event.type) {
      case "mix_track_subscribed": {
        if (this.activeChannelId === null) return;
        if (this.mixTrackName.length === 0 || event.trackName !== this.mixTrackName) return;
        this.isMixTrackSubscribed = true;
        this.cancelMixTrackMissingGrace();
        if (this.roomTransition === "switching_to_mixed") {
          this.tryCompleteModeSwitchToMixed();
        } else {
          this.recomputeAndEmit();
        }
        return;
      }

      case "mix_track_unsubscribed": {
        if (this.activeChannelId === null) return;
        if (this.mixTrackName.length === 0 || event.trackName !== this.mixTrackName) return;
        this.isMixTrackSubscribed = false;
        if (this.effectiveMode === "mixed" && this.roomTransition === "idle") {
          this.armMixTrackMissingGrace();
        }
        return;
      }

      case "mixer_participant_connected": {
        if (this.activeChannelId === null) return;
        if (event.identity !== this.mixerIdentity) return;
        if (!this.isE2EEChannel && this.serverSupportsAudioMix) {
          this.isMixerHealthy = true;
          if (this.effectiveMode === "direct" && this.effectiveReason === "mixer_unavailable") {
            this.effectiveReason = "client_override";
            this.latestSyncState = "applied";
          }
          this.recomputeAndEmit();
        }
        return;
      }

      case "mixer_participant_left": {
        if (this.activeChannelId === null) return;
        if (event.identity !== this.mixerIdentity) return;
        this.isMixTrackSubscribed = false;
        if (this.effectiveMode === "mixed" || this.roomTransition === "switching_to_mixed") {
          this.fallbackRoomToDirect("mixer_unavailable", true);
        } else {
          this.isMixerHealthy = false;
          if (!this.isE2EEChannel) {
            this.effectiveReason = "mixer_unavailable";
            this.latestSyncState = "unavailable";
          }
          this.recomputeAndEmit();
        }
        return;
      }

      case "remote_participant_joined":
        this.handleRemoteParticipantJoined(event.identity);
        return;

      case "remote_participant_left":
        this.handleRemoteParticipantLeft(event.identity);
        return;

      case "raw_track_subscribed": {
        if (!this.isValidHumanSpeaker(event.identity)) return;
        const state = this.speakerStates.get(event.identity);
        if (state && state.phase === "raw_subscribing") {
          state.phase = "split";
          this.recomputeAndEmit();
        }
        return;
      }

      case "raw_track_unsubscribed":
        return;

      case "room_disconnected":
        this.handleRoomDisconnected();
        return;
    }
  }

  handleE2EEActivated(): void {
    this.isE2EEChannel = true;
    this.fallbackRoomToDirect("e2ee", true);
  }

  dispose(): void {
    this.disposed = true;
    this.cancelAllTimers();
    this.sessionGeneration += 1;
  }

  // --- Anti-Double-Audio Split & Re-Fold State Machine ---

  private reconcileSpeakerSplits(identities: ReadonlySet<string>): void {
    const newSplitRequests = new Set<string>();
    const foldStarts: string[] = [];
    const cancelledPendingSplits = new Set<string>();

    for (const identity of identities) {
      if (!this.isValidHumanSpeaker(identity)) continue;
      const wantsSplit = this.desiredSplit(identity);
      const state = this.speakerStates.get(identity) ?? {
        phase: "mixed" as SpeakerMixPhase,
        pendingSplitTargetRevision: null,
        pendingFoldTargetRevision: null,
        ackTimeoutHandle: null,
        scopedError: null,
      };

      if (wantsSplit) {
        if (state.phase === "mixed" || state.phase === "fold_syncing") {
          state.phase = "split_requested";
          state.pendingFoldTargetRevision = null;
          state.scopedError = null;
          this.speakerStates.set(identity, state);
          newSplitRequests.add(identity);
        }
        // If `fold_requested`: pivots to `split_requested` once in-flight unsubscribe resolves.
      } else {
        if (state.phase === "split_requested") {
          // Raw track was NEVER subscribed -> cancel cleanly without touching transport!
          if (state.ackTimeoutHandle !== null) {
            this.scheduler.clearTimeout(state.ackTimeoutHandle);
            state.ackTimeoutHandle = null;
          }
          state.pendingSplitTargetRevision = null;
          state.phase = "mixed";
          state.scopedError = null;
          this.speakerStates.set(identity, state);
          cancelledPendingSplits.add(identity);
        } else if (state.phase === "raw_subscribing" || state.phase === "split") {
          // Anti-double-audio: MUST mute local playout & unsubscribe raw track FIRST!
          if (state.ackTimeoutHandle !== null) {
            this.scheduler.clearTimeout(state.ackTimeoutHandle);
            state.ackTimeoutHandle = null;
          }
          state.pendingSplitTargetRevision = null;
          state.phase = "fold_requested";
          state.scopedError = null;
          this.speakerStates.set(identity, state);
          foldStarts.push(identity);
        }
      }
    }

    this.recomputeAndEmit();

    for (const identity of foldStarts.sort()) {
      const expectedGen = this.sessionGeneration;
      if (this.transportDriver) {
        void Promise.resolve(this.transportDriver.prepareLocalFoldUnsubscribe(identity))
          .catch(() => undefined)
          .finally(() => {
            if (this.disposed || this.sessionGeneration !== expectedGen) return;
            this.confirmRawTrackUnsubscribedForFold(identity);
          });
      } else {
        this.confirmRawTrackUnsubscribedForFold(identity);
      }
    }

    if (newSplitRequests.size > 0 || cancelledPendingSplits.size > 0) {
      this.cancelVolumeDebounce();
      this.pendingResetAllToDefaults = false;
      for (const id of newSplitRequests) {
        this.armSpeakerAckTimeout(id);
      }
      const speakers = this.buildSpeakerPayloadMap(this.currentSplitRequestSet());
      this.sendPreferencesPut({
        mode: undefined,
        speakers,
        scopedSplitIdentities: newSplitRequests,
        scopedFoldIdentities: new Set<string>(),
        isModeSwitch: null,
      });
    }
  }

  private confirmRawTrackUnsubscribedForFold(identity: string): void {
    if (
      !this.isValidHumanSpeaker(identity) ||
      this.activeChannelId === null ||
      this.effectiveMode !== "mixed"
    ) {
      return;
    }
    const state = this.speakerStates.get(identity);
    if (!state || state.phase !== "fold_requested") return;

    // If user re-requested split while unsubscribe was in flight, pivot cleanly back to split.
    if (this.desiredSplit(identity)) {
      state.phase = "split_requested";
      state.scopedError = null;
      this.armSpeakerAckTimeout(identity);
      this.recomputeAndEmit();
      const speakers = this.buildSpeakerPayloadMap(this.currentSplitRequestSet());
      this.sendPreferencesPut({
        mode: undefined,
        speakers,
        scopedSplitIdentities: new Set([identity]),
        scopedFoldIdentities: new Set<string>(),
        isModeSwitch: null,
      });
      return;
    }

    // Raw track is now muted & unsubscribed -> dispatch PUT { split: false }.
    state.phase = "fold_syncing";
    state.scopedError = null;
    this.recomputeAndEmit();

    this.cancelVolumeDebounce();
    this.pendingResetAllToDefaults = false;
    const speakers = this.buildSpeakerPayloadMap(this.currentSplitRequestSet());
    this.sendPreferencesPut({
      mode: undefined,
      speakers,
      scopedSplitIdentities: new Set<string>(),
      scopedFoldIdentities: new Set([identity]),
      isModeSwitch: null,
    });
  }

  // --- Debounced Volume/Mute Sync & ACK Polling ---

  private scheduleVolumeSyncDebounce(): void {
    this.cancelVolumeDebounce();
    const expectedGen = this.sessionGeneration;
    this.volumeDebounceHandle = this.scheduler.setTimeout(() => {
      if (this.disposed || this.sessionGeneration !== expectedGen) return;
      this.volumeDebounceHandle = null;
      this.flushDebouncedVolumeSync();
    }, this.volumeDebounceMs);
  }

  private flushDebouncedVolumeSync(): void {
    if (
      this.activeChannelId === null ||
      (this.effectiveMode !== "mixed" && this.roomTransition !== "switching_to_mixed")
    ) {
      return;
    }
    if (this.pendingResetAllToDefaults) {
      this.pendingResetAllToDefaults = false;
      this.dispatchDeletePreferences();
      return;
    }
    const splitSet =
      this.roomTransition === "switching_to_mixed"
        ? this.allDesiredSplitIdentities()
        : this.currentSplitRequestSet();
    const speakers = this.buildSpeakerPayloadMap(splitSet);
    this.sendPreferencesPut({
      mode: this.roomTransition === "switching_to_mixed" ? "mixed" : undefined,
      speakers,
      scopedSplitIdentities: new Set<string>(),
      scopedFoldIdentities: new Set<string>(),
      isModeSwitch: this.roomTransition === "switching_to_mixed" ? "mixed" : null,
    });
  }

  private dispatchDeletePreferences(): void {
    if (this.activeChannelId === null || !this.serverSync) return;
    const channelId = this.activeChannelId;
    const expectedGen = this.sessionGeneration;
    this.syncedServerSpeakerKeys.clear();

    void this.serverSync
      .deletePreferences(channelId)
      .then((response) => {
        if (this.disposed || this.sessionGeneration !== expectedGen) return;
        if (!response) {
          this.fallbackRoomToDirect("mixer_unavailable", true);
          return;
        }
        this.applyServerRevisionMetadata(response);
        this.recomputeAndEmit();
      })
      .catch((err) => {
        if (this.disposed || this.sessionGeneration !== expectedGen) return;
        if (isAudioMixEndpointUnavailableError(err)) {
          this.fallbackRoomToDirect("mixer_unavailable", true);
        }
      });
  }

  private sendPreferencesPut(params: {
    mode: DownlinkAudioMode | undefined;
    speakers: Record<string, SpeakerMixPreferenceUpdate>;
    scopedSplitIdentities: Set<string>;
    scopedFoldIdentities: Set<string>;
    isModeSwitch: DownlinkAudioMode | null;
  }): void {
    if (this.activeChannelId === null || !this.serverSync) return;
    const channelId = this.activeChannelId;
    const expectedGen = this.sessionGeneration;
    const update: UpdateAudioMixPreferencesRequest = {
      speakers: params.speakers,
    };
    if (params.mode !== undefined) {
      update.mode = params.mode;
    }
    this.syncedServerSpeakerKeys = new Set(Object.keys(params.speakers));

    void this.serverSync
      .putPreferences(channelId, update)
      .then((response) => {
        if (this.disposed || this.sessionGeneration !== expectedGen) return;
        if (!response) {
          this.fallbackRoomToDirect("mixer_unavailable", true);
          return;
        }
        this.handleServerPutSuccess(
          response,
          params.scopedSplitIdentities,
          params.scopedFoldIdentities,
          params.isModeSwitch,
        );
      })
      .catch((err) => {
        if (this.disposed || this.sessionGeneration !== expectedGen) return;
        this.handleServerPutFailure(
          err,
          params.scopedSplitIdentities,
          params.scopedFoldIdentities,
          params.isModeSwitch,
        );
      });
  }

  private handleServerPutSuccess(
    response: AudioMixPreferences,
    scopedSplitIdentities: ReadonlySet<string>,
    scopedFoldIdentities: ReadonlySet<string>,
    isModeSwitch: DownlinkAudioMode | null,
  ): void {
    this.applyServerRevisionMetadata(response);

    if (response.reason === "e2ee") {
      this.isE2EEChannel = true;
      this.fallbackRoomToDirect("e2ee", true);
      return;
    }
    if (response.reason === "mixer_unavailable" || response.sync_state === "unavailable") {
      if (isModeSwitch === "mixed" || this.effectiveMode === "mixed") {
        this.fallbackRoomToDirect("mixer_unavailable", true);
        return;
      }
    }

    if (isModeSwitch === "mixed" && this.roomTransition === "switching_to_mixed") {
      const targetRev = Math.max(this.pendingModeSwitchTargetRevision ?? 0, response.revision);
      this.pendingModeSwitchTargetRevision = targetRev;
      if (this.latestAppliedRevision >= targetRev) {
        this.tryCompleteModeSwitchToMixed();
      } else {
        this.scheduleAckPollIfNeeded();
      }
      this.recomputeAndEmit();
      return;
    }

    if (isModeSwitch === "direct") {
      this.recomputeAndEmit();
      return;
    }

    for (const id of scopedSplitIdentities) {
      const state = this.speakerStates.get(id);
      if (state && state.phase === "split_requested") {
        state.pendingSplitTargetRevision = Math.max(
          state.pendingSplitTargetRevision ?? 0,
          response.revision,
        );
      }
    }
    for (const id of scopedFoldIdentities) {
      const state = this.speakerStates.get(id);
      if (state && state.phase === "fold_syncing") {
        state.pendingFoldTargetRevision = Math.max(
          state.pendingFoldTargetRevision ?? 0,
          response.revision,
        );
      }
    }

    this.processAckProgress();
    this.scheduleAckPollIfNeeded();
    this.recomputeAndEmit();
  }

  private handleServerPutFailure(
    err: unknown,
    scopedSplitIdentities: ReadonlySet<string>,
    scopedFoldIdentities: ReadonlySet<string>,
    isModeSwitch: DownlinkAudioMode | null,
  ): void {
    if (isAudioMixEndpointUnavailableError(err)) {
      this.fallbackRoomToDirect("mixer_unavailable", true);
      return;
    }
    if (isAudioMixE2EEForbiddenError(err)) {
      this.isE2EEChannel = true;
      this.fallbackRoomToDirect("e2ee", true);
      return;
    }

    if (isModeSwitch === "mixed" && this.roomTransition === "switching_to_mixed") {
      this.cancelModeSwitchTimeout();
      this.cancelAckPoll();
      this.roomTransition = "idle";
      this.pendingModeSwitchTargetRevision = null;
      this.isMixTrackSubscribed = false;
      this.effectiveMode = "direct";
      this.effectiveReason = this.isE2EEChannel
        ? "e2ee"
        : this.isMixerHealthy
          ? "client_override"
          : "mixer_unavailable";
      this.recomputeAndEmit();
      return;
    }

    // Strictly isolate single-speaker split API failures to that speaker ONLY.
    // Raw track stays unsubscribed (zero double audio) and room stays in Mixed mode.
    if (scopedSplitIdentities.size > 0) {
      const message = "Could not split track from server mix.";
      for (const id of scopedSplitIdentities) {
        const state = this.speakerStates.get(id);
        if (state && state.phase === "split_requested") {
          if (state.ackTimeoutHandle !== null) {
            this.scheduler.clearTimeout(state.ackTimeoutHandle);
            state.ackTimeoutHandle = null;
          }
          state.pendingSplitTargetRevision = null;
          state.phase = "mixed";
          state.scopedError = message;
          this.onScopedSpeakerFailure?.(id, message);
        }
      }
      this.recomputeAndEmit();
      return;
    }

    // Fold PUT failure: raw track is already unsubscribed (zero double audio).
    if (scopedFoldIdentities.size > 0) {
      for (const id of scopedFoldIdentities) {
        const state = this.speakerStates.get(id);
        if (state && state.phase === "fold_syncing") {
          state.pendingFoldTargetRevision = null;
          state.phase = "mixed";
        }
      }
      this.recomputeAndEmit();
    }
  }

  private applyServerRevisionMetadata(response: AudioMixPreferences): void {
    if (response.revision >= this.latestKnownRevision) {
      this.latestKnownRevision = response.revision;
      this.latestSyncState = response.sync_state;
    }
    if (response.applied_revision > this.latestAppliedRevision) {
      this.latestAppliedRevision = response.applied_revision;
    }
  }

  private processAckProgress(): void {
    let changed = false;
    for (const state of this.speakerStates.values()) {
      if (
        state.phase === "split_requested" &&
        state.pendingSplitTargetRevision !== null &&
        this.latestAppliedRevision >= state.pendingSplitTargetRevision
      ) {
        if (state.ackTimeoutHandle !== null) {
          this.scheduler.clearTimeout(state.ackTimeoutHandle);
          state.ackTimeoutHandle = null;
        }
        state.pendingSplitTargetRevision = null;
        state.scopedError = null;
        // Mixer confirmed speaker excluded from server mix -> safe to subscribe raw track!
        state.phase = "raw_subscribing";
        changed = true;
      } else if (
        state.phase === "fold_syncing" &&
        state.pendingFoldTargetRevision !== null &&
        this.latestAppliedRevision >= state.pendingFoldTargetRevision
      ) {
        state.pendingFoldTargetRevision = null;
        state.scopedError = null;
        state.phase = "mixed";
        changed = true;
      }
    }

    if (this.roomTransition === "switching_to_mixed") {
      this.tryCompleteModeSwitchToMixed();
    } else if (changed) {
      this.recomputeAndEmit();
    }
  }

  private hasPendingAckTargets(): boolean {
    if (
      this.roomTransition === "switching_to_mixed" &&
      this.pendingModeSwitchTargetRevision !== null &&
      this.latestAppliedRevision < this.pendingModeSwitchTargetRevision
    ) {
      return true;
    }
    for (const state of this.speakerStates.values()) {
      if (
        state.phase === "split_requested" &&
        state.pendingSplitTargetRevision !== null &&
        this.latestAppliedRevision < state.pendingSplitTargetRevision
      ) {
        return true;
      }
      if (
        state.phase === "fold_syncing" &&
        state.pendingFoldTargetRevision !== null &&
        this.latestAppliedRevision < state.pendingFoldTargetRevision
      ) {
        return true;
      }
    }
    return false;
  }

  private scheduleAckPollIfNeeded(): void {
    if (!this.hasPendingAckTargets()) {
      this.cancelAckPoll();
      return;
    }
    if (this.ackPollHandle !== null || this.isAckPollInFlight) return;
    const expectedGen = this.sessionGeneration;
    this.ackPollHandle = this.scheduler.setTimeout(() => {
      if (this.disposed || this.sessionGeneration !== expectedGen) return;
      this.ackPollHandle = null;
      this.performAckPoll();
    }, this.ackPollIntervalMs);
  }

  private performAckPoll(): void {
    if (this.activeChannelId === null || !this.serverSync || !this.hasPendingAckTargets()) return;
    const channelId = this.activeChannelId;
    const expectedGen = this.sessionGeneration;
    this.isAckPollInFlight = true;

    void this.serverSync
      .getPreferences(channelId)
      .then((response) => {
        if (this.disposed || this.sessionGeneration !== expectedGen) return;
        if (!response) {
          this.fallbackRoomToDirect("mixer_unavailable", true);
          return;
        }
        this.applyServerRevisionMetadata(response);
        if (response.reason === "e2ee") {
          this.isE2EEChannel = true;
          this.fallbackRoomToDirect("e2ee", true);
          return;
        }
        if (response.reason === "mixer_unavailable") {
          this.fallbackRoomToDirect("mixer_unavailable", true);
          return;
        }
        this.processAckProgress();
        this.recomputeAndEmit();
      })
      .catch((err) => {
        if (this.disposed || this.sessionGeneration !== expectedGen) return;
        if (isAudioMixEndpointUnavailableError(err)) {
          this.fallbackRoomToDirect("mixer_unavailable", true);
        }
        // Transient poll errors keep retrying until bounded timeout resolves cleanly.
      })
      .finally(() => {
        if (this.disposed || this.sessionGeneration !== expectedGen) return;
        this.isAckPollInFlight = false;
        this.scheduleAckPollIfNeeded();
      });
  }

  private armSpeakerAckTimeout(identity: string): void {
    const state = this.speakerStates.get(identity);
    if (!state) return;
    if (state.ackTimeoutHandle !== null) {
      this.scheduler.clearTimeout(state.ackTimeoutHandle);
    }
    const expectedGen = this.sessionGeneration;
    state.ackTimeoutHandle = this.scheduler.setTimeout(() => {
      if (this.disposed || this.sessionGeneration !== expectedGen) return;
      this.handleSpeakerSplitAckTimeout(identity);
    }, this.speakerAckTimeoutMs);
  }

  /**
   * Strictly scoped single-speaker ACK timeout: reverts ONLY `identity` back to `mixed`,
   * keeps raw track unsubscribed (zero double audio), preserves room-wide Mixed mode and
   * all other speakers, and reconciles `split: false` for `identity` on the server.
   */
  private handleSpeakerSplitAckTimeout(identity: string): void {
    if (this.activeChannelId === null || this.effectiveMode !== "mixed") return;
    const state = this.speakerStates.get(identity);
    if (!state || state.phase !== "split_requested") return;

    state.ackTimeoutHandle = null;
    state.pendingSplitTargetRevision = null;
    state.phase = "mixed";
    const message = "Timed out waiting for server mix acknowledgement.";
    state.scopedError = message;
    this.onScopedSpeakerFailure?.(identity, message);
    this.recomputeAndEmit();

    const speakers = this.buildSpeakerPayloadMap(this.currentSplitRequestSet());
    this.sendPreferencesPut({
      mode: undefined,
      speakers,
      scopedSplitIdentities: new Set<string>(),
      scopedFoldIdentities: new Set<string>(),
      isModeSwitch: null,
    });
  }

  private armMixTrackMissingGrace(): void {
    this.cancelMixTrackMissingGrace();
    const expectedGen = this.sessionGeneration;
    this.mixTrackMissingGraceHandle = this.scheduler.setTimeout(() => {
      if (this.disposed || this.sessionGeneration !== expectedGen) return;
      this.mixTrackMissingGraceHandle = null;
      if (this.effectiveMode === "mixed" && !this.isMixTrackSubscribed) {
        this.fallbackRoomToDirect("mixer_unavailable", true);
      }
    }, this.mixTrackMissingGraceMs);
  }

  private fallbackRoomToDirect(
    reason: AudioMixFallbackReason,
    markMixerUnhealthy: boolean,
  ): void {
    this.cancelAllTimers();
    this.roomTransition = "idle";
    this.pendingModeSwitchTargetRevision = null;
    this.isMixTrackSubscribed = false;
    this.pendingResetAllToDefaults = false;
    if (markMixerUnhealthy) {
      this.isMixerHealthy = false;
    }
    this.effectiveMode = "direct";
    this.effectiveReason = this.isE2EEChannel ? "e2ee" : reason;
    this.latestSyncState =
      this.effectiveReason === "e2ee" || this.effectiveReason === "mixer_unavailable"
        ? "unavailable"
        : "applied";
    this.speakerStates.clear();
    this.recomputeAndEmit();
  }

  // --- Payload & Snapshot Computation ---

  private storeLocalSpeakerPreference(
    identity: string,
    pref: CoordinatorSpeakerPreference,
  ): void {
    if (isDefaultSpeakerAudio(pref)) {
      this.speakerPreferences.delete(identity);
    } else {
      this.speakerPreferences.set(identity, {
        gain: clampAudioMixVolume(pref.gain),
        muted: Boolean(pref.muted),
      });
    }
  }

  private hydrationSplitCandidates(): Set<string> {
    const result = new Set<string>(this.enabledPluginIdentities);
    for (const id of this.knownRemoteIdentities) {
      if (this.manualSplitIdentities.has(id)) {
        result.add(id);
      }
    }
    return result;
  }

  private activeDesiredSplitIdentities(): Set<string> {
    const result = new Set<string>(this.enabledPluginIdentities);
    for (const id of this.manualSplitIdentities) {
      if (this.knownRemoteIdentities.size === 0 || this.knownRemoteIdentities.has(id)) {
        result.add(id);
      }
    }
    return result;
  }

  private allDesiredSplitIdentities(): Set<string> {
    return new Set<string>([...this.manualSplitIdentities, ...this.enabledPluginIdentities]);
  }

  private currentSplitRequestSet(): Set<string> {
    const result = new Set<string>();
    for (const [id, state] of this.speakerStates.entries()) {
      if (
        state.phase === "split_requested" ||
        state.phase === "raw_subscribing" ||
        state.phase === "split" ||
        state.phase === "fold_requested"
      ) {
        result.add(id);
      }
    }
    return result;
  }

  private buildSpeakerPayloadMap(
    desiredSplitIdentities: ReadonlySet<string>,
  ): Record<string, SpeakerMixPreferenceUpdate> {
    const keys = new Set<string>([...this.speakerPreferences.keys(), ...desiredSplitIdentities]);
    const candidates: Array<{
      key: string;
      priority: number;
      entry: SpeakerMixPreferenceUpdate;
    }> = [];
    for (const key of keys) {
      if (!this.isValidHumanSpeaker(key)) continue;
      const pref = this.speakerPreferences.get(key) ?? { gain: 1.0, muted: false };
      const split = desiredSplitIdentities.has(key);
      const volume = clampAudioMixVolume(pref.gain);
      const muted = Boolean(pref.muted);
      if (!muted && !split && Math.abs(volume - 1.0) < 1e-6) continue;
      const inRoom = this.knownRemoteIdentities.has(key);
      // Prioritize active-room split speakers, then other split speakers, then active-room
      // customized speakers, then remaining persisted speakers, capping strictly at 128.
      const priority = split && inRoom ? 0 : split ? 1 : inRoom ? 2 : 3;
      candidates.push({ key, priority, entry: { volume, muted, split } });
    }
    candidates.sort((a, b) =>
      a.priority !== b.priority ? a.priority - b.priority : a.key.localeCompare(b.key),
    );
    const out: Record<string, SpeakerMixPreferenceUpdate> = {};
    const limit = Math.min(candidates.length, AUDIO_MIX_MAX_SPEAKERS);
    for (let i = 0; i < limit; i += 1) {
      out[candidates[i].key] = candidates[i].entry;
    }
    return out;
  }

  private recomputeAndEmit(forceRoutingEmit = false): void {
    const subscribedRaw = new Set<string>();
    const locallyRouted = new Set<string>();
    const locallyMutedForFold = new Set<string>();
    const pendingSplits = new Set<string>();
    const failedSplits: Record<string, string> = {};

    if (this.effectiveMode === "mixed") {
      for (const [id, state] of this.speakerStates.entries()) {
        if (state.phase === "raw_subscribing" || state.phase === "split") {
          subscribedRaw.add(id);
          locallyRouted.add(id);
        } else if (state.phase === "fold_requested") {
          locallyRouted.add(id);
          locallyMutedForFold.add(id);
          pendingSplits.add(id);
        } else if (state.phase === "split_requested" || state.phase === "fold_syncing") {
          pendingSplits.add(id);
        }
        if (state.scopedError) {
          failedSplits[id] = state.scopedError;
        }
      }
    } else {
      for (const id of this.knownRemoteIdentities) {
        locallyRouted.add(id);
      }
    }

    const isMixedEffective = this.effectiveMode === "mixed";
    const splitIdentitiesSorted = Array.from(subscribedRaw).sort();
    const pendingSplitSorted = Array.from(pendingSplits).sort();

    const nextState: DownlinkAudioMixState = {
      preferredMode: this.userPreferredMode,
      effectiveMode: this.effectiveMode,
      reason: this.effectiveReason,
      mixerIdentity: this.mixerIdentity,
      mixTrackName: this.mixTrackName,
      sampleRateHz: this.sampleRateHz,
      channels: this.channels,
      mixedTrackCount: isMixedEffective ? 1 : 0,
      splitCount: isMixedEffective ? splitIdentitiesSorted.length : 0,
      directTrackCount: isMixedEffective ? 0 : this.knownRemoteIdentities.size,
      splitIdentities: splitIdentitiesSorted,
      pendingSplitIdentities: pendingSplitSorted,
      failedSplitIdentities: failedSplits,
      isModeSwitchInFlight: this.roomTransition !== "idle",
      syncState: this.latestSyncState,
      revision: this.latestKnownRevision,
      appliedRevision: this.latestAppliedRevision,
      isMixerHealthy: this.isMixerHealthy,
      serverSupportsAudioMix: this.serverSupportsAudioMix,
      isE2EEChannel: this.isE2EEChannel,
    };

    const nextRouting: DownlinkAudioRoutingDirective = {
      mode: this.effectiveMode,
      reason: this.effectiveReason,
      mixerIdentity: this.mixerIdentity,
      mixTrackName: this.mixTrackName,
      subscribedRawIdentities: subscribedRaw,
      locallyRoutedIdentities: locallyRouted,
      locallyMutedForFoldIdentities: locallyMutedForFold,
      subscribeMixTrack: isMixedEffective || this.roomTransition === "switching_to_mixed",
      muteMixTrackPlayout: this.roomTransition === "switching_to_mixed",
    };

    const stateChanged = !areStatesEqual(this.currentState, nextState);
    const routingChanged = forceRoutingEmit || !areDirectivesEqual(this.currentRouting, nextRouting);
    this.currentState = nextState;
    this.currentRouting = nextRouting;

    if (routingChanged) {
      void Promise.resolve(this.transportDriver?.applyDownlinkAudioRouting(nextRouting)).catch(
        () => undefined,
      );
      this.onRoutingChange?.(nextRouting);
    }
    if (stateChanged) {
      this.onStateChange?.(this.getState());
    }
  }

  private isValidHumanSpeaker(identity: string): boolean {
    if (!isValidAudioMixSpeakerKey(identity, this.mixerIdentity)) return false;
    if (this.selfIdentity.length > 0 && identity === this.selfIdentity) return false;
    return true;
  }

  private sanitizeIdentities(raw: Iterable<string>): Set<string> {
    const out = new Set<string>();
    for (const item of raw) {
      const trimmed = typeof item === "string" ? item.trim() : "";
      if (this.isValidHumanSpeaker(trimmed)) {
        out.add(trimmed);
      }
    }
    return out;
  }

  private sanitizeSpeakerPreferences(
    raw: Readonly<Record<string, CoordinatorSpeakerPreference>>,
  ): Map<string, CoordinatorSpeakerPreference> {
    const out = new Map<string, CoordinatorSpeakerPreference>();
    for (const [id, pref] of Object.entries(raw)) {
      const trimmed = id.trim();
      if (!this.isValidHumanSpeaker(trimmed) || isDefaultSpeakerAudio(pref)) continue;
      out.set(trimmed, {
        gain: clampAudioMixVolume(pref.gain),
        muted: Boolean(pref.muted),
      });
    }
    return out;
  }

  private cancelVolumeDebounce(): void {
    if (this.volumeDebounceHandle !== null) {
      this.scheduler.clearTimeout(this.volumeDebounceHandle);
      this.volumeDebounceHandle = null;
    }
  }

  private cancelAckPoll(): void {
    if (this.ackPollHandle !== null) {
      this.scheduler.clearTimeout(this.ackPollHandle);
      this.ackPollHandle = null;
    }
  }

  private cancelModeSwitchTimeout(): void {
    if (this.modeSwitchTimeoutHandle !== null) {
      this.scheduler.clearTimeout(this.modeSwitchTimeoutHandle);
      this.modeSwitchTimeoutHandle = null;
    }
  }

  private cancelMixTrackMissingGrace(): void {
    if (this.mixTrackMissingGraceHandle !== null) {
      this.scheduler.clearTimeout(this.mixTrackMissingGraceHandle);
      this.mixTrackMissingGraceHandle = null;
    }
  }

  private cancelAllSpeakerAckTimeouts(): void {
    for (const state of this.speakerStates.values()) {
      if (state.ackTimeoutHandle !== null) {
        this.scheduler.clearTimeout(state.ackTimeoutHandle);
        state.ackTimeoutHandle = null;
      }
    }
  }

  private cancelAllTimers(): void {
    this.cancelVolumeDebounce();
    this.cancelAckPoll();
    this.cancelModeSwitchTimeout();
    this.cancelMixTrackMissingGrace();
    this.cancelAllSpeakerAckTimeouts();
  }
}
