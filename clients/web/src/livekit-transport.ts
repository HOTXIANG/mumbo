/**
 * Mumbo Web LiveKit JS SDK transport adapter (`livekit-client`).
 *
 * Uses structural interfaces and an injectable SDK/Room factory so that:
 * - Browser builds can bind directly to `livekit-client` (`Room`,
 *   `ExternalE2EEKeyProvider`, `new Worker(new URL('livekit-client/e2ee-worker', import.meta.url))`)
 *   without polluting `src/mcp.ts` or `src/session.ts` with third-party imports;
 * - Node 22+/24+ offline unit tests can exercise lifecycle, E2EE parameter
 *   validation, WebAudio `.disconnect()` cleanup, `DUPLICATE_IDENTITY`,
 *   per-track `RTCStats` QoS aggregation, and Text/Byte Streams with zero
 *   `node_modules`.
 *
 * Compatible with TypeScript `strict: true` + `verbatimModuleSyntax: true`
 * and Node 22+/24+ native type stripping.
 */

import {
  MUMBO_REALTIME_TOPICS,
  MUMBO_STREAM_LIMITS,
  extractMediaOrigin,
  isValidMumboTopic,
  redactMediaErrorMessage,
} from "./index.ts";
import type {
  E2EEMode,
  LiveStreamTokenRole,
  MumboTextMessagePayload,
  ScreenSharePreset,
} from "./index.ts";
import { MicrophoneUplink } from "./microphone-uplink.ts";
import type { MicrophoneSender } from "./microphone-uplink.ts";
import type {
  MediaConnectionQuality,
  MediaICEState,
  MediaQoSSnapshot,
  MediaTransportType,
} from "./mcp.ts";
import type {
  WebTransmitMode,
  WebVoiceJoinParams,
  WebVoiceSessionSnapshot,
  WebVoiceTransport,
} from "./session.ts";

export interface LiveKitAudioPublishDefaults {
  dtx: boolean;
  red: boolean;
  forceStereo: boolean;
  audioPreset: {
    maxBitrate: number;
  };
  stereo: boolean;
  sampleRateHz: number;
  inBandFEC: boolean;
  voiceProcessingBypassed: boolean;
  postVadAgcEnabled: boolean;
  [key: string]: unknown;
}

export interface AudioQualitySettings {
  targetBitrateBps: number;
  hiResAudioEnabled: boolean;
  autoGainControlEnabled: boolean;
  voiceProcessingEnabled?: boolean;
  policyCeilingBps?: number;
}

/**
 * Opus audio quality constants matching Apple `AudioProfilePreset`.
 */
export const DEFAULT_SAMPLE_RATE_HZ = 48_000;
export const DEFAULT_VOICE_BITRATE_BPS = 128_000;
export const MIN_OPUS_BITRATE_BPS = 12_000;
export const MAX_OPUS_BITRATE_BPS = 510_000;
export const SUPPORTED_BITRATE_TIERS_BPS: readonly number[] = Object.freeze([
  32_000,
  64_000,
  96_000,
  128_000,
  192_000,
  256_000,
  320_000,
  510_000,
]);

export const DEFAULT_AUDIO_QUALITY_SETTINGS: Readonly<AudioQualitySettings> = Object.freeze({
  targetBitrateBps: DEFAULT_VOICE_BITRATE_BPS,
  hiResAudioEnabled: false,
  autoGainControlEnabled: true,
  voiceProcessingEnabled: true,
});

/**
 * Clamps a target Opus bitrate to the RFC 6716 range `[12_000, 510_000]` bps.
 */
export function clampBitrateBps(raw: number): number {
  if (!Number.isFinite(raw)) return DEFAULT_VOICE_BITRATE_BPS;
  return Math.max(MIN_OPUS_BITRATE_BPS, Math.min(MAX_OPUS_BITRATE_BPS, Math.round(raw)));
}

// Match Apple AudioProfilePreset.policyMaxBitrateBps. Voice and music preset
// defaults are recommendations. A lower custom value is a channel ceiling.
function roomBitrateCeiling(params: WebVoiceJoinParams): number {
  const profile = params.audio_preset?.profile ?? params.audio_profile;
  if (profile === "low_bandwidth") return MIN_OPUS_BITRATE_BPS;
  const preset = params.audio_preset?.max_bitrate_bps;
  const standard = profile === "music_hifi" ? 256_000 : DEFAULT_VOICE_BITRATE_BPS;
  return typeof preset === "number" && Number.isFinite(preset) && preset < standard
    ? clampBitrateBps(preset)
    : MAX_OPUS_BITRATE_BPS;
}

/**
 * Formats an Opus bitrate tier for UI display (e.g. `"128 kbps (Default)"`).
 */
export function formatBitrateTierLabel(bps: number): string {
  const kbps = Math.round(clampBitrateBps(bps) / 1000);
  if (clampBitrateBps(bps) === DEFAULT_VOICE_BITRATE_BPS) {
    return `${kbps} kbps (Default)`;
  }
  return `${kbps} kbps`;
}

/**
 * Returns whether Mumbo's post-VAD AGC stage should run.
 * Always bypassed in Hi-Res Audio mode to preserve dynamic range.
 */
export function effectivePostVADAGCEnabled(
  settings: Partial<Pick<AudioQualitySettings, "hiResAudioEnabled" | "autoGainControlEnabled">>,
): boolean {
  if (settings.hiResAudioEnabled === true) return false;
  return settings.autoGainControlEnabled ?? DEFAULT_AUDIO_QUALITY_SETTINGS.autoGainControlEnabled;
}

/**
 * Builds LiveKit `audioCaptureDefaults` with pre-VAD WebRTC capture AGC
 * unconditionally disabled (`autoGainControl: false`).
 */
export function buildAudioCaptureDefaults(
  settings: Partial<AudioQualitySettings> = {},
  deviceId?: string | null,
): Record<string, unknown> {
  const hiRes = settings.hiResAudioEnabled === true;
  const voiceProcessing = settings.voiceProcessingEnabled ?? true;
  const defaults: Record<string, unknown> = {
    autoGainControl: false,
    echoCancellation: hiRes ? false : voiceProcessing,
    noiseSuppression: hiRes ? false : voiceProcessing,
    sampleRate: DEFAULT_SAMPLE_RATE_HZ,
    channelCount: hiRes ? 2 : 1,
  };
  if (typeof deviceId === "string" && deviceId.trim().length > 0) {
    defaults.deviceId = { exact: deviceId.trim() };
  }
  return defaults;
}

/**
 * Builds LiveKit publish options matching Apple's `LiveKitAudioProfileMapper`.
 * Hi-Res Audio disables DTX, enables RED + in-band FEC + stereo at 48 kHz, and
 * bypasses voice AEC/NS/AGC.
 */
export function buildAudioPublishDefaults(
  settings: Partial<AudioQualitySettings> = {},
): LiveKitAudioPublishDefaults {
  const hiRes = settings.hiResAudioEnabled === true;
  const voiceProcessing = settings.voiceProcessingEnabled ?? true;
  const clampedTarget = clampBitrateBps(
    settings.targetBitrateBps ?? DEFAULT_VOICE_BITRATE_BPS,
  );
  const maxBitrateBps =
    settings.policyCeilingBps !== undefined
      ? Math.min(clampedTarget, clampBitrateBps(settings.policyCeilingBps))
      : clampedTarget;

  return {
    dtx: !hiRes,
    red: true,
    forceStereo: hiRes,
    audioPreset: { maxBitrate: maxBitrateBps },
    stereo: hiRes,
    sampleRateHz: DEFAULT_SAMPLE_RATE_HZ,
    inBandFEC: true,
    voiceProcessingBypassed: hiRes || !voiceProcessing,
    postVadAgcEnabled: effectivePostVADAGCEnabled(settings),
  };
}

/**
 * Configuration and state for Mumbo's speech-only post-VAD AGC stage.
 * Mirrors Apple's `MumboPostVADAGCConfig` / `MumboInStreamAudioGate`.
 */
export interface PostVADAGCConfig {
  targetRMS: number;
  minGain: number;
  maxGain: number;
  envelopeTimeSeconds: number;
  attackTimeSeconds: number;
  releaseTimeSeconds: number;
  minSpeechRMS: number;
}

export const DEFAULT_POST_VAD_AGC_CONFIG: Readonly<PostVADAGCConfig> = Object.freeze({
  targetRMS: 0.18,
  minGain: 0.25,
  maxGain: 4.0,
  envelopeTimeSeconds: 0.12,
  attackTimeSeconds: 0.08,
  releaseTimeSeconds: 0.35,
  minSpeechRMS: 1e-6,
});

export interface PostVADAGCState {
  initialized: boolean;
  envelopeRMS: number;
  currentGain: number;
}

export function createPostVADAGCState(): PostVADAGCState {
  return {
    initialized: false,
    envelopeRMS: 0,
    currentGain: 1.0,
  };
}

/**
 * Soft-knee limiter keeping output bounded to `[-1, 1]` without hard clipping.
 */
export function softLimitSample(sample: number): number {
  if (!Number.isFinite(sample)) return 0;
  const abs = Math.abs(sample);
  const threshold = 0.85;
  if (abs <= threshold) return sample;
  const knee = 1.0 - threshold;
  return Math.sign(sample) * (threshold + knee * Math.tanh((abs - threshold) / knee));
}

export interface PostVADAGCFrameInput {
  samples: Float32Array | readonly number[];
  sampleRateHz?: number;
  gateOpen: boolean;
  enabled: boolean;
  state: PostVADAGCState;
  config?: Partial<PostVADAGCConfig>;
}

export interface PostVADAGCFrameResult {
  output: Float32Array;
  state: PostVADAGCState;
  appliedGain: number;
  active: boolean;
  inputRMS: number;
  outputRMS: number;
}

/**
 * Pure speech-only post-VAD AGC processor:
 * - Updates RMS envelope and gain ONLY while `gateOpen === true` and frame energy
 *   exceeds `minSpeechRMS`.
 * - Completely freezes `envelopeRMS` and `currentGain` during closed-gate silence.
 * - Bounds gain strictly to `[minGain, maxGain]` (default `[0.25, 4.0]`).
 * - Applies soft-knee limiting and non-finite sanitization to every output sample.
 */
export function processPostVADAGCFrame(input: PostVADAGCFrameInput): PostVADAGCFrameResult {
  const cfg: PostVADAGCConfig = {
    ...DEFAULT_POST_VAD_AGC_CONFIG,
    ...input.config,
  };
  const safeMinGain = Number.isFinite(cfg.minGain) ? Math.min(Math.max(0.05, cfg.minGain), 1.0) : 0.25;
  const safeMaxGain = Number.isFinite(cfg.maxGain)
    ? Math.min(Math.max(safeMinGain, cfg.maxGain), 8.0)
    : 4.0;
  const safeTargetRMS = Number.isFinite(cfg.targetRMS)
    ? Math.min(Math.max(0.01, cfg.targetRMS), 0.85)
    : 0.18;
  const safeEnvTime = Number.isFinite(cfg.envelopeTimeSeconds)
    ? Math.min(Math.max(0.01, cfg.envelopeTimeSeconds), 2.0)
    : 0.12;
  const safeAttack = Number.isFinite(cfg.attackTimeSeconds)
    ? Math.min(Math.max(0.005, cfg.attackTimeSeconds), 2.0)
    : 0.08;
  const safeRelease = Number.isFinite(cfg.releaseTimeSeconds)
    ? Math.min(Math.max(0.01, cfg.releaseTimeSeconds), 5.0)
    : 0.35;
  const safeRate =
    input.sampleRateHz !== undefined && Number.isFinite(input.sampleRateHz) && input.sampleRateHz > 0
      ? input.sampleRateHz
      : DEFAULT_SAMPLE_RATE_HZ;

  const length = input.samples.length;
  const output = new Float32Array(length);

  if (!input.enabled) {
    let sumSq = 0;
    for (let i = 0; i < length; i += 1) {
      const raw = input.samples[i] ?? 0;
      const sample = input.gateOpen && Number.isFinite(raw) ? raw : 0;
      output[i] = sample;
      sumSq += sample * sample;
    }
    const rms = length > 0 ? Math.sqrt(sumSq / length) : 0;
    return {
      output,
      state: createPostVADAGCState(),
      appliedGain: 1.0,
      active: false,
      inputRMS: rms,
      outputRMS: rms,
    };
  }

  let nextInitialized = input.state.initialized;
  let nextEnvelopeRMS = Number.isFinite(input.state.envelopeRMS) ? input.state.envelopeRMS : 0;
  let nextGain = Number.isFinite(input.state.currentGain)
    ? clamp(input.state.currentGain, safeMinGain, safeMaxGain)
    : 1.0;

  if (!input.gateOpen) {
    // Closed gate: zero output and keep AGC envelope/gain completely frozen.
    return {
      output,
      state: {
        initialized: nextInitialized,
        envelopeRMS: nextEnvelopeRMS,
        currentGain: nextGain,
      },
      appliedGain: nextGain,
      active: false,
      inputRMS: 0,
      outputRMS: 0,
    };
  }

  let inSumSq = 0;
  for (let i = 0; i < length; i += 1) {
    const raw = input.samples[i] ?? 0;
    const safe = Number.isFinite(raw) ? raw : 0;
    inSumSq += safe * safe;
  }
  const inputRMS = length > 0 ? Math.sqrt(inSumSq / length) : 0;

  // Speech-only envelope averaging: silent / sub-floor frames never pump gain.
  if (length > 0 && Number.isFinite(inputRMS) && inputRMS > cfg.minSpeechRMS) {
    const dt = length / safeRate;
    if (!nextInitialized) {
      nextEnvelopeRMS = inputRMS;
      nextInitialized = true;
    } else {
      const envAlpha = dt / (safeEnvTime + dt);
      const updatedEnv = nextEnvelopeRMS + envAlpha * (inputRMS - nextEnvelopeRMS);
      nextEnvelopeRMS = Number.isFinite(updatedEnv) && updatedEnv > 0 ? updatedEnv : inputRMS;
    }
    const desiredRaw = safeTargetRMS / nextEnvelopeRMS;
    const desiredGain = Number.isFinite(desiredRaw)
      ? clamp(desiredRaw, safeMinGain, safeMaxGain)
      : 1.0;
    const tau = desiredGain < nextGain ? safeAttack : safeRelease;
    const gainAlpha = dt / (tau + dt);
    const updatedGain = nextGain + gainAlpha * (desiredGain - nextGain);
    nextGain = Number.isFinite(updatedGain)
      ? clamp(updatedGain, safeMinGain, safeMaxGain)
      : 1.0;
  }

  let outSumSq = 0;
  for (let i = 0; i < length; i += 1) {
    const raw = input.samples[i] ?? 0;
    const limited = Number.isFinite(raw) ? softLimitSample(raw * nextGain) : 0;
    output[i] = limited;
    outSumSq += limited * limited;
  }
  const outputRMS = length > 0 ? Math.sqrt(outSumSq / length) : 0;

  return {
    output,
    state: {
      initialized: nextInitialized,
      envelopeRMS: nextEnvelopeRMS,
      currentGain: nextGain,
    },
    appliedGain: nextGain,
    active: true,
    inputRMS,
    outputRMS,
  };
}

/**
 * Recommended LiveKit JS SDK `RoomOptions` for Mumbo voice sessions.
 */
export interface LiveKitRoomOptions {
  singlePeerConnection: boolean;
  adaptiveStream: boolean;
  dynacast: boolean;
  webAudioMix: boolean;
  encryption?: {
    keyProvider: ExternalE2EEKeyProviderLike;
    worker: unknown;
  };
  audioCaptureDefaults?: Record<string, unknown>;
  audioPublishDefaults?: Record<string, unknown>;
}

export const DEFAULT_LIVEKIT_ROOM_OPTIONS: Readonly<
  Pick<
    LiveKitRoomOptions,
    "singlePeerConnection" | "adaptiveStream" | "dynacast" | "webAudioMix" | "audioCaptureDefaults"
  >
> = Object.freeze({
  singlePeerConnection: true,
  adaptiveStream: true,
  dynacast: true,
  webAudioMix: true,
  audioCaptureDefaults: Object.freeze({
    autoGainControl: false,
    echoCancellation: true,
    noiseSuppression: true,
    sampleRate: DEFAULT_SAMPLE_RATE_HZ,
    channelCount: 1,
  }),
});

/**
 * Cross-SDK key derivation mode enforced by `livekit-client`:
 * - string passphrases use PBKDF2,
 * - raw `ArrayBuffer` / `ArrayBufferView` keys use HKDF.
 */
export type E2EEKeyDerivation = "pbkdf2" | "hkdf";

export interface E2EEConfig {
  mode: E2EEMode;
  key?: string | ArrayBuffer | ArrayBufferView;
  keyDerivation?: E2EEKeyDerivation;
  ratchetSalt?: string;
  ratchetWindowSize?: number;
  failureTolerance?: number;
  keyIndex?: number;
  workerFactory?: () => unknown;
}

export interface ValidatedE2EEMetadata {
  enabled: boolean;
  mode: E2EEMode;
  keyDerivation: E2EEKeyDerivation | null;
  keyIndex: number;
  ratchetWindowSize: number;
  failureTolerance: number;
}

export interface ExternalE2EEKeyProviderLike {
  setKey(key: string | ArrayBuffer | ArrayBufferView, participantIdentity?: string, keyIndex?: number): Promise<void>;
  ratchetKey?(participantIdentity?: string, keyIndex?: number): Promise<unknown>;
}

export interface WebAudioNodeLike {
  connect(destination: unknown): unknown;
  disconnect(): void;
}

export interface WebAudioGainNodeLike extends WebAudioNodeLike {
  gain: { value: number };
}

export interface WebAudioPannerNodeLike extends WebAudioNodeLike {
  pan?: { value: number };
  positionX?: { value: number };
}

export interface WebAudioContextLike {
  createGain(): WebAudioGainNodeLike;
  createStereoPanner?(): WebAudioPannerNodeLike;
  state?: string;
  resume?(): Promise<void>;
  close?(): Promise<void>;
}

export interface WebAudioMixSettings {
  gain: number;
  pan?: number;
  muted?: boolean;
}

export interface RTCStatsReportLike {
  values(): IterableIterator<Record<string, unknown>>;
}

export interface LiveKitTrackLike {
  sid?: string;
  kind?: string;
  source?: string;
  isMuted?: boolean;
  getRTCStatsReport?(): Promise<RTCStatsReportLike | undefined>;
  attach?(element?: HTMLMediaElement): HTMLMediaElement;
  detach?(element?: HTMLMediaElement): HTMLMediaElement[];
  mediaStreamTrack?: {
    getSettings?(): { width?: number; height?: number; frameRate?: number };
  };
}

export interface LiveKitRemoteAudioTrackLike extends LiveKitTrackLike {
  setWebAudioPlugins?(plugins: WebAudioNodeLike[]): void;
  setVolume?(volume: number): void;
}

export interface LiveKitRemoteVideoTrackLike extends LiveKitTrackLike {
  attach?(element?: HTMLMediaElement): HTMLMediaElement;
  detach?(element?: HTMLMediaElement): HTMLMediaElement[];
}

export interface LiveKitLocalAudioTrackLike extends LiveKitTrackLike {
  // Optional on SDK versions that do not expose the underlying sender.
  readonly sender?: MicrophoneSender;
  setProcessor?(processor: unknown): Promise<void>;
  setAudioContext?(audioContext: WebAudioContextLike): void;
}

export interface LiveKitTrackPublicationLike {
  track?: LiveKitTrackLike | undefined;
  trackSid?: string;
  kind?: string;
  source?: string;
  isSubscribed?: boolean;
  isMuted?: boolean;
  setSubscribed?(subscribed: boolean): void | Promise<void>;
  setVideoQuality?(quality: unknown): void;
}

export interface LiveKitParticipantLike {
  identity: string;
  name?: string;
  isSpeaking?: boolean;
  connectionQuality?: unknown;
  audioTrackPublications?: Map<string, LiveKitTrackPublicationLike>;
  videoTrackPublications?: Map<string, LiveKitTrackPublicationLike>;
}

export interface LiveKitLocalParticipantLike extends LiveKitParticipantLike {
  setMicrophoneEnabled?(
    enabled: boolean,
    captureOptions?: Record<string, unknown>,
    publishOptions?: Record<string, unknown>,
  ): Promise<unknown>;
  setScreenShareEnabled?(
    enabled: boolean,
    options?: Record<string, unknown>,
    publishOptions?: Record<string, unknown>,
  ): Promise<unknown>;
  sendText?(text: string, options: { topic: string; destinationIdentities?: string[] }): Promise<unknown>;
  sendFile?(file: unknown, options: { topic: string; destinationIdentities?: string[] }): Promise<unknown>;
}

export interface LiveKitRoomConnectOptions {
  autoSubscribe?: boolean;
}

export interface LiveKitTextStreamReaderLike {
  info?: { topic?: string; id?: string; mimeType?: string; size?: number };
  readAll(): Promise<string>;
}

export interface LiveKitByteStreamReaderLike {
  info?: { topic?: string; id?: string; name?: string; mimeType?: string; size?: number };
  readAll(): Promise<Uint8Array[]>;
}

export type LiveKitEventHandler = (...args: unknown[]) => void;

export interface LiveKitRoomLike {
  readonly isRecording?: boolean;
  readonly localParticipant?: LiveKitLocalParticipantLike;
  readonly remoteParticipants?: Map<string, LiveKitParticipantLike>;
  prepareConnection?(url: string, token?: string): Promise<void>;
  connect(url: string, token: string, options?: LiveKitRoomConnectOptions): Promise<void>;
  disconnect(stopTracks?: boolean): Promise<void>;
  setE2EEEnabled?(enabled: boolean): Promise<void>;
  on(event: string, handler: LiveKitEventHandler): unknown;
  off?(event: string, handler: LiveKitEventHandler): unknown;
  registerTextStreamHandler?(
    topic: string,
    handler: (reader: LiveKitTextStreamReaderLike, participantInfo: { identity: string }) => void | Promise<void>,
  ): void;
  unregisterTextStreamHandler?(topic: string): void;
  registerByteStreamHandler?(
    topic: string,
    handler: (reader: LiveKitByteStreamReaderLike, participantInfo: { identity: string }) => void | Promise<void>,
  ): void;
  unregisterByteStreamHandler?(topic: string): void;
}

export interface LiveKitRoomFactory {
  createRoom(options: LiveKitRoomOptions): LiveKitRoomLike;
  createKeyProvider?(options?: {
    sharedKey?: boolean;
    ratchetSalt?: string;
    ratchetWindowSize?: number;
    failureTolerance?: number;
  }): ExternalE2EEKeyProviderLike;
  createE2EEWorker?(): unknown;
}

export interface LocalSpeakingStateInput {
  connectionStatus: WebVoiceSessionSnapshot["connection_state"]["status"];
  isMicrophoneEnabled: boolean;
  isChannelUplinkPaused?: boolean;
  loopbackMode: "off" | "local" | "server";
  isLocallyMuted: boolean;
  isLocallyDeafened: boolean;
  isServerMuted?: boolean;
  isServerDeafened?: boolean;
  transmitMode: WebTransmitMode | "continuous";
  isPttActive: boolean;
  isProcessorActive: boolean;
  isGateOpen: boolean;
}

/**
 * Pure deterministic resolver for the local participant's talking indicator,
 * mirroring Apple's `MumboLocalTalkingStateResolver`.
 *
 * Returns `true` if and only if connected, microphone enabled, uplink unpaused,
 * loopback inactive, unmuted, undeafened (both locally and server-side), and
 * the real-time post-VAD / post-PTT capture gate is open.
 */
export function resolveLocalSpeakingState(input: LocalSpeakingStateInput): boolean {
  // 1. Active voice room, published & enabled mic track, uplink unpaused, loopback inactive.
  if (
    input.connectionStatus !== "connected" ||
    !input.isMicrophoneEnabled ||
    input.isChannelUplinkPaused === true ||
    input.loopbackMode !== "off"
  ) {
    return false;
  }

  // 2. No local or server mute/deafen suppression.
  if (
    input.isLocallyMuted ||
    input.isLocallyDeafened ||
    input.isServerMuted === true ||
    input.isServerDeafened === true
  ) {
    return false;
  }

  // 3. Real-time post-VAD / post-PTT capture gate must actually be open.
  switch (input.transmitMode) {
    case "vad":
      return input.isProcessorActive && input.isGateOpen;
    case "ptt":
      return input.isPttActive && input.isProcessorActive && input.isGateOpen;
    case "continuous":
      return input.isProcessorActive ? input.isGateOpen : true;
    default:
      return false;
  }
}

export type TransportSwitchPhase =
  | "idle"
  | "connecting_media"
  | "finalizing"
  | "ready"
  | "failed";

export interface ScreenSharePublishOptions {
  preset?: ScreenSharePreset;
  includeAudio?: boolean;
  audio?: boolean;
  showCursor?: boolean;
}

export interface StreamAudioMixSettings {
  volume: number;
  muted: boolean;
}

export interface RemoteVideoTrackInfo {
  trackSid: string;
  participantIdentity: string;
  source: "screen_share" | "whip" | "camera" | "unknown";
  isSubscribed: boolean;
  track: LiveKitRemoteVideoTrackLike | null;
}

/**
 * Sanitized per-video-track QoS snapshot for the LiveStage stats HUD.
 * Strictly omits candidate IPs, ports, TURN URLs, and room JWTs.
 */
export interface VideoQoSSnapshot {
  track_sid: string | null;
  width: number | null;
  height: number | null;
  fps: number | null;
  bitrate_kbps: number | null;
  codec: string | null;
  packet_loss_ratio: number | null;
  jitter_ms: number | null;
  rtt_ms: number | null;
  layer: string | null;
  updated_at: string;
}

export type SplitStreamRoomStatus = "disconnected" | "connecting" | "connected" | "failed";

export interface SplitStreamRoomConnectParams {
  url: string;
  token: string;
  channel_id: string;
  room_name: string;
  stream_node_id: string;
  stream_node_region?: string;
  role: LiveStreamTokenRole;
}

export interface SplitStreamRoomState {
  status: SplitStreamRoomStatus;
  channel_id: string | null;
  room_name: string | null;
  stream_node_id: string | null;
  stream_node_region: string | null;
  role: LiveStreamTokenRole | null;
  error_message: string | null;
}

export interface LiveKitExtendedSnapshot extends WebVoiceSessionSnapshot {
  is_recording: boolean;
  is_local_speaking: boolean;
  active_speaker_identities: string[];
  connection_quality: MediaConnectionQuality;
  duplicate_identity_kicked: boolean;
  e2ee_enabled: boolean;
  e2ee_key_derivation: E2EEKeyDerivation | null;
  is_screen_sharing?: boolean;
  is_stream_room_split?: boolean;
  split_stream_status?: SplitStreamRoomStatus;
  switch_phase?: TransportSwitchPhase;
  switch_target_channel_id?: string | null;
}

export interface LiveKitTransportTiming {
  prewarmMs?: number;
  roomConnectMs?: number;
  micPublishMs?: number;
}

const PREWARM_ALLOWED_PROTOCOLS = new Set(["ws:", "wss:", "http:", "https:"]);
const PREWARM_CONTROL_CHAR_RE = /[\u0000-\u001F\u007F\s]/;
const PREWARM_USERINFO_RE = /:\/\/[^/?#]*@/;

/**
 * Fail-closed validator for LiveKit SFU URLs passed to `prepareConnection`.
 * Rejects empty strings, embedded control characters/whitespace, userinfo
 * credentials (`user:pass@host` or empty `@host`), and schemes outside
 * `ws:`, `wss:`, `http:`, `https:`.
 */
export function validateLiveKitPrewarmUrl(rawUrl: string): string | null {
  if (typeof rawUrl !== "string") return null;
  const trimmed = rawUrl.trim();
  if (!trimmed || PREWARM_CONTROL_CHAR_RE.test(trimmed)) return null;
  if (PREWARM_USERINFO_RE.test(trimmed)) return null;
  let parsed: URL;
  try {
    parsed = new URL(trimmed);
  } catch {
    return null;
  }
  if (!PREWARM_ALLOWED_PROTOCOLS.has(parsed.protocol)) return null;
  if (parsed.username || parsed.password) return null;
  if (!parsed.hostname) return null;
  return trimmed;
}

export interface LiveKitWebVoiceTransportOptions {
  roomFactory: LiveKitRoomFactory;
  roomOptions?: Partial<LiveKitRoomOptions>;
  audioContextFactory?: () => WebAudioContextLike;
  enableSpatialAudio?: boolean;
  e2ee?: E2EEConfig;
  qosPollIntervalMs?: number;
  onQoSUpdate?: (snapshot: MediaQoSSnapshot) => void;
  onTimingUpdate?: (timing: LiveKitTransportTiming) => void;
  now?: () => Date;
}

const DEFAULT_RATCHET_WINDOW_SIZE = 16;
const DEFAULT_FAILURE_TOLERANCE = -1;
const MIN_AUDIO_GAIN = 0;
const MAX_AUDIO_GAIN = 2;
const MIN_AUDIO_PAN = -1;
const MAX_AUDIO_PAN = 1;

/**
 * LiveKit DisconnectReason enum numeric value for `DUPLICATE_IDENTITY` is `2`.
 */
const DUPLICATE_IDENTITY_REASON_CODE = 2;

function clamp(value: number, min: number, max: number): number {
  if (!Number.isFinite(value)) return min;
  return Math.max(min, Math.min(max, value));
}

function byteLengthOfText(text: string): number {
  return new TextEncoder().encode(text).byteLength;
}

function isBinaryKey(value: unknown): value is ArrayBuffer | ArrayBufferView {
  return value instanceof ArrayBuffer || ArrayBuffer.isView(value);
}

function getBinaryKeyByteLength(key: ArrayBuffer | ArrayBufferView): number {
  return key.byteLength;
}

/**
 * Validates SFrame E2EE parameters and enforces the cross-SDK key derivation
 * contract (PBKDF2 for string passphrases, HKDF for raw binary buffers).
 * Never includes the raw key in thrown error messages.
 */
export function validateE2EEConfig(config: E2EEConfig): ValidatedE2EEMetadata {
  const keyIndex = config.keyIndex ?? 0;
  const ratchetWindowSize = config.ratchetWindowSize ?? DEFAULT_RATCHET_WINDOW_SIZE;
  const failureTolerance = config.failureTolerance ?? DEFAULT_FAILURE_TOLERANCE;

  if (!Number.isInteger(keyIndex) || keyIndex < 0) {
    throw new RangeError("e2ee.keyIndex must be a non-negative integer");
  }
  if (!Number.isInteger(ratchetWindowSize) || ratchetWindowSize < 0) {
    throw new RangeError("e2ee.ratchetWindowSize must be a non-negative integer");
  }
  if (!Number.isInteger(failureTolerance) || failureTolerance < -1) {
    throw new RangeError("e2ee.failureTolerance must be an integer >= -1");
  }

  if (config.mode === "none") {
    return {
      enabled: false,
      mode: "none",
      keyDerivation: null,
      keyIndex,
      ratchetWindowSize,
      failureTolerance,
    };
  }

  if (config.mode !== "sframe_shared_key" && config.mode !== "sframe_ratchet") {
    throw new RangeError(`unsupported e2ee.mode: ${String(config.mode)}`);
  }

  if (config.key === undefined || config.key === null) {
    throw new Error("e2ee.key is required when e2ee.mode is enabled");
  }

  if (typeof config.key === "string") {
    if (config.key.length === 0) {
      throw new Error("e2ee.key passphrase must not be empty");
    }
    if (config.keyDerivation && config.keyDerivation !== "pbkdf2") {
      throw new Error(
        "string e2ee.key uses PBKDF2 in livekit-client; keyDerivation must be 'pbkdf2' to match other SDKs",
      );
    }
    return {
      enabled: true,
      mode: config.mode,
      keyDerivation: "pbkdf2",
      keyIndex,
      ratchetWindowSize,
      failureTolerance,
    };
  }

  if (isBinaryKey(config.key)) {
    if (getBinaryKeyByteLength(config.key) === 0) {
      throw new Error("e2ee.key buffer must not be empty");
    }
    if (config.keyDerivation && config.keyDerivation !== "hkdf") {
      throw new Error(
        "binary e2ee.key uses HKDF in livekit-client; keyDerivation must be 'hkdf' to match other SDKs",
      );
    }
    return {
      enabled: true,
      mode: config.mode,
      keyDerivation: "hkdf",
      keyIndex,
      ratchetWindowSize,
      failureTolerance,
    };
  }

  throw new TypeError("e2ee.key must be a string, ArrayBuffer, or ArrayBufferView");
}

/**
 * Builds `LiveKitRoomOptions` with Mumbo's required defaults
 * (`singlePeerConnection`, `adaptiveStream`, `dynacast`, `webAudioMix`)
 * and unconditionally disables pre-VAD WebRTC capture AGC (`autoGainControl: false`).
 */
export function buildLiveKitRoomOptions(
  overrides: Partial<LiveKitRoomOptions> = {},
): LiveKitRoomOptions {
  const options: LiveKitRoomOptions = {
    singlePeerConnection:
      overrides.singlePeerConnection ?? DEFAULT_LIVEKIT_ROOM_OPTIONS.singlePeerConnection,
    adaptiveStream: overrides.adaptiveStream ?? DEFAULT_LIVEKIT_ROOM_OPTIONS.adaptiveStream,
    dynacast: overrides.dynacast ?? DEFAULT_LIVEKIT_ROOM_OPTIONS.dynacast,
    webAudioMix: overrides.webAudioMix ?? DEFAULT_LIVEKIT_ROOM_OPTIONS.webAudioMix,
    audioCaptureDefaults: {
      ...DEFAULT_LIVEKIT_ROOM_OPTIONS.audioCaptureDefaults,
      ...(overrides.audioCaptureDefaults ?? {}),
      // Pre-VAD WebRTC capture AGC must stay unconditionally disabled.
      autoGainControl: false,
    },
  };
  if (overrides.encryption) {
    options.encryption = overrides.encryption;
  }
  if (overrides.audioPublishDefaults) {
    options.audioPublishDefaults = { ...overrides.audioPublishDefaults };
  }
  return options;
}

/**
 * Checks whether a LiveKit `Disconnected` reason represents `DUPLICATE_IDENTITY`.
 */
export function isDuplicateIdentityReason(reason: unknown): boolean {
  if (reason === DUPLICATE_IDENTITY_REASON_CODE) {
    return true;
  }
  if (typeof reason === "string") {
    return reason.trim().toUpperCase() === "DUPLICATE_IDENTITY";
  }
  return false;
}

/**
 * Maps LiveKit `ConnectionQuality` (string or numeric enum) to `MediaConnectionQuality`.
 */
export function mapLiveKitConnectionQuality(quality: unknown): MediaConnectionQuality {
  if (typeof quality === "string") {
    switch (quality.trim().toLowerCase()) {
      case "excellent":
        return "excellent";
      case "good":
        return "good";
      case "poor":
        return "poor";
      case "lost":
        return "lost";
      default:
        return "unknown";
    }
  }
  if (typeof quality === "number") {
    switch (quality) {
      case 2:
        return "excellent";
      case 1:
        return "good";
      case 0:
        return "poor";
      case 3:
        return "lost";
      default:
        return "unknown";
    }
  }
  return "unknown";
}

function mapIceState(rawState: unknown): MediaICEState {
  if (typeof rawState !== "string") return "unknown";
  switch (rawState.trim().toLowerCase()) {
    case "new":
    case "waiting":
      return "new";
    case "in-progress":
    case "checking":
      return "checking";
    case "succeeded":
    case "connected":
      return "connected";
    case "completed":
      return "completed";
    case "disconnected":
      return "disconnected";
    case "failed":
      return "failed";
    case "closed":
      return "closed";
    default:
      return "unknown";
  }
}

function mapTransportType(
  localCandidateType: unknown,
  remoteCandidateType: unknown,
  protocol: unknown,
): MediaTransportType {
  const localType = typeof localCandidateType === "string" ? localCandidateType.toLowerCase() : "";
  const remoteType = typeof remoteCandidateType === "string" ? remoteCandidateType.toLowerCase() : "";
  const proto = typeof protocol === "string" ? protocol.toLowerCase() : "";
  if (localType === "relay" || remoteType === "relay") return "turn";
  if (proto === "webtransport") return "webtransport";
  if (proto === "tcp") return "tcp";
  if (proto === "udp") return "udp";
  return "unknown";
}

export function buildScreenShareCaptureOptions(
  options: ScreenSharePublishOptions = {},
): {
  captureOptions: Record<string, unknown>;
  publishOptions: Record<string, unknown>;
} {
  const preset: ScreenSharePreset = options.preset ?? "1080p60";
  const includeAudio = Boolean(options.includeAudio ?? options.audio ?? false);
  const videoConstraints: Record<string, unknown> =
    preset === "720p30"
      ? { width: 1280, height: 720, frameRate: 30 }
      : preset === "source"
        ? {}
        : { width: 1920, height: 1080, frameRate: 60 };
  if (options.showCursor !== undefined) {
    videoConstraints.cursor = options.showCursor ? "always" : "never";
  }
  const captureOptions: Record<string, unknown> = {
    audio: includeAudio,
    selfBrowserSurface: "exclude",
    video: Object.keys(videoConstraints).length > 0 ? videoConstraints : true,
    resolution:
      preset === "720p30"
        ? { width: 1280, height: 720, frameRate: 30 }
        : preset === "source"
          ? undefined
          : { width: 1920, height: 1080, frameRate: 60 },
    contentHint: preset === "source" ? "detail" : "motion",
  };
  const maxBitrate =
    preset === "720p30" ? 2_500_000 : preset === "source" ? 8_000_000 : 6_000_000;
  const maxFramerate = preset === "720p30" ? 30 : 60;
  const publishOptions: Record<string, unknown> = {
    videoEncoding: {
      maxBitrate,
      maxFramerate,
    },
    simulcast: true,
    videoCodec: "h264",
  };
  return { captureOptions, publishOptions };
}

/**
 * Aggregates a single video track's `RTCStatsReport` into a sanitized
 * `VideoQoSSnapshot` for the LiveStage stats HUD. Strictly omits candidate
 * IPs, ports, TURN URLs, and JWTs.
 */
export function aggregateVideoQoSReports(
  reports: readonly (RTCStatsReportLike | undefined)[],
  options: {
    trackSid?: string | null;
    now?: () => Date;
  } = {},
): VideoQoSSnapshot {
  let width: number | null = null;
  let height: number | null = null;
  let fps: number | null = null;
  let bitrateKbps: number | null = null;
  let codec: string | null = null;
  let totalLost = 0;
  let totalPackets = 0;
  let jitterMs: number | null = null;
  let rttMs: number | null = null;
  let layer: string | null = null;

  const codecById = new Map<string, string>();
  const entries: Record<string, unknown>[] = [];
  for (const report of reports) {
    if (!report) continue;
    for (const stat of report.values()) {
      entries.push(stat);
      if (stat.type === "codec" && typeof stat.id === "string" && typeof stat.mimeType === "string") {
        codecById.set(stat.id, stat.mimeType);
      }
    }
  }

  for (const stat of entries) {
    const type = typeof stat.type === "string" ? stat.type : "";
    if (type === "candidate-pair") {
      const isSelected =
        stat.nominated === true || stat.selected === true || stat.state === "succeeded";
      if (
        isSelected &&
        typeof stat.currentRoundTripTime === "number" &&
        Number.isFinite(stat.currentRoundTripTime)
      ) {
        const candidateRtt = Math.round(stat.currentRoundTripTime * 1000 * 100) / 100;
        rttMs = rttMs === null ? candidateRtt : Math.min(rttMs, candidateRtt);
      }
    } else if (type === "inbound-rtp" || type === "outbound-rtp") {
      if (stat.kind !== "video" && stat.mediaType !== "video") continue;
      if (typeof stat.frameWidth === "number" && Number.isFinite(stat.frameWidth) && stat.frameWidth > 0) {
        width = Math.round(stat.frameWidth);
      }
      if (typeof stat.frameHeight === "number" && Number.isFinite(stat.frameHeight) && stat.frameHeight > 0) {
        height = Math.round(stat.frameHeight);
      }
      if (typeof stat.framesPerSecond === "number" && Number.isFinite(stat.framesPerSecond) && stat.framesPerSecond >= 0) {
        fps = Math.round(stat.framesPerSecond);
      }
      if (typeof stat.jitter === "number" && Number.isFinite(stat.jitter)) {
        jitterMs = Math.round(stat.jitter * 1000 * 10) / 10;
      }
      if (type === "inbound-rtp") {
        const lost =
          typeof stat.packetsLost === "number" && stat.packetsLost > 0 ? stat.packetsLost : 0;
        const recv =
          typeof stat.packetsReceived === "number" && stat.packetsReceived > 0
            ? stat.packetsReceived
            : 0;
        totalLost += lost;
        totalPackets += lost + recv;
      }
      if (typeof stat.bitrateKbps === "number" && Number.isFinite(stat.bitrateKbps) && stat.bitrateKbps >= 0) {
        bitrateKbps = Math.round(stat.bitrateKbps * 10) / 10;
      } else if (typeof stat.targetBitrate === "number" && Number.isFinite(stat.targetBitrate) && stat.targetBitrate > 0) {
        bitrateKbps = Math.round((stat.targetBitrate / 1000) * 10) / 10;
      }
      if (typeof stat.rid === "string" && stat.rid.length > 0) {
        layer = stat.rid;
      }
      if (codec === null && typeof stat.codecId === "string") {
        const mime = codecById.get(stat.codecId);
        if (mime) {
          const slashIdx = mime.indexOf("/");
          codec = (slashIdx >= 0 ? mime.slice(slashIdx + 1) : mime).toUpperCase();
        }
      }
    }
  }

  const now = options.now ?? (() => new Date());
  return {
    track_sid: options.trackSid ?? null,
    width,
    height,
    fps,
    bitrate_kbps: bitrateKbps,
    codec,
    packet_loss_ratio:
      totalPackets > 0 ? Math.round((totalLost / totalPackets) * 10_000) / 10_000 : null,
    jitter_ms: jitterMs,
    rtt_ms: rttMs,
    layer,
    updated_at: now().toISOString(),
  };
}

function isScreenShareAudioSource(source: unknown): boolean {
  if (typeof source !== "string") return false;
  const normalized = source.trim().toLowerCase();
  return normalized === "screen_share_audio" || normalized === "screenshareaudio";
}

function isScreenShareVideoSource(source: unknown): boolean {
  if (typeof source !== "string") return false;
  const normalized = source.trim().toLowerCase();
  return normalized === "screen_share" || normalized === "screenshare";
}

type MediaRoomScope = "primary" | "stream";

interface RemoteVideoPublicationRecord {
  trackSid: string;
  participantIdentity: string;
  source: "screen_share" | "whip" | "camera" | "unknown";
  publication: LiveKitTrackPublicationLike;
  track: LiveKitRemoteVideoTrackLike | null;
  roomScope: MediaRoomScope;
}

interface RemoteStreamAudioRecord {
  trackSid: string;
  participantIdentity: string;
  publication: LiveKitTrackPublicationLike | null;
  track: LiveKitRemoteAudioTrackLike | null;
  gainNode: WebAudioGainNodeLike | null;
  roomScope: MediaRoomScope;
}

/**
 * Aggregates per-track `RTCStatsReport` snapshots into a single sanitized
 * `MediaQoSSnapshot` aligned with `MumboWebClientMCPBridge` (`get_media_qos`).
 * Never exposes candidate IPs, TURN credentials, URLs, or room JWTs.
 */
export function aggregateRtcStatsReports(
  reports: readonly (RTCStatsReportLike | undefined)[],
  options: {
    connectionQuality?: MediaConnectionQuality;
    now?: () => Date;
  } = {},
): MediaQoSSnapshot {
  let rttMs: number | null = null;
  let jitterMsSum = 0;
  let jitterCount = 0;
  let totalLost = 0;
  let totalPackets = 0;
  let totalBitrateKbps = 0;
  let hasBitrate = false;
  let audioCodec: string | null = null;
  let transportType: MediaTransportType = "unknown";
  let iceState: MediaICEState = "unknown";

  const codecById = new Map<string, string>();
  const localCandidateMeta = new Map<string, { candidateType?: unknown; protocol?: unknown }>();
  const remoteCandidateMeta = new Map<string, { candidateType?: unknown; protocol?: unknown }>();

  const entries: Record<string, unknown>[] = [];
  for (const report of reports) {
    if (!report) continue;
    for (const stat of report.values()) {
      entries.push(stat);
      const id = typeof stat.id === "string" ? stat.id : null;
      const type = typeof stat.type === "string" ? stat.type : "";
      if (!id) continue;
      if (type === "codec" && typeof stat.mimeType === "string") {
        codecById.set(id, stat.mimeType);
      } else if (type === "local-candidate") {
        localCandidateMeta.set(id, {
          candidateType: stat.candidateType,
          protocol: stat.protocol,
        });
      } else if (type === "remote-candidate") {
        remoteCandidateMeta.set(id, {
          candidateType: stat.candidateType,
          protocol: stat.protocol,
        });
      }
    }
  }

  for (const stat of entries) {
    const type = typeof stat.type === "string" ? stat.type : "";
    if (type === "candidate-pair") {
      const isSelected = stat.nominated === true || stat.selected === true || stat.state === "succeeded";
      if (!isSelected) continue;
      if (typeof stat.currentRoundTripTime === "number" && Number.isFinite(stat.currentRoundTripTime)) {
        const candidateRtt = Math.round(stat.currentRoundTripTime * 1000 * 100) / 100;
        rttMs = rttMs === null ? candidateRtt : Math.min(rttMs, candidateRtt);
      }
      iceState = mapIceState(stat.state);
      const localId = typeof stat.localCandidateId === "string" ? stat.localCandidateId : "";
      const remoteId = typeof stat.remoteCandidateId === "string" ? stat.remoteCandidateId : "";
      const local = localCandidateMeta.get(localId);
      const remote = remoteCandidateMeta.get(remoteId);
      const mappedTransport = mapTransportType(
        stat.localCandidateType ?? local?.candidateType,
        stat.remoteCandidateType ?? remote?.candidateType,
        stat.protocol ?? local?.protocol ?? remote?.protocol,
      );
      if (mappedTransport !== "unknown") {
        transportType = mappedTransport;
      }
    } else if (type === "inbound-rtp" || type === "outbound-rtp") {
      if (stat.kind !== "audio" && stat.mediaType !== "audio") continue;
      if (typeof stat.jitter === "number" && Number.isFinite(stat.jitter)) {
        jitterMsSum += stat.jitter * 1000;
        jitterCount += 1;
      }
      if (type === "inbound-rtp") {
        const lost = typeof stat.packetsLost === "number" && stat.packetsLost > 0 ? stat.packetsLost : 0;
        const recv =
          typeof stat.packetsReceived === "number" && stat.packetsReceived > 0 ? stat.packetsReceived : 0;
        totalLost += lost;
        totalPackets += lost + recv;
      }
      if (typeof stat.targetBitrate === "number" && Number.isFinite(stat.targetBitrate) && stat.targetBitrate > 0) {
        totalBitrateKbps += stat.targetBitrate / 1000;
        hasBitrate = true;
      } else if (typeof stat.bitrateKbps === "number" && Number.isFinite(stat.bitrateKbps) && stat.bitrateKbps >= 0) {
        totalBitrateKbps += stat.bitrateKbps;
        hasBitrate = true;
      }
      if (audioCodec === null && typeof stat.codecId === "string") {
        const mime = codecById.get(stat.codecId);
        if (mime) {
          const slashIdx = mime.indexOf("/");
          audioCodec = slashIdx >= 0 ? mime.slice(slashIdx + 1).toLowerCase() : mime.toLowerCase();
        }
      }
    }
  }

  const now = options.now ?? (() => new Date());
  return {
    connection_quality: options.connectionQuality ?? "unknown",
    rtt_ms: rttMs,
    jitter_ms: jitterCount > 0 ? Math.round((jitterMsSum / jitterCount) * 100) / 100 : null,
    packet_loss_ratio:
      totalPackets > 0 ? Math.round((totalLost / totalPackets) * 10_000) / 10_000 : null,
    bitrate_kbps: hasBitrate ? Math.round(totalBitrateKbps * 100) / 100 : null,
    audio_codec: audioCodec,
    transport_type: transportType,
    ice_state: iceState,
    updated_at: now().toISOString(),
  };
}

interface RemoteTrackAudioChain {
  trackId: string;
  participantIdentity: string;
  track: LiveKitRemoteAudioTrackLike;
  gainNode: WebAudioGainNodeLike;
  pannerNode: WebAudioPannerNodeLike | null;
}

/**
 * Manages per-remote-track WebAudio `GainNode` (and optional `PannerNode`)
 * plugins mounted via `track.setWebAudioPlugins(...)`. Guarantees explicit
 * `.disconnect()` on every node during unsubscribe and room disconnect.
 */
export class RemoteTrackAudioMixer {
  private readonly audioContextFactory: () => WebAudioContextLike;
  private readonly enableSpatialAudio: boolean;
  private audioContext: WebAudioContextLike | null = null;
  private readonly chains = new Map<string, RemoteTrackAudioChain>();
  private readonly mixByParticipant = new Map<string, WebAudioMixSettings>();
  private globalDeafened = false;

  constructor(options: {
    audioContextFactory?: () => WebAudioContextLike;
    enableSpatialAudio?: boolean;
  } = {}) {
    this.audioContextFactory =
      options.audioContextFactory ??
      (() => {
        const AudioCtx = (
          globalThis as { AudioContext?: new () => WebAudioContextLike }
        ).AudioContext;
        if (typeof AudioCtx !== "function") {
          throw new Error("AudioContext is not available; pass audioContextFactory");
        }
        return new AudioCtx();
      });
    this.enableSpatialAudio = options.enableSpatialAudio ?? false;
  }

  get activeCount(): number {
    return this.chains.size;
  }

  getAudioContext(): WebAudioContextLike | null {
    return this.audioContext;
  }

  setGlobalDeafened(deafened: boolean): void {
    this.globalDeafened = deafened;
    for (const chain of this.chains.values()) {
      this.applyGainToChain(chain);
    }
  }

  setParticipantMix(participantIdentity: string, mix: Partial<WebAudioMixSettings>): void {
    const current = this.mixByParticipant.get(participantIdentity) ?? { gain: 1, muted: false };
    const updated: WebAudioMixSettings = {
      gain: mix.gain !== undefined ? clamp(mix.gain, MIN_AUDIO_GAIN, MAX_AUDIO_GAIN) : current.gain,
      muted: mix.muted !== undefined ? mix.muted : current.muted,
      pan: mix.pan !== undefined ? clamp(mix.pan, MIN_AUDIO_PAN, MAX_AUDIO_PAN) : current.pan,
    };
    this.mixByParticipant.set(participantIdentity, updated);

    for (const chain of this.chains.values()) {
      if (chain.participantIdentity === participantIdentity) {
        this.applyGainToChain(chain);
        this.applyPanToChain(chain);
      }
    }
  }

  attach(
    trackId: string,
    participantIdentity: string,
    track: LiveKitRemoteAudioTrackLike,
  ): void {
    if (this.chains.has(trackId)) {
      this.detach(trackId);
    }

    if (!this.audioContext) {
      this.audioContext = this.audioContextFactory();
    }

    const gainNode = this.audioContext.createGain();
    const shouldCreatePanner =
      this.enableSpatialAudio ||
      this.mixByParticipant.get(participantIdentity)?.pan !== undefined;
    const pannerNode =
      shouldCreatePanner && typeof this.audioContext.createStereoPanner === "function"
        ? this.audioContext.createStereoPanner()
        : null;

    const plugins: WebAudioNodeLike[] = pannerNode ? [gainNode, pannerNode] : [gainNode];
    if (pannerNode) {
      gainNode.connect(pannerNode);
    }

    const chain: RemoteTrackAudioChain = {
      trackId,
      participantIdentity,
      track,
      gainNode,
      pannerNode,
    };
    this.applyGainToChain(chain);
    this.applyPanToChain(chain);
    track.setWebAudioPlugins?.(plugins);
    this.chains.set(trackId, chain);
  }

  detach(trackId: string): boolean {
    const chain = this.chains.get(trackId);
    if (!chain) return false;
    this.chains.delete(trackId);
    chain.track.setWebAudioPlugins?.([]);
    chain.gainNode.disconnect();
    if (chain.pannerNode) {
      chain.pannerNode.disconnect();
    }
    return true;
  }

  detachAll(): number {
    const ids = Array.from(this.chains.keys());
    let detached = 0;
    for (const id of ids) {
      if (this.detach(id)) detached += 1;
    }
    return detached;
  }

  private applyGainToChain(chain: RemoteTrackAudioChain): void {
    const mix = this.mixByParticipant.get(chain.participantIdentity);
    const effectiveGain =
      this.globalDeafened || mix?.muted === true
        ? 0
        : clamp(mix?.gain ?? 1, MIN_AUDIO_GAIN, MAX_AUDIO_GAIN);
    chain.gainNode.gain.value = effectiveGain;
  }

  private applyPanToChain(chain: RemoteTrackAudioChain): void {
    if (!chain.pannerNode) return;
    const pan = clamp(this.mixByParticipant.get(chain.participantIdentity)?.pan ?? 0, MIN_AUDIO_PAN, MAX_AUDIO_PAN);
    if (chain.pannerNode.pan) {
      chain.pannerNode.pan.value = pan;
    } else if (chain.pannerNode.positionX) {
      chain.pannerNode.positionX.value = pan;
    }
  }
}

/**
 * LiveKit JS SDK implementation of `WebVoiceTransport`.
 */
export class LiveKitWebVoiceTransport implements WebVoiceTransport {
  private readonly roomFactory: LiveKitRoomFactory;
  private readonly baseRoomOptions: Partial<LiveKitRoomOptions>;
  private readonly audioContextFactory: () => WebAudioContextLike;
  private readonly mixer: RemoteTrackAudioMixer;
  private readonly onQoSUpdate?: (snapshot: MediaQoSSnapshot) => void;
  private readonly onTimingUpdate?: (timing: LiveKitTransportTiming) => void;
  private readonly qosPollIntervalMs: number;
  private readonly now: () => Date;

  private readonly listeners = new Set<(snapshot: WebVoiceSessionSnapshot) => void>();
  private readonly extendedListeners = new Set<(snapshot: LiveKitExtendedSnapshot) => void>();
  private readonly videoTrackListeners = new Set<() => void>();
  private readonly splitStreamListeners = new Set<(state: SplitStreamRoomState) => void>();
  private readonly subscribedTracks = new Map<string, LiveKitTrackLike>();
  private readonly localTracks = new Set<LiveKitLocalAudioTrackLike>();
  private readonly remoteVideoPublications = new Map<string, RemoteVideoPublicationRecord>();
  private readonly remoteStreamAudioRecords = new Map<string, RemoteStreamAudioRecord>();
  private readonly desiredSubscribedVideoSids = new Set<string>();
  private readonly streamAudioMixByKey = new Map<string, StreamAudioMixSettings>();
  private readonly whipParticipantIdentities = new Set<string>();
  private readonly boundHandlers: Array<{ event: string; handler: LiveKitEventHandler }> = [];
  private readonly streamBoundHandlers: Array<{ event: string; handler: LiveKitEventHandler }> = [];
  private readonly pendingTextStreamHandlers = new Map<
    string,
    (reader: LiveKitTextStreamReaderLike, participantInfo: { identity: string }) => void | Promise<void>
  >();

  private streamAudioContext: WebAudioContextLike | null = null;
  private isScreenSharing = false;
  private screenShareRoomScope: MediaRoomScope | null = null;
  private autoWatchLive = false;
  private room: LiveKitRoomLike | null = null;
  private streamRoom: LiveKitRoomLike | null = null;
  private prewarmRoom: LiveKitRoomLike | null = null;
  private lastPrewarmOrigin: string | null = null;
  private activeVoiceOrigin: string | null = null;
  private activeStreamOrigin: string | null = null;
  private streamConnectGeneration = 0;
  private splitStreamState: SplitStreamRoomState = {
    status: "disconnected",
    channel_id: null,
    room_name: null,
    stream_node_id: null,
    stream_node_region: null,
    role: null,
    error_message: null,
  };
  private transportTiming: LiveKitTransportTiming = {};
  private keyProvider: ExternalE2EEKeyProviderLike | null = null;
  private e2eeConfig: E2EEConfig | null;
  private e2eeMeta: ValidatedE2EEMetadata = {
    enabled: false,
    mode: "none",
    keyDerivation: null,
    keyIndex: 0,
    ratchetWindowSize: DEFAULT_RATCHET_WINDOW_SIZE,
    failureTolerance: DEFAULT_FAILURE_TOLERANCE,
  };

  private snapshot: WebVoiceSessionSnapshot = {
    connection_state: { status: "disconnected" },
    channel_id: null,
    room_name: null,
    identity: null,
    display_name: null,
    is_muted: false,
    is_deafened: false,
    transmit_mode: "vad",
    is_ptt_pressed: false,
  };
  private isRecording = false;
  private rawActiveSpeakerIdentities: string[] = [];
  private activeSpeakerIdentities: string[] = [];
  private connectionQuality: MediaConnectionQuality = "unknown";
  private duplicateIdentityKicked = false;
  private isChannelUplinkPaused = false;
  private loopbackMode: "off" | "local" | "server" = "off";
  private isServerMuted = false;
  private isServerDeafened = false;
  private isProcessorActive = true;
  private isGateOpen = false;
  private audioQuality: AudioQualitySettings = { ...DEFAULT_AUDIO_QUALITY_SETTINGS };
  private roomCeiling = MAX_OPUS_BITRATE_BPS;
  private musicRoom = false;
  private publishedBps = DEFAULT_VOICE_BITRATE_BPS;
  private uplink?: MicrophoneUplink;
  private micWrite?: Promise<void>;
  private micRevision = 0;
  private qosInFlight?: Promise<MediaQoSSnapshot>;
  private selectedInputDeviceId: string | null = null;
  private qosTimer: ReturnType<typeof setInterval> | null = null;
  private connectGeneration = 0;
  private switchPhase: TransportSwitchPhase = "idle";
  private switchTargetChannelId: string | null = null;

  constructor(options: LiveKitWebVoiceTransportOptions) {
    this.roomFactory = options.roomFactory;
    this.baseRoomOptions = options.roomOptions ?? {};
    this.audioContextFactory =
      options.audioContextFactory ??
      (() => {
        const AudioCtx = (
          globalThis as { AudioContext?: new () => WebAudioContextLike }
        ).AudioContext;
        if (typeof AudioCtx !== "function") {
          throw new Error("AudioContext is not available; pass audioContextFactory");
        }
        return new AudioCtx();
      });
    this.mixer = new RemoteTrackAudioMixer({
      audioContextFactory: options.audioContextFactory,
      enableSpatialAudio: options.enableSpatialAudio,
    });
    this.e2eeConfig = options.e2ee ?? null;
    if (this.e2eeConfig) {
      this.e2eeMeta = validateE2EEConfig(this.e2eeConfig);
    }
    this.onQoSUpdate = options.onQoSUpdate;
    this.onTimingUpdate = options.onTimingUpdate;
    this.qosPollIntervalMs = options.qosPollIntervalMs ?? 0;
    this.now = options.now ?? (() => new Date());
  }

  get mixerInstance(): RemoteTrackAudioMixer {
    return this.mixer;
  }

  get duplicateIdentityDetected(): boolean {
    return this.duplicateIdentityKicked;
  }

  shouldReconnect(): boolean {
    return !this.duplicateIdentityKicked;
  }

  getSnapshot(): WebVoiceSessionSnapshot {
    return {
      ...this.snapshot,
      connection_state: { ...this.snapshot.connection_state },
    };
  }

  isLocalSpeaking(): boolean {
    return resolveLocalSpeakingState({
      connectionStatus: this.snapshot.connection_state.status,
      isMicrophoneEnabled: !this.snapshot.is_muted,
      isChannelUplinkPaused: this.isChannelUplinkPaused,
      loopbackMode: this.loopbackMode,
      isLocallyMuted: this.snapshot.is_muted,
      isLocallyDeafened: this.snapshot.is_deafened,
      isServerMuted: this.isServerMuted,
      isServerDeafened: this.isServerDeafened,
      transmitMode: this.snapshot.transmit_mode,
      isPttActive: this.snapshot.is_ptt_pressed,
      isProcessorActive: this.isProcessorActive,
      isGateOpen: this.isGateOpen,
    });
  }

  /**
   * Updates post-VAD / post-PTT speaking gate inputs and recomputes the
   * filtered `active_speaker_identities` list. Lagged server
   * `activeSpeakersChanged` entries for the local identity are never allowed
   * to keep the local talking indicator lit when the gate is closed.
   */
  setLocalAudioGateState(params: {
    isGateOpen?: boolean;
    isProcessorActive?: boolean;
    isChannelUplinkPaused?: boolean;
    loopbackMode?: "off" | "local" | "server";
    isServerMuted?: boolean;
    isServerDeafened?: boolean;
    transmitMode?: WebTransmitMode;
    isPttPressed?: boolean;
  }): boolean {
    const prevSpeaking = this.isLocalSpeaking();
    const prevSpeakers = this.activeSpeakerIdentities.join("\0");

    if (params.isGateOpen !== undefined) this.isGateOpen = params.isGateOpen;
    if (params.isProcessorActive !== undefined) this.isProcessorActive = params.isProcessorActive;
    if (params.isChannelUplinkPaused !== undefined) {
      this.isChannelUplinkPaused = params.isChannelUplinkPaused;
    }
    if (params.loopbackMode !== undefined) this.loopbackMode = params.loopbackMode;
    if (params.isServerMuted !== undefined) this.isServerMuted = params.isServerMuted;
    if (params.isServerDeafened !== undefined) this.isServerDeafened = params.isServerDeafened;
    if (params.transmitMode !== undefined || params.isPttPressed !== undefined) {
      this.snapshot = {
        ...this.snapshot,
        transmit_mode: params.transmitMode ?? this.snapshot.transmit_mode,
        is_ptt_pressed: params.isPttPressed ?? this.snapshot.is_ptt_pressed,
      };
    }

    this.syncActiveSpeakers();
    const nextSpeaking = this.isLocalSpeaking();
    if (nextSpeaking !== prevSpeaking || this.activeSpeakerIdentities.join("\0") !== prevSpeakers) {
      this.emit();
    }
    return nextSpeaking;
  }

  getExtendedSnapshot(): LiveKitExtendedSnapshot {
    this.syncActiveSpeakers();
    return {
      ...this.getSnapshot(),
      is_recording: this.isRecording,
      is_local_speaking: this.isLocalSpeaking(),
      active_speaker_identities: [...this.activeSpeakerIdentities],
      connection_quality: this.connectionQuality,
      duplicate_identity_kicked: this.duplicateIdentityKicked,
      e2ee_enabled: this.e2eeMeta.enabled,
      e2ee_key_derivation: this.e2eeMeta.keyDerivation,
      is_screen_sharing: this.isScreenSharing,
      is_stream_room_split: this.isStreamRoomSplit(),
      split_stream_status: this.splitStreamState.status,
      switch_phase: this.switchPhase,
      switch_target_channel_id: this.switchTargetChannelId,
    };
  }

  isStreamRoomSplit(): boolean {
    return this.streamRoom !== null && this.splitStreamState.status === "connected";
  }

  getActiveVoiceOrigin(): string | null {
    return this.activeVoiceOrigin;
  }

  getActiveStreamOrigin(): string | null {
    return this.activeStreamOrigin;
  }

  getSplitStreamRoomState(): SplitStreamRoomState {
    return { ...this.splitStreamState };
  }

  subscribeSplitStreamState(listener: (state: SplitStreamRoomState) => void): () => void {
    this.splitStreamListeners.add(listener);
    return () => {
      this.splitStreamListeners.delete(listener);
    };
  }

  /**
   * Returns `true` only when the active voice room origin matches the target URL's origin.
   * Cross-node channel switches MUST use cold teardown and never warm-reuse an old Room.
   */
  canWarmSwitchToOrigin(targetUrl: string | null | undefined): boolean {
    const nextOrigin = extractMediaOrigin(targetUrl);
    if (!this.activeVoiceOrigin || !nextOrigin) return false;
    return this.activeVoiceOrigin === nextOrigin;
  }

  /**
   * Connects an isolated secondary `livekit-client` `Room` on Node B for split Live-Stream
   * viewing/broadcasting. Enforces `{ autoSubscribe: false }` and **zero microphone capture**.
   */
  async connectStreamRoom(params: SplitStreamRoomConnectParams): Promise<void> {
    const generation = ++this.streamConnectGeneration;
    const prevStreamRoom = this.detachStreamRoom();
    if (prevStreamRoom) {
      await prevStreamRoom.disconnect(true).catch(() => undefined);
      if (generation !== this.streamConnectGeneration) {
        return;
      }
    }

    const nextOrigin = extractMediaOrigin(params.url);
    const streamRoomOptions = buildLiveKitRoomOptions({
      ...this.baseRoomOptions,
      // Explicitly omit encryption so Node B split rooms stay isolated from Voice SFrame keys.
      encryption: undefined,
    });
    const room = this.roomFactory.createRoom(streamRoomOptions);
    this.streamRoom = room;
    this.activeStreamOrigin = nextOrigin;
    this.splitStreamState = {
      status: "connecting",
      channel_id: params.channel_id,
      room_name: params.room_name,
      stream_node_id: params.stream_node_id,
      stream_node_region: params.stream_node_region?.trim() || null,
      role: params.role,
      error_message: null,
    };
    this.bindStreamRoomEvents(room, generation);
    this.emitSplitStreamState();
    this.emit();

    try {
      // Strictly autoSubscribe: false and zero microphone capture on Node B.
      await room.connect(params.url, params.token, { autoSubscribe: false });
      if (generation !== this.streamConnectGeneration || this.streamRoom !== room) {
        this.fireAndForgetRoomDisconnect(room);
        return;
      }
      this.scanExistingRemotePublications(room, "stream");
      this.splitStreamState = {
        ...this.splitStreamState,
        status: "connected",
        error_message: null,
      };
      this.emitSplitStreamState();
      this.emit();
    } catch (err) {
      if (generation !== this.streamConnectGeneration || this.streamRoom !== room) {
        this.fireAndForgetRoomDisconnect(room);
        return;
      }
      this.detachStreamRoom();
      const rawMessage = err instanceof Error ? err.message : String(err);
      const redacted = redactMediaErrorMessage(rawMessage, [params.token]);
      this.splitStreamState = {
        status: "failed",
        channel_id: params.channel_id,
        room_name: params.room_name,
        stream_node_id: params.stream_node_id,
        stream_node_region: params.stream_node_region?.trim() || null,
        role: params.role,
        error_message: redacted,
      };
      this.emitSplitStreamState();
      this.emit();
      throw new Error(redacted);
    }
  }

  /**
   * Deterministically tears down the secondary Node B Live-Stream room while
   * keeping the primary Node A Voice room connected.
   */
  async disconnectStreamRoom(): Promise<void> {
    this.streamConnectGeneration += 1;
    const room = this.detachStreamRoom();
    this.splitStreamState = {
      status: "disconnected",
      channel_id: null,
      room_name: null,
      stream_node_id: null,
      stream_node_region: null,
      role: null,
      error_message: null,
    };
    this.emitSplitStreamState();
    this.emit();
    if (room) {
      await room.disconnect(true).catch(() => undefined);
    }
  }

  subscribeVideoTracks(listener: () => void): () => void {
    this.videoTrackListeners.add(listener);
    return () => {
      this.videoTrackListeners.delete(listener);
    };
  }

  getRemoteVideoTracks(): RemoteVideoTrackInfo[] {
    const out: RemoteVideoTrackInfo[] = [];
    for (const rec of this.remoteVideoPublications.values()) {
      out.push({
        trackSid: rec.trackSid,
        participantIdentity: rec.participantIdentity,
        source: rec.source,
        isSubscribed: Boolean(rec.publication.isSubscribed ?? rec.track !== null),
        track: rec.track,
      });
    }
    return out;
  }

  setAutoWatchLive(enabled: boolean): void {
    this.autoWatchLive = Boolean(enabled);
  }

  setWhipParticipantIdentities(identities: readonly string[]): void {
    this.whipParticipantIdentities.clear();
    for (const id of identities) {
      if (typeof id === "string" && id.trim().length > 0) {
        this.whipParticipantIdentities.add(id.trim());
      }
    }
    // Re-tag any already-seen video publication sources accurately.
    let changed = false;
    for (const rec of this.remoteVideoPublications.values()) {
      if (this.whipParticipantIdentities.has(rec.participantIdentity) && rec.source !== "whip") {
        rec.source = "whip";
        changed = true;
      }
    }
    if (changed) this.emitVideoTracks();
  }

  async setScreenShareEnabled(
    enabled: boolean,
    options: ScreenSharePublishOptions = {},
  ): Promise<void> {
    if (enabled) {
      const targetScope: MediaRoomScope = this.isStreamRoomSplit() ? "stream" : "primary";
      const targetRoom = targetScope === "stream" ? this.streamRoom : this.room;
      const local = targetRoom?.localParticipant;
      if (!local || typeof local.setScreenShareEnabled !== "function") {
        throw new Error("Screen sharing is unavailable in this room.");
      }
      const { captureOptions, publishOptions } = buildScreenShareCaptureOptions(options);
      // LiveKit shares room publish defaults between microphone and system audio.
      if (captureOptions.audio) {
        publishOptions.audioPreset = this.baseRoomOptions.audioPublishDefaults?.audioPreset
          ?? buildAudioPublishDefaults(this.audioQuality).audioPreset;
      }
      await local.setScreenShareEnabled(true, captureOptions, publishOptions);
      this.isScreenSharing = true;
      this.screenShareRoomScope = targetScope;
      this.emit();
      return;
    }

    const activeScope = this.screenShareRoomScope;
    const targetRoom =
      activeScope === "stream"
        ? this.streamRoom
        : activeScope === "primary"
          ? this.room
          : (this.streamRoom ?? this.room);
    const local = targetRoom?.localParticipant;
    if (local && typeof local.setScreenShareEnabled === "function") {
      await local.setScreenShareEnabled(false);
    }
    this.isScreenSharing = false;
    this.screenShareRoomScope = null;
    this.emit();
  }

  async setVideoTrackSubscribed(trackSid: string, subscribed: boolean): Promise<void> {
    const trimmed = trackSid.trim();
    if (!trimmed) return;
    if (subscribed) {
      this.desiredSubscribedVideoSids.add(trimmed);
    } else {
      this.desiredSubscribedVideoSids.delete(trimmed);
    }
    const rec = this.remoteVideoPublications.get(trimmed);
    if (rec) {
      await rec.publication.setSubscribed?.(subscribed);
      if (!subscribed) {
        rec.track = null;
      }
      // Match companion stream audio publication from the same room scope & participant.
      for (const audioRec of this.remoteStreamAudioRecords.values()) {
        if (
          audioRec.roomScope === rec.roomScope &&
          audioRec.participantIdentity === rec.participantIdentity
        ) {
          await audioRec.publication?.setSubscribed?.(subscribed);
          if (!subscribed) {
            this.detachStreamAudioNode(audioRec);
            audioRec.track = null;
          }
        }
      }
      this.emitVideoTracks();
    }
  }

  setStreamAudioMix(key: string, mix: Partial<StreamAudioMixSettings>): void {
    const current = this.streamAudioMixByKey.get(key) ?? { volume: 1, muted: false };
    const updated: StreamAudioMixSettings = {
      volume: mix.volume !== undefined ? clamp(mix.volume, MIN_AUDIO_GAIN, MAX_AUDIO_GAIN) : current.volume,
      muted: mix.muted !== undefined ? Boolean(mix.muted) : current.muted,
    };
    this.streamAudioMixByKey.set(key, updated);
    this.applyStreamAudioMixForAll();
  }

  setStreamAudioVolume(trackSidOrStreamId: string, volume: number): void {
    this.setStreamAudioMix(trackSidOrStreamId, { volume });
  }

  setStreamAudioMuted(trackSidOrStreamId: string, muted: boolean): void {
    this.setStreamAudioMix(trackSidOrStreamId, { muted });
  }

  getStreamAudioMix(trackSidOrStreamId: string): StreamAudioMixSettings {
    return this.streamAudioMixByKey.get(trackSidOrStreamId) ?? { volume: 1, muted: false };
  }

  attachVideoTrack(trackSid: string, element: HTMLMediaElement): boolean {
    const rec = this.remoteVideoPublications.get(trackSid);
    if (!rec?.track || typeof rec.track.attach !== "function") {
      return false;
    }
    rec.track.attach(element);
    return true;
  }

  detachVideoTrack(trackSid: string, element?: HTMLMediaElement): void {
    const rec = this.remoteVideoPublications.get(trackSid);
    if (!rec?.track || typeof rec.track.detach !== "function") {
      return;
    }
    if (element) {
      rec.track.detach(element);
    } else {
      rec.track.detach();
    }
  }

  async collectVideoQoS(): Promise<VideoQoSSnapshot[]> {
    const snapshots: VideoQoSSnapshot[] = [];
    for (const rec of this.remoteVideoPublications.values()) {
      const track = rec.track;
      if (!track) continue;
      let report: RTCStatsReportLike | undefined;
      if (typeof track.getRTCStatsReport === "function") {
        report = await track.getRTCStatsReport();
      }
      const snap = aggregateVideoQoSReports([report], {
        trackSid: rec.trackSid,
        now: this.now,
      });
      if ((snap.width === null || snap.height === null) && track.mediaStreamTrack?.getSettings) {
        const settings = track.mediaStreamTrack.getSettings();
        if (typeof settings.width === "number" && settings.width > 0) snap.width = settings.width;
        if (typeof settings.height === "number" && settings.height > 0) snap.height = settings.height;
        if (snap.fps === null && typeof settings.frameRate === "number" && settings.frameRate > 0) {
          snap.fps = Math.round(settings.frameRate);
        }
      }
      snapshots.push(snap);
    }
    return snapshots;
  }

  subscribe(listener: (snapshot: WebVoiceSessionSnapshot) => void): () => void {
    this.listeners.add(listener);
    return () => {
      this.listeners.delete(listener);
    };
  }

  subscribeExtended(listener: (snapshot: LiveKitExtendedSnapshot) => void): () => void {
    this.extendedListeners.add(listener);
    return () => {
      this.extendedListeners.delete(listener);
    };
  }

  getAudioQuality(): AudioQualitySettings {
    return { ...this.audioQuality };
  }

  getAudioCaptureDefaults(): Record<string, unknown> {
    return buildAudioCaptureDefaults(this.audioQuality, this.selectedInputDeviceId);
  }

  getAudioPublishDefaults(): LiveKitAudioPublishDefaults {
    const defaults = buildAudioPublishDefaults(this.audioQuality);
    const overrides = this.baseRoomOptions.audioPublishDefaults;
    const preset = overrides?.audioPreset;
    const custom = preset && typeof preset === "object" ? preset : {};
    const limit = "maxBitrate" in custom && typeof custom.maxBitrate === "number"
      ? clampBitrateBps(custom.maxBitrate)
      : MAX_OPUS_BITRATE_BPS;
    return {
      ...defaults,
      ...overrides,
      audioPreset: {
        ...custom,
        maxBitrate: Math.min(this.roomCeiling, defaults.audioPreset.maxBitrate, limit),
      },
    };
  }

  /**
   * Updates target bitrate, Hi-Res Audio mode, voice processing, and post-VAD AGC
   * preferences dynamically. A bitrate-only update can use the active sender.
   */
  async setAudioQuality(
    partial: Partial<AudioQualitySettings>,
  ): Promise<AudioQualitySettings> {
    const prevPublish = this.getAudioPublishDefaults();
    this.audioQuality = {
      ...this.audioQuality,
      ...partial,
      targetBitrateBps: clampBitrateBps(
        partial.targetBitrateBps ?? this.audioQuality.targetBitrateBps,
      ),
      hiResAudioEnabled:
        partial.hiResAudioEnabled ?? this.audioQuality.hiResAudioEnabled,
      autoGainControlEnabled:
        partial.autoGainControlEnabled ?? this.audioQuality.autoGainControlEnabled,
      voiceProcessingEnabled:
        partial.voiceProcessingEnabled ?? this.audioQuality.voiceProcessingEnabled ?? true,
    };
    const nextPublish = this.getAudioPublishDefaults();
    const bitrateChanged = prevPublish.audioPreset.maxBitrate !== nextPublish.audioPreset.maxBitrate;
    const needsRepublish =
      prevPublish.dtx !== nextPublish.dtx ||
      prevPublish.red !== nextPublish.red ||
      prevPublish.stereo !== nextPublish.stereo ||
      prevPublish.inBandFEC !== nextPublish.inBandFEC;

    const local = this.room?.localParticipant;
    if (
      (bitrateChanged || needsRepublish) &&
      this.snapshot.connection_state.status === "connected" &&
      !this.snapshot.is_muted &&
      !this.snapshot.is_deafened &&
      typeof local?.setMicrophoneEnabled === "function"
    ) {
      const revision = ++this.micRevision;
      this.uplink?.resetFeedback();
      if (needsRepublish || !this.microphone()?.sender) {
        await local.setMicrophoneEnabled(false);
        if (revision !== this.micRevision) return this.getAudioQuality();
        await local.setMicrophoneEnabled(true, this.getAudioCaptureDefaults(), nextPublish);
      }
      if (revision === this.micRevision) await this.updateMicrophone();
    }

    return this.getAudioQuality();
  }

  setInputDeviceId(deviceId: string | null): void {
    this.selectedInputDeviceId =
      typeof deviceId === "string" && deviceId.trim().length > 0 ? deviceId.trim() : null;
  }

  getLastTimingSnapshot(): LiveKitTransportTiming {
    return { ...this.transportTiming };
  }

  /**
   * Best-effort SFU DNS/TLS/edge pre-warm using `Room.prepareConnection`.
   * Fail-closed URL validation rejects userinfo and invalid schemes.
   * Never throws and never logs URL query strings or tokens.
   */
  async prepareConnection(url: string, token?: string): Promise<void> {
    const safeUrl = validateLiveKitPrewarmUrl(url);
    if (!safeUrl) {
      return;
    }
    const nextOrigin = extractMediaOrigin(safeUrl);
    if (nextOrigin && this.lastPrewarmOrigin && this.lastPrewarmOrigin !== nextOrigin) {
      this.prewarmRoom = null;
    }
    const safeToken =
      typeof token === "string" && token.trim().length > 0 ? token.trim() : undefined;
    const startMs = performance.now();
    try {
      const canReuseActiveRoom =
        this.room &&
        typeof this.room.prepareConnection === "function" &&
        this.activeVoiceOrigin !== null &&
        nextOrigin === this.activeVoiceOrigin;
      let target: LiveKitRoomLike | null = canReuseActiveRoom
        ? this.room
        : this.prewarmRoom;
      if (!target) {
        target = this.roomFactory.createRoom(buildLiveKitRoomOptions(this.baseRoomOptions));
        this.prewarmRoom = target;
      }
      this.lastPrewarmOrigin = nextOrigin;
      if (typeof target.prepareConnection !== "function") {
        return;
      }
      if (safeToken !== undefined) {
        await target.prepareConnection(safeUrl, safeToken);
      } else {
        await target.prepareConnection(safeUrl);
      }
      this.transportTiming = {
        ...this.transportTiming,
        prewarmMs: Math.max(0, Math.round(performance.now() - startMs)),
      };
      this.onTimingUpdate?.(this.getLastTimingSnapshot());
    } catch {
      // Best-effort pre-warm never throws or logs secret-bearing URLs/tokens.
    }
  }

  async connect(params: WebVoiceJoinParams): Promise<void> {
    const generation = ++this.connectGeneration;
    const nextOrigin = extractMediaOrigin(params.url);
    const prevOrigin = this.activeVoiceOrigin;
    const isCrossNodeSwitch = Boolean(prevOrigin && nextOrigin && prevOrigin !== nextOrigin);
    if (this.lastPrewarmOrigin && nextOrigin && this.lastPrewarmOrigin !== nextOrigin) {
      this.prewarmRoom = null;
      this.lastPrewarmOrigin = null;
    } else {
      this.prewarmRoom = null;
      this.lastPrewarmOrigin = null;
    }
    this.transportTiming = {
      ...(typeof this.transportTiming.prewarmMs === "number"
        ? { prewarmMs: this.transportTiming.prewarmMs }
        : {}),
    };

    // Always tear down any secondary split Live-Stream room before switching/joining.
    this.streamConnectGeneration += 1;
    const oldStreamRoom = this.detachStreamRoom();
    this.splitStreamState = {
      status: "disconnected",
      channel_id: null,
      room_name: null,
      stream_node_id: null,
      stream_node_region: null,
      role: null,
      error_message: null,
    };
    this.emitSplitStreamState();

    // Detach any existing primary room. On cross-node switches (origin change),
    // perform cold teardown and await disconnect before opening the new Room.
    const oldRoom = this.detachActiveRoom();
    if (isCrossNodeSwitch) {
      if (oldStreamRoom) {
        await oldStreamRoom.disconnect(true).catch(() => undefined);
      }
      if (oldRoom) {
        await oldRoom.disconnect(true).catch(() => undefined);
      }
      if (generation !== this.connectGeneration) {
        return;
      }
    } else {
      if (oldStreamRoom) {
        this.fireAndForgetRoomDisconnect(oldStreamRoom);
      }
      if (oldRoom) {
        this.fireAndForgetRoomDisconnect(oldRoom);
      }
    }

    this.activeVoiceOrigin = nextOrigin;

    this.duplicateIdentityKicked = false;
    this.connectionQuality = "unknown";
    this.rawActiveSpeakerIdentities = [];
    this.activeSpeakerIdentities = [];
    this.isGateOpen = false;
    this.isRecording = false;
    this.switchPhase = "connecting_media";
    this.switchTargetChannelId = params.channel_id;

    this.roomCeiling = roomBitrateCeiling(params);
    this.musicRoom = (params.audio_preset?.profile ?? params.audio_profile) === "music_hifi";
    const audioPublishDefaults = this.getAudioPublishDefaults();
    this.publishedBps = audioPublishDefaults.audioPreset.maxBitrate;
    const roomOptions = buildLiveKitRoomOptions({
      ...this.baseRoomOptions,
      audioCaptureDefaults: {
        ...this.getAudioCaptureDefaults(),
        ...(this.baseRoomOptions.audioCaptureDefaults ?? {}),
        autoGainControl: false,
      },
      audioPublishDefaults,
    });

    // Enforce strict E2EE key provider isolation: never reuse a keyProvider across rooms.
    this.keyProvider = null;
    let localKeyProvider: ExternalE2EEKeyProviderLike | null = null;
    if (this.e2eeConfig && this.e2eeConfig.mode !== "none") {
      this.e2eeMeta = validateE2EEConfig(this.e2eeConfig);
      if (this.roomFactory.createKeyProvider) {
        localKeyProvider = this.roomFactory.createKeyProvider({
          sharedKey: this.e2eeConfig.mode === "sframe_shared_key",
          ratchetSalt: this.e2eeConfig.ratchetSalt,
          ratchetWindowSize: this.e2eeMeta.ratchetWindowSize,
          failureTolerance: this.e2eeMeta.failureTolerance,
        });
      }
      const worker =
        this.e2eeConfig.workerFactory?.() ?? this.roomFactory.createE2EEWorker?.();
      if (!localKeyProvider || !worker) {
        this.e2eeMeta = { ...this.e2eeMeta, enabled: false, keyDerivation: null };
        this.switchPhase = "failed";
        this.emit();
        throw new Error(
          "E2EE requires both an ExternalE2EEKeyProvider and an e2ee-worker instance",
        );
      }
      this.keyProvider = localKeyProvider;
      roomOptions.encryption = {
        keyProvider: localKeyProvider,
        worker,
      };
    }

    const room = this.roomFactory.createRoom(roomOptions);
    this.room = room;
    this.bindRoomEvents(room, generation);
    if (typeof room.registerTextStreamHandler === "function") {
      for (const [topic, handler] of this.pendingTextStreamHandlers.entries()) {
        room.registerTextStreamHandler(topic, handler);
      }
    }

    this.snapshot = {
      ...this.snapshot,
      connection_state: { status: "connecting", room_name: params.room_name },
      channel_id: params.channel_id,
      room_name: params.room_name,
      identity: params.identity,
      display_name: params.display_name,
    };
    this.emit();

    try {
      if (
        this.e2eeConfig &&
        this.e2eeMeta.enabled &&
        localKeyProvider &&
        this.e2eeConfig.key !== undefined
      ) {
        await localKeyProvider.setKey(this.e2eeConfig.key, undefined, this.e2eeMeta.keyIndex);
        if (generation !== this.connectGeneration || this.room !== room) {
          this.fireAndForgetRoomDisconnect(room);
          return;
        }
        await room.setE2EEEnabled?.(true);
        if (generation !== this.connectGeneration || this.room !== room) {
          this.fireAndForgetRoomDisconnect(room);
          return;
        }
      }
      // Always join with autoSubscribe: false so video tracks stay unsubscribed
      // until explicitly watched; audio voice tracks are subscribed selectively.
      const roomConnectStartMs = performance.now();
      await room.connect(params.url, params.token, { autoSubscribe: false });
      if (generation !== this.connectGeneration || this.room !== room) {
        this.fireAndForgetRoomDisconnect(room);
        return;
      }
      this.transportTiming = {
        ...this.transportTiming,
        roomConnectMs: Math.max(0, Math.round(performance.now() - roomConnectStartMs)),
      };
      this.onTimingUpdate?.(this.getLastTimingSnapshot());
      this.isRecording = Boolean(room.isRecording);
      this.switchPhase = "finalizing";
      this.snapshot = {
        ...this.snapshot,
        connection_state: { status: "connected", room_name: params.room_name },
      };
      this.startQoSPolling(room, generation);
      this.switchPhase = "ready";
      this.switchTargetChannelId = null;
      this.emit();
    } catch (err) {
      if (generation !== this.connectGeneration || this.room !== room) {
        this.fireAndForgetRoomDisconnect(room);
        return;
      }
      this.detachActiveRoom();
      this.activeVoiceOrigin = null;
      this.e2eeMeta = { ...this.e2eeMeta, enabled: false };
      this.switchPhase = "failed";
      this.switchTargetChannelId = params.channel_id;
      const rawMessage = err instanceof Error ? err.message : String(err);
      const message = redactMediaErrorMessage(rawMessage, [params.token]);
      this.snapshot = {
        ...this.snapshot,
        connection_state: { status: "failed", message },
      };
      this.emit();
      throw err;
    }
  }

  async disconnect(options?: { preserveE2EE?: boolean }): Promise<void> {
    this.connectGeneration += 1;
    this.streamConnectGeneration += 1;
    this.prewarmRoom = null;
    this.lastPrewarmOrigin = null;
    this.activeVoiceOrigin = null;
    const streamRoom = this.detachStreamRoom();
    const room = this.detachActiveRoom();
    this.splitStreamState = {
      status: "disconnected",
      channel_id: null,
      room_name: null,
      stream_node_id: null,
      stream_node_region: null,
      role: null,
      error_message: null,
    };
    if (!options?.preserveE2EE) {
      this.clearE2EEState();
    } else {
      this.e2eeMeta = { ...this.e2eeMeta, enabled: false };
    }
    if (streamRoom) {
      await streamRoom.disconnect(true).catch(() => undefined);
    }
    if (room) {
      await room.disconnect(true);
    }
    this.isRecording = false;
    this.rawActiveSpeakerIdentities = [];
    this.activeSpeakerIdentities = [];
    this.isGateOpen = false;
    this.switchPhase = "idle";
    this.switchTargetChannelId = null;
    this.snapshot = {
      ...this.snapshot,
      connection_state: { status: "disconnected" },
      channel_id: null,
      room_name: null,
    };
    this.emitSplitStreamState();
    this.emit();
  }

  async setMuted(muted: boolean): Promise<void> {
    const revision = ++this.micRevision;
    this.uplink?.resetFeedback();
    this.snapshot = { ...this.snapshot, is_muted: muted };
    if (muted) {
      this.isGateOpen = false;
    }
    this.syncActiveSpeakers();
    if (!muted && typeof this.room?.localParticipant?.setMicrophoneEnabled === "function") {
      const micStartMs = performance.now();
      await this.room.localParticipant.setMicrophoneEnabled(true, undefined, this.getAudioPublishDefaults());
      if (revision !== this.micRevision) return;
      await this.updateMicrophone();
      if (revision !== this.micRevision) return;
      this.transportTiming = {
        ...this.transportTiming,
        micPublishMs: Math.max(0, Math.round(performance.now() - micStartMs)),
      };
      this.onTimingUpdate?.(this.getLastTimingSnapshot());
    } else {
      await this.room?.localParticipant?.setMicrophoneEnabled?.(!muted);
    }
    this.emit();
  }

  async setDeafened(deafened: boolean): Promise<void> {
    ++this.micRevision;
    this.uplink?.resetFeedback();
    this.snapshot = {
      ...this.snapshot,
      is_deafened: deafened,
      is_muted: deafened ? true : this.snapshot.is_muted,
    };
    if (deafened) {
      this.isGateOpen = false;
    }
    this.syncActiveSpeakers();
    this.mixer.setGlobalDeafened(deafened);
    this.applyStreamAudioMixForAll();
    if (deafened) {
      await this.room?.localParticipant?.setMicrophoneEnabled?.(false);
    }
    this.emit();
  }

  async setE2EEKey(config: E2EEConfig): Promise<ValidatedE2EEMetadata> {
    const meta = validateE2EEConfig(config);
    this.e2eeConfig = config;
    this.e2eeMeta = meta;
    if (!meta.enabled) {
      await this.room?.setE2EEEnabled?.(false);
      this.emit();
      return meta;
    }
    if (this.keyProvider && config.key !== undefined) {
      await this.keyProvider.setKey(config.key, undefined, meta.keyIndex);
      await this.room?.setE2EEEnabled?.(true);
    }
    this.emit();
    return meta;
  }

  setParticipantAudioMix(participantIdentity: string, mix: Partial<WebAudioMixSettings>): void {
    this.mixer.setParticipantMix(participantIdentity, mix);
  }

  async setLocalAudioProcessor(processor: unknown): Promise<void> {
    for (const track of this.localTracks) {
      await track.setProcessor?.(processor);
    }
  }

  setAudioContext(audioContext: WebAudioContextLike): void {
    for (const track of this.localTracks) {
      track.setAudioContext?.(audioContext);
    }
  }

  private microphone(): LiveKitLocalAudioTrackLike | undefined {
    if (this.snapshot.connection_state.status !== "connected" ||
        this.snapshot.is_muted || this.snapshot.is_deafened || this.isChannelUplinkPaused ||
        this.isServerMuted || this.isServerDeafened || this.loopbackMode !== "off") return;
    const pubs = this.room?.localParticipant?.audioTrackPublications;
    if (!pubs) return;
    for (const pub of pubs.values()) {
      const track = pub.track;
      if (track?.kind === "audio" && (pub.source ?? track.source) === "microphone" &&
          !pub.isMuted && !track.isMuted) return track;
    }
  }

  private async updateMicrophone(report?: RTCStatsReportLike): Promise<void> {
    const sender = this.microphone()?.sender;
    if (!sender?.getParameters || !sender.setParameters) return;
    // A preference edit can land while a QoS write is awaiting WebRTC.
    // Only start a fresh getParameters transaction for the latest intent.
    const revision = this.micRevision;
    while (this.micWrite && this.uplink?.sender === sender) {
      await this.micWrite;
      if (revision !== this.micRevision || this.microphone()?.sender !== sender) return;
    }
    if (this.uplink?.sender !== sender) {
      this.uplink = new MicrophoneUplink(sender, this.publishedBps);
    }
    const publish = this.getAudioPublishDefaults();
    const speech = !this.musicRoom && !this.audioQuality.hiResAudioEnabled && !publish.forceStereo;
    const write = this.uplink.update(publish.audioPreset.maxBitrate, speech, report).catch(() => {
      // Optional WebRTC control. An unsupported or renegotiating sender must
      // never interrupt the call, trigger a republish or hide the QoS snapshot.
    });
    this.micWrite = write;
    await write;
    if (this.micWrite === write) this.micWrite = undefined;
  }

  collectMediaQoS(): Promise<MediaQoSSnapshot> {
    // A manual refresh and the periodic poll can overlap on a slow device.
    if (this.qosInFlight) return this.qosInFlight;
    const request = this.readMediaQoS().finally(() => {
      if (this.qosInFlight === request) this.qosInFlight = undefined;
    });
    this.qosInFlight = request;
    return request;
  }

  private async readMediaQoS(): Promise<MediaQoSSnapshot> {
    const room = this.room;
    const generation = this.connectGeneration;
    const revision = this.micRevision;
    const mic = this.microphone();
    const sender = mic?.sender;
    const tracks = new Set<LiveKitTrackLike>([
      ...this.subscribedTracks.values(),
      ...this.localTracks.values(),
    ]);
    const localPubs = room?.localParticipant?.audioTrackPublications;
    if (localPubs) {
      for (const pub of localPubs.values()) {
        if (pub.track) tracks.add(pub.track);
      }
    }

    const sources = Array.from(tracks);
    const reports = await Promise.all(sources.map(async (track) => {
      try {
        return await track.getRTCStatsReport?.();
      } catch {
        return undefined; // Tracks can disappear during a poll.
      }
    }));
    if (mic && sender && revision === this.micRevision && mic === this.microphone() &&
        mic.sender === sender) {
      await this.updateMicrophone(reports[sources.indexOf(mic)]);
    }

    const snapshot = aggregateRtcStatsReports(reports, {
      connectionQuality: this.connectionQuality,
      now: this.now,
    });
    if (this.room === room && this.connectGeneration === generation) {
      this.onQoSUpdate?.(snapshot);
    }
    return snapshot;
  }

  async sendText(
    topic: string,
    text: string,
    options: { destinationIdentities?: string[] } = {},
  ): Promise<void> {
    if (!isValidMumboTopic(topic)) {
      throw new Error(`invalid Mumbo topic: ${topic}`);
    }
    if (byteLengthOfText(text) > MUMBO_STREAM_LIMITS.maxTextBytes) {
      throw new Error(`text payload exceeds maxTextBytes (${MUMBO_STREAM_LIMITS.maxTextBytes})`);
    }
    const local = this.room?.localParticipant;
    if (!local || typeof local.sendText !== "function") {
      throw new Error("LiveKit room is not connected or does not support sendText");
    }
    await local.sendText(text, {
      topic,
      destinationIdentities: options.destinationIdentities,
    });
  }

  async sendChatMessage(
    payload: MumboTextMessagePayload,
    options: { destinationIdentities?: string[] } = {},
  ): Promise<void> {
    if (payload.version !== MUMBO_STREAM_LIMITS.payloadVersion) {
      throw new Error(`unsupported payload version: ${String(payload.version)}`);
    }
    await this.sendText(MUMBO_REALTIME_TOPICS.textChat, JSON.stringify(payload), options);
  }

  registerTextStreamHandler(
    topic: string,
    handler: (reader: LiveKitTextStreamReaderLike, participantInfo: { identity: string }) => void | Promise<void>,
  ): () => void {
    if (!isValidMumboTopic(topic)) {
      throw new Error(`invalid Mumbo topic: ${topic}`);
    }
    this.pendingTextStreamHandlers.set(topic, handler);
    const room = this.room;
    if (room && typeof room.registerTextStreamHandler === "function") {
      room.registerTextStreamHandler(topic, handler);
    }
    return () => {
      const isActiveHandler = this.pendingTextStreamHandlers.get(topic) === handler;
      if (isActiveHandler) {
        this.pendingTextStreamHandlers.delete(topic);
      }
      if (room && room !== this.room) {
        room.unregisterTextStreamHandler?.(topic);
      }
      if (isActiveHandler) {
        this.room?.unregisterTextStreamHandler?.(topic);
      }
    };
  }

  async sendFile(
    topic: string,
    file: { size: number } | Blob | Uint8Array,
    options: { destinationIdentities?: string[] } = {},
  ): Promise<void> {
    if (!isValidMumboTopic(topic)) {
      throw new Error(`invalid Mumbo topic: ${topic}`);
    }
    const size = file instanceof Uint8Array ? file.byteLength : file.size;
    if (size > MUMBO_STREAM_LIMITS.maxByteStreamBytes) {
      throw new Error(
        `file payload exceeds maxByteStreamBytes (${MUMBO_STREAM_LIMITS.maxByteStreamBytes})`,
      );
    }
    const local = this.room?.localParticipant;
    if (!local || typeof local.sendFile !== "function") {
      throw new Error("LiveKit room is not connected or does not support sendFile");
    }
    await local.sendFile(file, {
      topic,
      destinationIdentities: options.destinationIdentities,
    });
  }

  registerByteStreamHandler(
    topic: string,
    handler: (reader: LiveKitByteStreamReaderLike, participantInfo: { identity: string }) => void | Promise<void>,
  ): () => void {
    if (!isValidMumboTopic(topic)) {
      throw new Error(`invalid Mumbo topic: ${topic}`);
    }
    const room = this.room;
    if (!room || typeof room.registerByteStreamHandler !== "function") {
      throw new Error("LiveKit room is not connected or does not support byte streams");
    }
    room.registerByteStreamHandler(topic, handler);
    return () => {
      room.unregisterByteStreamHandler?.(topic);
    };
  }

  private bindRoomEvents(room: LiveKitRoomLike, generation: number): void {
    const on = (event: string, handler: LiveKitEventHandler): void => {
      const guarded: LiveKitEventHandler = (...args) => {
        if (this.room !== room || this.connectGeneration !== generation) {
          return;
        }
        handler(...args);
      };
      room.on(event, guarded);
      this.boundHandlers.push({ event, handler: guarded });
    };

    on("connected", () => {
      this.isRecording = Boolean(room.isRecording);
      this.scanExistingRemotePublications(room, "primary");
      if (this.snapshot.room_name) {
        this.snapshot = {
          ...this.snapshot,
          connection_state: { status: "connected", room_name: this.snapshot.room_name },
        };
      }
      this.emit();
    });

    on("reconnecting", () => {
      if (this.duplicateIdentityKicked) return;
      ++this.micRevision;
      this.qosInFlight = undefined;
      this.uplink?.resetFeedback();
      if (this.snapshot.room_name) {
        this.snapshot = {
          ...this.snapshot,
          connection_state: { status: "connecting", room_name: this.snapshot.room_name },
        };
        this.emit();
      }
    });

    on("reconnected", () => {
      if (this.duplicateIdentityKicked) return;
      this.isRecording = Boolean(room.isRecording);
      this.scanExistingRemotePublications(room, "primary");
      if (this.snapshot.room_name) {
        this.snapshot = {
          ...this.snapshot,
          connection_state: { status: "connected", room_name: this.snapshot.room_name },
        };
        this.emit();
      }
    });

    on("disconnected", (reason) => {
      const duplicate = isDuplicateIdentityReason(reason);
      this.streamConnectGeneration += 1;
      const staleStream = this.detachStreamRoom();
      if (staleStream) {
        this.fireAndForgetRoomDisconnect(staleStream);
      }
      this.splitStreamState = {
        status: "disconnected",
        channel_id: null,
        room_name: null,
        stream_node_id: null,
        stream_node_region: null,
        role: null,
        error_message: null,
      };
      this.activeVoiceOrigin = null;
      this.cleanupRoomResources();
      this.isRecording = false;
      this.isScreenSharing = false;
      this.screenShareRoomScope = null;
      this.rawActiveSpeakerIdentities = [];
      this.activeSpeakerIdentities = [];
      this.isGateOpen = false;
      if (duplicate) {
        this.duplicateIdentityKicked = true;
        this.switchPhase = "failed";
        this.switchTargetChannelId = null;
        this.snapshot = {
          ...this.snapshot,
          connection_state: {
            status: "failed",
            message: "Disconnected: duplicate identity",
          },
          channel_id: null,
          room_name: null,
        };
      } else {
        this.switchPhase = "idle";
        this.switchTargetChannelId = null;
        this.snapshot = {
          ...this.snapshot,
          connection_state: { status: "disconnected" },
          channel_id: null,
          room_name: null,
        };
      }
      this.emitSplitStreamState();
      this.emit();
    });

    on("recordingStatusChanged", (isRecording) => {
      this.isRecording = Boolean(isRecording);
      this.emit();
    });

    on("activeSpeakersChanged", (speakers) => {
      if (Array.isArray(speakers)) {
        this.rawActiveSpeakerIdentities = speakers
          .map((s) => (s && typeof s === "object" && "identity" in s ? String((s as { identity: unknown }).identity) : ""))
          .filter((id) => id.length > 0);
        this.syncActiveSpeakers();
        this.emit();
      }
    });

    on("connectionQualityChanged", (quality, participant) => {
      const localId = this.snapshot.identity ?? room.localParticipant?.identity;
      const participantId =
        participant && typeof participant === "object" && "identity" in participant
          ? String((participant as { identity: unknown }).identity)
          : undefined;
      if (!participantId || !localId || participantId === localId) {
        this.connectionQuality = mapLiveKitConnectionQuality(quality);
        this.emit();
      }
    });

    on("trackPublished", (publication, participant) => {
      if (!publication || typeof publication !== "object") return;
      const pub = publication as LiveKitTrackPublicationLike;
      const participantId =
        participant && typeof participant === "object" && "identity" in participant
          ? String((participant as { identity: unknown }).identity)
          : "unknown";
      this.handleRemotePublicationDiscovered(pub, participantId, "primary");
    });

    on("trackUnpublished", (publication) => {
      if (!publication || typeof publication !== "object") return;
      const pub = publication as LiveKitTrackPublicationLike;
      const trackSid = pub.trackSid ?? pub.track?.sid;
      if (!trackSid) return;
      if (this.remoteVideoPublications.get(trackSid)?.roomScope === "primary") {
        this.remoteVideoPublications.delete(trackSid);
        this.desiredSubscribedVideoSids.delete(trackSid);
        this.emitVideoTracks();
      }
      const audioRec = this.remoteStreamAudioRecords.get(trackSid);
      if (audioRec && audioRec.roomScope === "primary") {
        this.detachStreamAudioNode(audioRec);
        this.remoteStreamAudioRecords.delete(trackSid);
      }
    });

    on("trackSubscribed", (track, publication, participant) => {
      if (!track || typeof track !== "object") return;
      const lkTrack = track as LiveKitTrackLike;
      const pub =
        publication && typeof publication === "object"
          ? (publication as LiveKitTrackPublicationLike)
          : undefined;
      const trackId =
        lkTrack.sid ??
        pub?.trackSid ??
        `track-${this.subscribedTracks.size + this.remoteVideoPublications.size + 1}`;
      const participantId =
        participant && typeof participant === "object" && "identity" in participant
          ? String((participant as { identity: unknown }).identity)
          : "unknown";
      const source = pub?.source ?? lkTrack.source;

      if (lkTrack.kind === "video") {
        // On-demand gating: immediately unsubscribe video tracks the viewer has not requested.
        if (!this.desiredSubscribedVideoSids.has(trackId) && !this.autoWatchLive) {
          void Promise.resolve(pub?.setSubscribed?.(false)).catch(() => undefined);
          return;
        }
        const resolvedSource = this.resolveVideoSource(participantId, source);
        const existing = this.remoteVideoPublications.get(trackId);
        if (existing) {
          existing.track = lkTrack as LiveKitRemoteVideoTrackLike;
          existing.source = resolvedSource;
        } else if (pub) {
          this.remoteVideoPublications.set(trackId, {
            trackSid: trackId,
            participantIdentity: participantId,
            source: resolvedSource,
            publication: pub,
            track: lkTrack as LiveKitRemoteVideoTrackLike,
            roomScope: "primary",
          });
        }
        this.emitVideoTracks();
        return;
      }

      if (lkTrack.kind !== "audio") return;

      const audioTrack = lkTrack as LiveKitRemoteAudioTrackLike;
      if (this.isStreamAudioTrack(participantId, source)) {
        const existing = this.remoteStreamAudioRecords.get(trackId);
        const rec: RemoteStreamAudioRecord = existing ?? {
          trackSid: trackId,
          participantIdentity: participantId,
          publication: pub ?? null,
          track: null,
          gainNode: null,
          roomScope: "primary",
        };
        this.detachStreamAudioNode(rec);
        rec.track = audioTrack;
        if (pub) rec.publication = pub;
        this.attachStreamAudioNode(rec);
        this.remoteStreamAudioRecords.set(trackId, rec);
        this.applyStreamAudioGain(rec);
        return;
      }

      this.subscribedTracks.set(trackId, audioTrack);
      this.mixer.attach(trackId, participantId, audioTrack);
    });

    on("trackUnsubscribed", (track, publication) => {
      const lkTrack = track && typeof track === "object" ? (track as LiveKitTrackLike) : undefined;
      const trackId =
        lkTrack?.sid ??
        (publication && typeof publication === "object" && "trackSid" in publication
          ? String((publication as { trackSid: unknown }).trackSid)
          : undefined);
      if (trackId) {
        this.subscribedTracks.delete(trackId);
        this.mixer.detach(trackId);
        const videoRec = this.remoteVideoPublications.get(trackId);
        if (videoRec) {
          videoRec.track = null;
          this.emitVideoTracks();
        }
        const streamAudioRec = this.remoteStreamAudioRecords.get(trackId);
        if (streamAudioRec) {
          this.detachStreamAudioNode(streamAudioRec);
          streamAudioRec.track = null;
        }
      }
    });

    on("localTrackPublished", (publication) => {
      if (publication && typeof publication === "object") {
        const pub = publication as LiveKitTrackPublicationLike;
        const track = pub.track as LiveKitLocalAudioTrackLike | undefined;
        if (track?.kind === "audio") {
          this.localTracks.add(track);
        }
        if (track?.kind === "video" && isScreenShareVideoSource(pub.source ?? track.source)) {
          this.isScreenSharing = true;
          this.emit();
        }
      }
    });

    on("localTrackUnpublished", (publication) => {
      if (publication && typeof publication === "object") {
        const pub = publication as LiveKitTrackPublicationLike;
        const track = pub.track as LiveKitLocalAudioTrackLike | undefined;
        if (track) {
          this.localTracks.delete(track);
        }
        if (
          pub.kind === "video" && isScreenShareVideoSource(pub.source) ||
          track?.kind === "video" && isScreenShareVideoSource(pub.source ?? track.source)
        ) {
          this.isScreenSharing = false;
          this.emit();
        }
      }
    });

    on("trackMuted", (_publication, participant) => {
      const localId = this.snapshot.identity ?? room.localParticipant?.identity;
      const participantId =
        participant && typeof participant === "object" && "identity" in participant
          ? String((participant as { identity: unknown }).identity)
          : undefined;
      if (participantId && localId && participantId === localId && !this.snapshot.is_muted) {
        this.snapshot = { ...this.snapshot, is_muted: true };
        this.emit();
      }
    });

    on("trackUnmuted", (_publication, participant) => {
      const localId = this.snapshot.identity ?? room.localParticipant?.identity;
      const participantId =
        participant && typeof participant === "object" && "identity" in participant
          ? String((participant as { identity: unknown }).identity)
          : undefined;
      if (
        participantId &&
        localId &&
        participantId === localId &&
        !this.snapshot.is_deafened &&
        this.snapshot.is_muted
      ) {
        this.snapshot = { ...this.snapshot, is_muted: false };
        this.emit();
      }
    });
  }

  private bindStreamRoomEvents(room: LiveKitRoomLike, generation: number): void {
    const on = (event: string, handler: LiveKitEventHandler): void => {
      const guarded: LiveKitEventHandler = (...args) => {
        if (this.streamRoom !== room || this.streamConnectGeneration !== generation) {
          return;
        }
        handler(...args);
      };
      room.on(event, guarded);
      this.streamBoundHandlers.push({ event, handler: guarded });
    };

    on("connected", () => {
      this.scanExistingRemotePublications(room, "stream");
      this.splitStreamState = {
        ...this.splitStreamState,
        status: "connected",
        error_message: null,
      };
      this.emitSplitStreamState();
      this.emit();
    });

    on("reconnecting", () => {
      this.splitStreamState = {
        ...this.splitStreamState,
        status: "connecting",
        error_message: null,
      };
      this.emitSplitStreamState();
      this.emit();
    });

    on("reconnected", () => {
      this.scanExistingRemotePublications(room, "stream");
      this.splitStreamState = {
        ...this.splitStreamState,
        status: "connected",
        error_message: null,
      };
      this.emitSplitStreamState();
      this.emit();
    });

    on("disconnected", (reason) => {
      const prev = this.splitStreamState;
      this.detachStreamRoom();
      const rawReason =
        typeof reason === "string" && reason.trim().length > 0
          ? reason.trim()
          : reason instanceof Error && reason.message.trim().length > 0
            ? reason.message.trim()
            : prev.stream_node_region
              ? `Stream node (${prev.stream_node_region}) disconnected.`
              : "Live-Stream node disconnected.";
      const redacted = redactMediaErrorMessage(rawReason);
      this.splitStreamState = {
        status: "failed",
        channel_id: prev.channel_id,
        room_name: prev.room_name,
        stream_node_id: prev.stream_node_id,
        stream_node_region: prev.stream_node_region,
        role: prev.role,
        error_message: redacted,
      };
      this.emitSplitStreamState();
      this.emit();
    });

    on("trackPublished", (publication, participant) => {
      if (!publication || typeof publication !== "object") return;
      const pub = publication as LiveKitTrackPublicationLike;
      const participantId =
        participant && typeof participant === "object" && "identity" in participant
          ? String((participant as { identity: unknown }).identity)
          : "unknown";
      this.handleRemotePublicationDiscovered(pub, participantId, "stream");
    });

    on("trackUnpublished", (publication) => {
      if (!publication || typeof publication !== "object") return;
      const pub = publication as LiveKitTrackPublicationLike;
      const trackSid = pub.trackSid ?? pub.track?.sid;
      if (!trackSid) return;
      if (this.remoteVideoPublications.get(trackSid)?.roomScope === "stream") {
        this.remoteVideoPublications.delete(trackSid);
        this.desiredSubscribedVideoSids.delete(trackSid);
        this.emitVideoTracks();
      }
      const audioRec = this.remoteStreamAudioRecords.get(trackSid);
      if (audioRec && audioRec.roomScope === "stream") {
        this.detachStreamAudioNode(audioRec);
        this.remoteStreamAudioRecords.delete(trackSid);
      }
    });

    on("trackSubscribed", (track, publication, participant) => {
      if (!track || typeof track !== "object") return;
      const lkTrack = track as LiveKitTrackLike;
      const pub =
        publication && typeof publication === "object"
          ? (publication as LiveKitTrackPublicationLike)
          : undefined;
      const trackId =
        lkTrack.sid ??
        pub?.trackSid ??
        `stream-track-${this.remoteVideoPublications.size + this.remoteStreamAudioRecords.size + 1}`;
      const participantId =
        participant && typeof participant === "object" && "identity" in participant
          ? String((participant as { identity: unknown }).identity)
          : "unknown";
      const source = pub?.source ?? lkTrack.source;

      if (lkTrack.kind === "video") {
        if (!this.desiredSubscribedVideoSids.has(trackId) && !this.autoWatchLive) {
          void Promise.resolve(pub?.setSubscribed?.(false)).catch(() => undefined);
          return;
        }
        const resolvedSource = this.resolveVideoSource(participantId, source);
        const existing = this.remoteVideoPublications.get(trackId);
        if (existing) {
          existing.track = lkTrack as LiveKitRemoteVideoTrackLike;
          existing.source = resolvedSource;
          existing.roomScope = "stream";
        } else if (pub) {
          this.remoteVideoPublications.set(trackId, {
            trackSid: trackId,
            participantIdentity: participantId,
            source: resolvedSource,
            publication: pub,
            track: lkTrack as LiveKitRemoteVideoTrackLike,
            roomScope: "stream",
          });
        }
        this.emitVideoTracks();
        return;
      }

      // Secondary stream room strictly handles stream audio only (never voice mic tracks).
      if (lkTrack.kind !== "audio" || !this.isStreamAudioTrack(participantId, source)) {
        return;
      }
      const audioTrack = lkTrack as LiveKitRemoteAudioTrackLike;
      const existing = this.remoteStreamAudioRecords.get(trackId);
      const rec: RemoteStreamAudioRecord = existing ?? {
        trackSid: trackId,
        participantIdentity: participantId,
        publication: pub ?? null,
        track: null,
        gainNode: null,
        roomScope: "stream",
      };
      this.detachStreamAudioNode(rec);
      rec.track = audioTrack;
      rec.roomScope = "stream";
      if (pub) rec.publication = pub;
      this.attachStreamAudioNode(rec);
      this.remoteStreamAudioRecords.set(trackId, rec);
      this.applyStreamAudioGain(rec);
    });

    on("trackUnsubscribed", (track, publication) => {
      const lkTrack = track && typeof track === "object" ? (track as LiveKitTrackLike) : undefined;
      const trackId =
        lkTrack?.sid ??
        (publication && typeof publication === "object" && "trackSid" in publication
          ? String((publication as { trackSid: unknown }).trackSid)
          : undefined);
      if (!trackId) return;
      const videoRec = this.remoteVideoPublications.get(trackId);
      if (videoRec && videoRec.roomScope === "stream") {
        videoRec.track = null;
        this.emitVideoTracks();
      }
      const streamAudioRec = this.remoteStreamAudioRecords.get(trackId);
      if (streamAudioRec && streamAudioRec.roomScope === "stream") {
        this.detachStreamAudioNode(streamAudioRec);
        streamAudioRec.track = null;
      }
    });

    on("localTrackPublished", (publication) => {
      if (publication && typeof publication === "object") {
        const pub = publication as LiveKitTrackPublicationLike;
        const track = pub.track as LiveKitTrackLike | undefined;
        if (track?.kind === "video" && isScreenShareVideoSource(pub.source ?? track.source)) {
          this.isScreenSharing = true;
          this.screenShareRoomScope = "stream";
          this.emit();
        }
      }
    });

    on("localTrackUnpublished", (publication) => {
      if (publication && typeof publication === "object") {
        const pub = publication as LiveKitTrackPublicationLike;
        const track = pub.track as LiveKitTrackLike | undefined;
        if (
          (pub.kind === "video" && isScreenShareVideoSource(pub.source)) ||
          (track?.kind === "video" && isScreenShareVideoSource(pub.source ?? track.source))
        ) {
          if (this.screenShareRoomScope === "stream") {
            this.isScreenSharing = false;
            this.screenShareRoomScope = null;
            this.emit();
          }
        }
      }
    });
  }

  private detachStreamRoom(): LiveKitRoomLike | null {
    const room = this.streamRoom;
    if (room && typeof room.off === "function") {
      for (const { event, handler } of this.streamBoundHandlers) {
        room.off(event, handler);
      }
    }
    this.streamBoundHandlers.length = 0;
    this.streamRoom = null;
    this.activeStreamOrigin = null;

    let removedVideo = false;
    for (const [sid, rec] of this.remoteVideoPublications.entries()) {
      if (rec.roomScope === "stream") {
        this.remoteVideoPublications.delete(sid);
        this.desiredSubscribedVideoSids.delete(sid);
        removedVideo = true;
      }
    }
    for (const [sid, rec] of this.remoteStreamAudioRecords.entries()) {
      if (rec.roomScope === "stream") {
        this.detachStreamAudioNode(rec);
        this.remoteStreamAudioRecords.delete(sid);
      }
    }
    if (this.screenShareRoomScope === "stream") {
      this.isScreenSharing = false;
      this.screenShareRoomScope = null;
    }
    if (removedVideo) {
      this.emitVideoTracks();
    }
    return room;
  }

  private emitSplitStreamState(): void {
    const snap = this.getSplitStreamRoomState();
    for (const listener of this.splitStreamListeners) {
      listener(snap);
    }
  }

  private syncActiveSpeakers(): void {
    const localId = this.snapshot.identity ?? this.room?.localParticipant?.identity ?? null;
    const filtered = localId
      ? this.rawActiveSpeakerIdentities.filter((id) => id !== localId)
      : [...this.rawActiveSpeakerIdentities];
    if (localId && this.isLocalSpeaking()) {
      filtered.push(localId);
    }
    this.activeSpeakerIdentities = filtered;
  }

  private fireAndForgetRoomDisconnect(room: LiveKitRoomLike): void {
    try {
      void Promise.resolve(room.disconnect(true)).catch(() => {
        // Swallow async teardown errors from superseded rooms.
      });
    } catch {
      // Swallow synchronous teardown errors from superseded rooms.
    }
  }

  private clearE2EEState(): void {
    this.keyProvider = null;
    const cfg = this.e2eeConfig;
    if (cfg && cfg.key !== undefined) {
      if (ArrayBuffer.isView(cfg.key)) {
        new Uint8Array(cfg.key.buffer, cfg.key.byteOffset, cfg.key.byteLength).fill(0);
      } else if (cfg.key instanceof ArrayBuffer) {
        new Uint8Array(cfg.key).fill(0);
      }
    }
    this.e2eeConfig = null;
    this.e2eeMeta = {
      enabled: false,
      mode: "none",
      keyDerivation: null,
      keyIndex: 0,
      ratchetWindowSize: DEFAULT_RATCHET_WINDOW_SIZE,
      failureTolerance: DEFAULT_FAILURE_TOLERANCE,
    };
  }

  private detachActiveRoom(): LiveKitRoomLike | null {
    this.stopQoSPolling();
    ++this.micRevision;
    this.qosInFlight = undefined;
    this.uplink = undefined;
    this.micWrite = undefined;
    this.roomCeiling = MAX_OPUS_BITRATE_BPS;
    this.musicRoom = false;
    const room = this.room;
    if (room && typeof room.off === "function") {
      for (const { event, handler } of this.boundHandlers) {
        room.off(event, handler);
      }
    }
    this.boundHandlers.length = 0;
    this.room = null;
    this.keyProvider = null;
    this.subscribedTracks.clear();
    this.localTracks.clear();
    let removedVideo = false;
    for (const [sid, rec] of this.remoteVideoPublications.entries()) {
      if (rec.roomScope === "primary") {
        this.remoteVideoPublications.delete(sid);
        this.desiredSubscribedVideoSids.delete(sid);
        removedVideo = true;
      }
    }
    for (const [sid, rec] of this.remoteStreamAudioRecords.entries()) {
      if (rec.roomScope === "primary") {
        this.detachStreamAudioNode(rec);
        this.remoteStreamAudioRecords.delete(sid);
      }
    }
    if (this.screenShareRoomScope === "primary") {
      this.isScreenSharing = false;
      this.screenShareRoomScope = null;
    }
    this.whipParticipantIdentities.clear();
    if (!this.streamRoom) {
      this.streamAudioMixByKey.clear();
      this.isScreenSharing = false;
      this.screenShareRoomScope = null;
    }
    this.mixer.detachAll();
    if (removedVideo) {
      this.emitVideoTracks();
    }
    return room;
  }

  private isStreamAudioTrack(participantIdentity: string, source: unknown): boolean {
    if (isScreenShareAudioSource(source)) return true;
    return this.whipParticipantIdentities.has(participantIdentity);
  }

  private resolveVideoSource(
    participantIdentity: string,
    source: unknown,
  ): "screen_share" | "whip" | "camera" | "unknown" {
    if (this.whipParticipantIdentities.has(participantIdentity)) return "whip";
    if (isScreenShareVideoSource(source)) return "screen_share";
    if (typeof source === "string" && source.toLowerCase() === "camera") return "camera";
    return "unknown";
  }

  private scanExistingRemotePublications(room: LiveKitRoomLike, roomScope: MediaRoomScope): void {
    const remotes = room.remoteParticipants;
    if (!remotes) return;
    for (const participant of remotes.values()) {
      if (participant.audioTrackPublications) {
        for (const pub of participant.audioTrackPublications.values()) {
          this.handleRemotePublicationDiscovered(pub, participant.identity, roomScope);
        }
      }
      if (participant.videoTrackPublications) {
        for (const pub of participant.videoTrackPublications.values()) {
          this.handleRemotePublicationDiscovered(pub, participant.identity, roomScope);
        }
      }
    }
  }

  private handleRemotePublicationDiscovered(
    pub: LiveKitTrackPublicationLike,
    participantIdentity: string,
    roomScope: MediaRoomScope,
  ): void {
    const trackSid = pub.trackSid ?? pub.track?.sid;
    const kind = pub.kind ?? pub.track?.kind;
    const source = pub.source ?? pub.track?.source;
    if (!trackSid) return;

    if (kind === "video") {
      this.remoteVideoPublications.set(trackSid, {
        trackSid,
        participantIdentity,
        source: this.resolveVideoSource(participantIdentity, source),
        publication: pub,
        track: pub.isSubscribed && pub.track ? (pub.track as LiveKitRemoteVideoTrackLike) : null,
        roomScope,
      });
      if (this.desiredSubscribedVideoSids.has(trackSid) || this.autoWatchLive) {
        void Promise.resolve(pub.setSubscribed?.(true)).catch(() => undefined);
      } else if (pub.isSubscribed) {
        void Promise.resolve(pub.setSubscribed?.(false)).catch(() => undefined);
      }
      this.emitVideoTracks();
      return;
    }

    if (kind === "audio") {
      if (this.isStreamAudioTrack(participantIdentity, source)) {
        const existing = this.remoteStreamAudioRecords.get(trackSid);
        if (!existing) {
          this.remoteStreamAudioRecords.set(trackSid, {
            trackSid,
            participantIdentity,
            publication: pub,
            track: null,
            gainNode: null,
            roomScope,
          });
        } else {
          existing.publication = pub;
          existing.roomScope = roomScope;
        }
        // Subscribe stream audio only when viewer is actively watching this participant.
        const watchingParticipant = Array.from(this.remoteVideoPublications.values()).some(
          (v) =>
            v.roomScope === roomScope &&
            v.participantIdentity === participantIdentity &&
            this.desiredSubscribedVideoSids.has(v.trackSid),
        );
        if (watchingParticipant) {
          void Promise.resolve(pub.setSubscribed?.(true)).catch(() => undefined);
        }
        return;
      }
      // Never auto-subscribe voice microphone tracks on the isolated secondary stream room.
      if (roomScope === "stream") {
        return;
      }
      // Normal voice microphone tracks always auto-subscribe selectively on the primary room.
      if (!pub.isSubscribed) {
        void Promise.resolve(pub.setSubscribed?.(true)).catch(() => undefined);
      }
    }
  }

  private attachStreamAudioNode(rec: RemoteStreamAudioRecord): void {
    if (!rec.track) return;
    if (typeof rec.track.setWebAudioPlugins === "function") {
      try {
        if (!this.streamAudioContext) {
          this.streamAudioContext = this.audioContextFactory();
        }
        const gainNode = this.streamAudioContext.createGain();
        rec.gainNode = gainNode;
        rec.track.setWebAudioPlugins([gainNode]);
      } catch {
        // Fallback to direct setVolume() if AudioContext is unavailable in env.
        rec.gainNode = null;
      }
    }
  }

  private detachStreamAudioNode(rec: RemoteStreamAudioRecord): void {
    if (rec.gainNode) {
      rec.track?.setWebAudioPlugins?.([]);
      try {
        rec.gainNode.disconnect();
      } catch {
        // Ignore disconnect errors.
      }
      rec.gainNode = null;
    }
  }

  private applyStreamAudioMixForAll(): void {
    for (const rec of this.remoteStreamAudioRecords.values()) {
      this.applyStreamAudioGain(rec);
    }
  }

  private applyStreamAudioGain(rec: RemoteStreamAudioRecord): void {
    const mix =
      this.streamAudioMixByKey.get(rec.trackSid) ??
      this.streamAudioMixByKey.get(rec.participantIdentity) ??
      { volume: 1, muted: false };
    const effective =
      this.snapshot.is_deafened || mix.muted
        ? 0
        : clamp(mix.volume, MIN_AUDIO_GAIN, MAX_AUDIO_GAIN);
    if (rec.gainNode) {
      rec.gainNode.gain.value = effective;
    }
    if (typeof rec.track?.setVolume === "function") {
      rec.track.setVolume(effective);
    }
  }

  private emitVideoTracks(): void {
    for (const listener of this.videoTrackListeners) {
      listener();
    }
  }

  private cleanupRoomResources(): void {
    this.detachActiveRoom();
  }

  private startQoSPolling(room: LiveKitRoomLike, generation: number): void {
    this.stopQoSPolling();
    if (this.qosPollIntervalMs <= 0) return;
    this.qosTimer = setInterval(() => {
      if (this.room !== room || this.connectGeneration !== generation) {
        return;
      }
      void this.collectMediaQoS().catch(() => undefined);
    }, this.qosPollIntervalMs);
  }

  private stopQoSPolling(): void {
    if (this.qosTimer !== null) {
      clearInterval(this.qosTimer);
      this.qosTimer = null;
    }
  }

  private emit(): void {
    const baseSnap = this.getSnapshot();
    for (const listener of this.listeners) {
      listener(baseSnap);
    }
    if (this.extendedListeners.size > 0) {
      const extSnap = this.getExtendedSnapshot();
      for (const listener of this.extendedListeners) {
        listener(extSnap);
      }
    }
  }
}
