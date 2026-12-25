/**
 * Audio loopback monitoring models, WebAudio local loopback engine, and
 * dual-room LiveKit SFU server loopback engine for Mumbo Web.
 *
 * Zero runtime dependencies and compatible with Node 22+/24+ type stripping
 * (`strict: true`, `verbatimModuleSyntax: true`).
 */

import type { ChannelAudioProfile, ServerInfo } from "./index.ts";
import type { LiveKitRoomFactory, LiveKitRoomLike } from "./livekit-transport.ts";

export type LoopbackMode = "off" | "local" | "server";

export const LOOPBACK_DEFAULT_GAIN = 0.8;
export const LOOPBACK_MIN_GAIN = 0.0;
export const LOOPBACK_MAX_GAIN = 1.0;

export function clampLoopbackGain(raw: number): number {
  if (typeof raw !== "number" || Number.isNaN(raw)) {
    return LOOPBACK_DEFAULT_GAIN;
  }
  if (!Number.isFinite(raw)) {
    return raw > 0 ? LOOPBACK_MAX_GAIN : LOOPBACK_MIN_GAIN;
  }
  return Math.min(LOOPBACK_MAX_GAIN, Math.max(LOOPBACK_MIN_GAIN, raw));
}

export interface CreateLoopbackSessionRequest {
  identity: string;
  display_name?: string;
  channel_id?: string;
}

export interface LoopbackSessionResponse {
  session_id: string;
  room_name: string;
  url: string;
  audio_profile: ChannelAudioProfile;
  publisher_identity: string;
  subscriber_identity: string;
  publisher_token: string;
  subscriber_token: string;
  token_ttl_seconds: number;
  expires_at: string;
}

/**
 * Returns a strictly redacted summary safe for logs, errors, and diagnostics.
 * Never exposes `publisher_token`, `subscriber_token`, or `room_name`.
 */
export function redactLoopbackSession(session: LoopbackSessionResponse): Record<string, unknown> {
  return {
    session_id: session.session_id,
    audio_profile: session.audio_profile,
    token_ttl_seconds: session.token_ttl_seconds,
    expires_at: session.expires_at,
    publisher_token: "[REDACTED]",
    subscriber_token: "[REDACTED]",
    room_name: "[REDACTED]",
  };
}

export interface LoopbackTelemetry {
  rtt_ms: number | null;
  jitter_ms: number | null;
  packet_loss_pct: number | null;
  bitrate_kbps: number | null;
  audio_codec: string | null;
  audio_profile: ChannelAudioProfile | null;
}

export interface LoopbackStateSnapshot {
  mode: LoopbackMode;
  gain: number;
  uplinkPaused: boolean;
  audioLevel: number;
  activeSessionId: string | null;
  telemetry: LoopbackTelemetry | null;
  error: string | null;
}

export const INITIAL_LOOPBACK_STATE: LoopbackStateSnapshot = {
  mode: "off",
  gain: LOOPBACK_DEFAULT_GAIN,
  uplinkPaused: false,
  audioLevel: 0,
  activeSessionId: null,
  telemetry: null,
  error: null,
};

export function getServerLoopbackDisabledReason(
  serverConnected: boolean,
  serverInfo: Pick<ServerInfo, "server_loopback_enabled"> | null,
): string | null {
  if (!serverConnected || !serverInfo) {
    return "Connect to a Mumbo server to enable Server loopback.";
  }
  if (serverInfo.server_loopback_enabled === false) {
    return "Server loopback is disabled by this server's configuration.";
  }
  if (serverInfo.server_loopback_enabled === undefined) {
    return "Server loopback is not advertised by this server.";
  }
  return null;
}

/** Minimal injectable WebAudio interfaces for offline Node testing. */
export interface LocalLoopbackTrackLike {
  stop(): void;
}

export interface LocalLoopbackStreamLike {
  getTracks(): LocalLoopbackTrackLike[];
}

export interface LocalLoopbackGainNodeLike {
  gain: { value: number };
  connect(destination: unknown): void;
  disconnect(): void;
}

export interface LocalLoopbackSourceNodeLike {
  connect(destination: unknown): void;
  disconnect(): void;
}

export interface LocalLoopbackAudioContextLike {
  destination: unknown;
  createMediaStreamSource(stream: LocalLoopbackStreamLike): LocalLoopbackSourceNodeLike;
  createGain(): LocalLoopbackGainNodeLike;
  resume?(): Promise<void>;
  close(): Promise<void>;
}

export interface LocalLoopbackDeps {
  getUserMedia?: (constraints: MediaStreamConstraints) => Promise<LocalLoopbackStreamLike>;
  createAudioContext?: () => LocalLoopbackAudioContextLike;
}

/**
 * Local browser microphone monitoring engine:
 * `getUserMedia` -> `GainNode` -> `AudioContext.destination`.
 * Never transmits audio to a LiveKit room.
 */
export class WebAudioLocalLoopbackEngine {
  private readonly deps: LocalLoopbackDeps;
  private stream: LocalLoopbackStreamLike | null = null;
  private ctx: LocalLoopbackAudioContextLike | null = null;
  private source: LocalLoopbackSourceNodeLike | null = null;
  private gainNode: LocalLoopbackGainNodeLike | null = null;
  private gain = LOOPBACK_DEFAULT_GAIN;
  private muted = false;
  private running = false;

  constructor(deps: LocalLoopbackDeps = {}) {
    this.deps = deps;
  }

  isRunning(): boolean {
    return this.running;
  }

  getGain(): number {
    return this.gain;
  }

  getEffectiveGain(): number {
    return this.muted ? 0 : this.gain;
  }

  async start(gain: number, muted: boolean): Promise<void> {
    await this.stop();
    this.gain = clampLoopbackGain(gain);
    this.muted = muted;

    const getUserMedia =
      this.deps.getUserMedia ??
      ((constraints: MediaStreamConstraints) =>
        globalThis.navigator.mediaDevices.getUserMedia(constraints));
    const createAudioContext =
      this.deps.createAudioContext ??
      (() => {
        const Ctor =
          globalThis.AudioContext ??
          (globalThis as unknown as { webkitAudioContext: typeof AudioContext })
            .webkitAudioContext;
        return new Ctor() as unknown as LocalLoopbackAudioContextLike;
      });

    const stream = await getUserMedia({
      audio: {
        echoCancellation: false,
        noiseSuppression: false,
        autoGainControl: false,
      },
      video: false,
    });
    try {
      const ctx = createAudioContext();
      if (typeof ctx.resume === "function") {
        await ctx.resume();
      }
      const source = ctx.createMediaStreamSource(stream);
      const gainNode = ctx.createGain();
      gainNode.gain.value = this.getEffectiveGain();
      source.connect(gainNode);
      gainNode.connect(ctx.destination);

      this.stream = stream;
      this.ctx = ctx;
      this.source = source;
      this.gainNode = gainNode;
      this.running = true;
    } catch (err) {
      for (const track of stream.getTracks()) {
        track.stop();
      }
      throw err;
    }
  }

  setGain(gain: number): number {
    this.gain = clampLoopbackGain(gain);
    if (this.gainNode) {
      this.gainNode.gain.value = this.getEffectiveGain();
    }
    return this.gain;
  }

  setMuted(muted: boolean): void {
    this.muted = muted;
    if (this.gainNode) {
      this.gainNode.gain.value = this.getEffectiveGain();
    }
  }

  async stop(): Promise<void> {
    this.running = false;
    try {
      this.source?.disconnect();
    } catch {
      // Ignore disconnect errors during teardown.
    }
    try {
      this.gainNode?.disconnect();
    } catch {
      // Ignore disconnect errors during teardown.
    }
    this.source = null;
    this.gainNode = null;

    if (this.stream) {
      for (const track of this.stream.getTracks()) {
        try {
          track.stop();
        } catch {
          // Ignore track stop errors.
        }
      }
      this.stream = null;
    }

    if (this.ctx) {
      const ctx = this.ctx;
      this.ctx = null;
      try {
        await ctx.close();
      } catch {
        // Ignore AudioContext close errors.
      }
    }
  }
}

/**
 * Dual-identity LiveKit SFU server loopback engine:
 * - `pubRoom` connects with `publisher_token` (publish-only)
 * - `subRoom` connects with `subscriber_token` (subscribe-only)
 * Tokens and `room_name` are never logged or retained in error strings.
 */
export class DualRoomServerLoopbackEngine {
  private readonly roomFactory: LiveKitRoomFactory;
  private pubRoom: LiveKitRoomLike | null = null;
  private subRoom: LiveKitRoomLike | null = null;
  private trackSubscribedHandler: (() => void) | null = null;
  private activeSessionId: string | null = null;
  private telemetry: LoopbackTelemetry | null = null;
  private muted = false;
  private gain = LOOPBACK_DEFAULT_GAIN;
  private readonly onTelemetryUpdate?: (telemetry: LoopbackTelemetry | null) => void;

  constructor(
    roomFactory: LiveKitRoomFactory,
    onTelemetryUpdate?: (telemetry: LoopbackTelemetry | null) => void,
  ) {
    this.roomFactory = roomFactory;
    this.onTelemetryUpdate = onTelemetryUpdate;
  }

  isRunning(): boolean {
    return this.pubRoom !== null || this.subRoom !== null;
  }

  getActiveSessionId(): string | null {
    return this.activeSessionId;
  }

  getTelemetry(): LoopbackTelemetry | null {
    return this.telemetry;
  }

  async start(session: LoopbackSessionResponse, gain: number, muted: boolean): Promise<void> {
    await this.stop();
    if (
      !session.session_id.trim() ||
      !session.url.trim() ||
      !session.publisher_token.trim() ||
      !session.subscriber_token.trim() ||
      session.publisher_token === session.subscriber_token
    ) {
      throw new Error("Invalid server loopback session parameters.");
    }

    this.gain = clampLoopbackGain(gain);
    this.muted = muted;

    const pubRoom = this.roomFactory.createRoom({
      adaptiveStream: false,
      dynacast: false,
      singlePeerConnection: true,
      webAudioMix: false,
    });
    const subRoom = this.roomFactory.createRoom({
      adaptiveStream: false,
      dynacast: false,
      singlePeerConnection: true,
      webAudioMix: false,
    });

    const onTrackSubscribed = () => {
      this.applySubscriberVolume(subRoom);
    };

    try {
      subRoom.on("trackSubscribed", onTrackSubscribed);
      await pubRoom.connect(session.url, session.publisher_token, { autoSubscribe: false });
      await subRoom.connect(session.url, session.subscriber_token, { autoSubscribe: true });
      if (pubRoom.localParticipant?.setMicrophoneEnabled) {
        await pubRoom.localParticipant.setMicrophoneEnabled(true);
      }
      this.applySubscriberVolume(subRoom);

      this.pubRoom = pubRoom;
      this.subRoom = subRoom;
      this.trackSubscribedHandler = onTrackSubscribed;
      this.activeSessionId = session.session_id;
      this.telemetry = {
        rtt_ms: null,
        jitter_ms: null,
        packet_loss_pct: null,
        bitrate_kbps: null,
        audio_codec: "opus",
        audio_profile: session.audio_profile,
      };
      this.onTelemetryUpdate?.(this.telemetry);
    } catch {
      // Never echo underlying SDK errors that might include room name or JWT tokens.
      subRoom.off?.("trackSubscribed", onTrackSubscribed);
      await Promise.allSettled([subRoom.disconnect(true), pubRoom.disconnect(true)]);
      this.pubRoom = null;
      this.subRoom = null;
      this.trackSubscribedHandler = null;
      this.activeSessionId = null;
      this.telemetry = null;
      this.onTelemetryUpdate?.(null);
      throw new Error("Failed to establish dual-room SFU loopback session.");
    }
  }

  updateTelemetry(partial: Partial<LoopbackTelemetry>): void {
    if (!this.telemetry) return;
    this.telemetry = { ...this.telemetry, ...partial };
    this.onTelemetryUpdate?.(this.telemetry);
  }

  setGain(gain: number): number {
    this.gain = clampLoopbackGain(gain);
    if (this.subRoom) {
      this.applySubscriberVolume(this.subRoom);
    }
    return this.gain;
  }

  setMuted(muted: boolean): void {
    this.muted = muted;
    if (this.subRoom) {
      this.applySubscriberVolume(this.subRoom);
    }
  }

  private applySubscriberVolume(subRoom: LiveKitRoomLike): void {
    const effective = this.muted ? 0 : this.gain;
    if (!subRoom.remoteParticipants) return;
    for (const participant of subRoom.remoteParticipants.values()) {
      const pubs = participant.audioTrackPublications;
      if (!pubs) continue;
      for (const pub of pubs.values()) {
        const track = pub.track as { setVolume?: (v: number) => void } | undefined;
        if (track && typeof track.setVolume === "function") {
          track.setVolume(effective);
        }
      }
    }
  }

  async stop(): Promise<string | null> {
    const sessionId = this.activeSessionId;
    const subRoom = this.subRoom;
    const pubRoom = this.pubRoom;
    const handler = this.trackSubscribedHandler;
    this.activeSessionId = null;
    this.subRoom = null;
    this.pubRoom = null;
    this.trackSubscribedHandler = null;
    this.telemetry = null;
    this.onTelemetryUpdate?.(null);

    if (subRoom && handler) {
      subRoom.off?.("trackSubscribed", handler);
    }

    await Promise.allSettled([
      subRoom ? subRoom.disconnect(true) : Promise.resolve(),
      pubRoom ? pubRoom.disconnect(true) : Promise.resolve(),
    ]);
    return sessionId;
  }
}
