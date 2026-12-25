/**
 * Ref-counted local microphone preview capture helper for Mumbo Web.
 *
 * Uses native Web Audio `getUserMedia` + `AnalyserNode` with ZERO connection
 * to `AudioContext.destination` (no howling/feedback) and ZERO LiveKit room
 * uplink. Intended solely for calibration surfaces (Preferences -> Audio tab
 * and the standalone Audio Plugin Mixer page).
 *
 * Zero runtime dependencies; compatible with TypeScript `strict: true` +
 * `verbatimModuleSyntax: true` and Node 22+/24+ native type stripping.
 */

import type { AudioDeviceOption, LocalMicPreviewState } from "./state.ts";
import {
  DEFAULT_VAD_LOWER_THRESHOLD,
  DEFAULT_VAD_UPPER_THRESHOLD,
  INITIAL_LOCAL_MIC_PREVIEW_STATE,
  clampSilenceHoldMs,
  clampVadThresholds,
  displayMeterLevelDbfs,
} from "./state.ts";

export interface MicPreviewTrackLike {
  stop(): void;
}

export interface MicPreviewStreamLike {
  getTracks(): MicPreviewTrackLike[];
}

export interface MicPreviewNodeLike {
  connect(destination: unknown): unknown;
  disconnect(): void;
}

export interface MicPreviewAnalyserLike extends MicPreviewNodeLike {
  fftSize: number;
  getFloatTimeDomainData(array: Float32Array<ArrayBuffer>): void;
}

export interface MicPreviewAudioContextLike {
  createMediaStreamSource(stream: MicPreviewStreamLike): MicPreviewNodeLike;
  createAnalyser(): MicPreviewAnalyserLike;
  close?(): Promise<void>;
  resume?(): Promise<void>;
  state?: string;
}

export interface MicPreviewDeviceInfoLike {
  deviceId: string;
  label: string;
  kind: string;
}

export interface LocalMicPreviewDeps {
  getUserMedia?: (constraints: MediaStreamConstraints) => Promise<MicPreviewStreamLike>;
  enumerateDevices?: () => Promise<MicPreviewDeviceInfoLike[]>;
  createAudioContext?: () => MicPreviewAudioContextLike;
  setIntervalFn?: (fn: () => void, ms: number) => ReturnType<typeof setInterval>;
  clearIntervalFn?: (handle: ReturnType<typeof setInterval>) => void;
  nowMs?: () => number;
  pollIntervalMs?: number;
}

/**
 * Computes RMS, peak, and gain-adjusted normalized meter level `[0, 1]`
 * with soft limiting when `inputGain > 1.0`.
 */
export function computeRmsAndPeak(
  samples: Float32Array | readonly number[],
  inputGain: number,
): { rms: number; peak: number; level: number } {
  const safeGain = Number.isFinite(inputGain) ? Math.max(0, Math.min(2, inputGain)) : 1;
  if (samples.length === 0 || safeGain === 0) {
    return { rms: 0, peak: 0, level: 0 };
  }

  let sumSq = 0;
  let peak = 0;
  for (let i = 0; i < samples.length; i += 1) {
    const raw = samples[i] ?? 0;
    const scaled = raw * safeGain;
    // Soft-limit smoothly when gain pushes samples beyond unit scale.
    const limited = Math.abs(scaled) > 1 ? Math.sign(scaled) * (1 - Math.exp(-Math.abs(scaled)) * 0.05) : scaled;
    const abs = Math.abs(limited);
    if (abs > peak) peak = abs;
    sumSq += limited * limited;
  }
  const rms = Math.min(1, Math.sqrt(sumSq / samples.length));
  const clampedPeak = Math.min(1, peak);
  // Display level uses normalized logarithmic dBFS [-60, 0] -> [0, 1].
  const level = displayMeterLevelDbfs(rms, clampedPeak);
  return {
    rms: Math.round(rms * 1000) / 1000,
    peak: Math.round(clampedPeak * 1000) / 1000,
    level: Math.round(level * 1000) / 1000,
  };
}

/**
 * Hysteresis VAD gate matching Apple's silence-below / speech-above / hold model.
 */
export class VadHysteresisGate {
  private open = false;
  private lastAboveLowerMs: number | null = null;

  reset(): void {
    this.open = false;
    this.lastAboveLowerMs = null;
  }

  isOpen(): boolean {
    return this.open;
  }

  evaluate(
    level: number,
    nowMs: number,
    lowerThreshold: number,
    upperThreshold: number,
    silenceHoldMs: number,
  ): boolean {
    const { lower, upper } = clampVadThresholds(lowerThreshold, upperThreshold);
    const holdMs = clampSilenceHoldMs(silenceHoldMs);
    const safeLevel = Number.isFinite(level) ? Math.max(0, Math.min(1, level)) : 0;

    if (safeLevel >= upper) {
      this.open = true;
      this.lastAboveLowerMs = nowMs;
      return true;
    }

    if (safeLevel >= lower) {
      if (this.open) {
        this.lastAboveLowerMs = nowMs;
      }
      return this.open;
    }

    if (this.open) {
      if (this.lastAboveLowerMs === null || nowMs - this.lastAboveLowerMs >= holdMs) {
        this.open = false;
        this.lastAboveLowerMs = null;
      }
    }
    return this.open;
  }
}

function isPermissionDeniedError(err: unknown): boolean {
  if (!err || typeof err !== "object") return false;
  const name = "name" in err ? String((err as { name: unknown }).name) : "";
  const message = "message" in err ? String((err as { message: unknown }).message).toLowerCase() : "";
  return (
    name === "NotAllowedError" ||
    name === "PermissionDeniedError" ||
    name === "SecurityError" ||
    message.includes("permission denied") ||
    message.includes("not allowed")
  );
}

/**
 * Ref-counted local microphone preview manager.
 *
 * Invariants:
 * - Cold start keeps the microphone strictly closed (`leases.size === 0`).
 * - Captures ONLY while at least one lease is active and not suspended for a voice call.
 * - Never connects to `audioContext.destination` or any LiveKit room.
 * - Safely tears down streams/contexts on release to zero, suspend, or dispose,
 *   including when async `getUserMedia` resolves after teardown.
 */
export class LocalMicPreviewController {
  private readonly getUserMediaFn: (
    constraints: MediaStreamConstraints,
  ) => Promise<MicPreviewStreamLike>;
  private readonly enumerateDevicesFn: () => Promise<MicPreviewDeviceInfoLike[]>;
  private readonly createAudioContextFn: () => MicPreviewAudioContextLike;
  private readonly setIntervalFn: (fn: () => void, ms: number) => ReturnType<typeof setInterval>;
  private readonly clearIntervalFn: (handle: ReturnType<typeof setInterval>) => void;
  private readonly nowMs: () => number;
  private readonly pollIntervalMs: number;

  private readonly leases = new Set<string>();
  private readonly listeners = new Set<(state: LocalMicPreviewState) => void>();
  private readonly vadGate = new VadHysteresisGate();

  private state: LocalMicPreviewState = {
    ...INITIAL_LOCAL_MIC_PREVIEW_STATE,
    inputDevices: [],
    outputDevices: [],
  };
  private inputDeviceId: string | null = null;
  private inputGain = 1.0;
  private vadLowerThreshold = DEFAULT_VAD_LOWER_THRESHOLD;
  private vadUpperThreshold = DEFAULT_VAD_UPPER_THRESHOLD;
  private vadSilenceHoldMs = 120;
  private suspended = false;
  private mutedMonitorAllowed = false;
  private disposed = false;
  private captureGen = 0;

  private stream: MicPreviewStreamLike | null = null;
  private audioContext: MicPreviewAudioContextLike | null = null;
  private sourceNode: MicPreviewNodeLike | null = null;
  private analyserNode: MicPreviewAnalyserLike | null = null;
  private sampleBuffer: Float32Array<ArrayBuffer> = new Float32Array(new ArrayBuffer(512 * 4));
  private pollTimer: ReturnType<typeof setInterval> | null = null;

  constructor(deps: LocalMicPreviewDeps = {}) {
    this.getUserMediaFn =
      deps.getUserMedia ??
      ((constraints) => {
        const md = typeof navigator !== "undefined" ? navigator.mediaDevices : undefined;
        if (!md || typeof md.getUserMedia !== "function") {
          return Promise.reject(new Error("Microphone capture is not supported in this browser."));
        }
        return md.getUserMedia(constraints) as Promise<MicPreviewStreamLike>;
      });
    this.enumerateDevicesFn =
      deps.enumerateDevices ??
      (() => {
        const md = typeof navigator !== "undefined" ? navigator.mediaDevices : undefined;
        if (!md || typeof md.enumerateDevices !== "function") {
          return Promise.resolve([]);
        }
        return md.enumerateDevices();
      });
    this.createAudioContextFn =
      deps.createAudioContext ??
      (() => {
        const AudioCtx = (
          globalThis as { AudioContext?: new () => MicPreviewAudioContextLike }
        ).AudioContext;
        if (typeof AudioCtx !== "function") {
          throw new Error("Web Audio API (AudioContext) is not available.");
        }
        return new AudioCtx();
      });
    this.setIntervalFn = deps.setIntervalFn ?? ((fn, ms) => setInterval(fn, ms));
    this.clearIntervalFn = deps.clearIntervalFn ?? ((handle) => clearInterval(handle));
    this.nowMs = deps.nowMs ?? (() => Date.now());
    this.pollIntervalMs = deps.pollIntervalMs ?? 50;
  }

  getState(): LocalMicPreviewState {
    return {
      ...this.state,
      inputDevices: [...this.state.inputDevices],
      outputDevices: [...this.state.outputDevices],
    };
  }

  getLeaseCount(): number {
    return this.leases.size;
  }

  getActiveLeases(): string[] {
    return Array.from(this.leases);
  }

  subscribe(listener: (state: LocalMicPreviewState) => void): () => void {
    this.listeners.add(listener);
    listener(this.getState());
    return () => {
      this.listeners.delete(listener);
    };
  }

  private isCaptureAllowed(): boolean {
    return !this.disposed && this.leases.size > 0 && (!this.suspended || this.mutedMonitorAllowed);
  }

  /**
   * Acquires a named local mic preview lease. Returns an idempotent release function.
   */
  acquire(owner: string): () => void {
    if (this.disposed) {
      return () => undefined;
    }
    const key = owner.trim() || "default";
    const wasEmpty = this.leases.size === 0;
    this.leases.add(key);

    const notRunning = this.state.status !== "starting" && this.state.status !== "active";
    if (this.isCaptureAllowed() && (wasEmpty || notRunning)) {
      void this.startCapture();
    } else if (!this.isCaptureAllowed()) {
      this.patch({ status: "suspended", active: false, rms: 0, peak: 0, level: 0, gateOpen: false });
    }

    let released = false;
    return () => {
      if (released) return;
      released = true;
      this.release(key);
    };
  }

  release(owner: string): void {
    const key = owner.trim() || "default";
    if (!this.leases.delete(key)) return;
    if (this.leases.size === 0) {
      void this.teardownCapture("idle", null);
    }
  }

  setInputGain(gain: number): void {
    this.inputGain = Number.isFinite(gain) ? Math.max(0, Math.min(2, gain)) : 1;
  }

  setVadThresholds(params: { lower?: number; upper?: number; holdMs?: number }): void {
    const next = clampVadThresholds(
      params.lower ?? this.vadLowerThreshold,
      params.upper ?? this.vadUpperThreshold,
    );
    this.vadLowerThreshold = next.lower;
    this.vadUpperThreshold = next.upper;
    if (params.holdMs !== undefined) {
      this.vadSilenceHoldMs = clampSilenceHoldMs(params.holdMs);
    }
  }

  async setInputDeviceId(deviceId: string | null): Promise<void> {
    const normalized = deviceId && deviceId.trim().length > 0 ? deviceId.trim() : null;
    if (this.inputDeviceId === normalized) return;
    this.inputDeviceId = normalized;
    if (this.isCaptureAllowed()) {
      await this.startCapture();
    }
  }

  async refreshDevices(): Promise<void> {
    try {
      const raw = await this.enumerateDevicesFn();
      const inputDevices: AudioDeviceOption[] = [];
      const outputDevices: AudioDeviceOption[] = [];
      let inIdx = 1;
      let outIdx = 1;
      for (const dev of raw) {
        if (dev.kind === "audioinput") {
          inputDevices.push({
            deviceId: dev.deviceId,
            label: dev.label || `Microphone ${inIdx++}`,
            kind: "audioinput",
            isDefault: dev.deviceId === "default",
          });
        } else if (dev.kind === "audiooutput") {
          outputDevices.push({
            deviceId: dev.deviceId,
            label: dev.label || `Speaker ${outIdx++}`,
            kind: "audiooutput",
            isDefault: dev.deviceId === "default",
          });
        }
      }
      this.patch({ inputDevices, outputDevices });
    } catch {
      // Keep existing device lists on enumeration failure.
    }
  }

  /**
   * Stops local preview hardware immediately before joining a live voice channel
   * (unless zero-uplink muted-call monitoring is explicitly allowed).
   */
  async suspendForVoiceCall(): Promise<void> {
    this.suspended = true;
    this.mutedMonitorAllowed = false;
    await this.teardownCapture("suspended", null);
  }

  /**
   * Enables or disables zero-uplink local microphone preview while muted in an
   * active voice call. Never connects to `AudioContext.destination` or LiveKit.
   */
  async setMutedMonitorAllowed(allowed: boolean): Promise<void> {
    const next = Boolean(allowed);
    if (this.mutedMonitorAllowed === next) return;
    this.mutedMonitorAllowed = next;
    if (!this.suspended) return;
    if (this.isCaptureAllowed()) {
      await this.startCapture();
    } else {
      await this.teardownCapture("suspended", null);
    }
  }

  isMutedMonitorActive(): boolean {
    return this.suspended && this.mutedMonitorAllowed && this.state.active;
  }

  /**
   * Resumes local preview only if at least one UI surface still holds a lease.
   */
  async resumeFromVoiceCall(): Promise<void> {
    this.suspended = false;
    this.mutedMonitorAllowed = false;
    if (this.leases.size > 0 && !this.disposed) {
      await this.startCapture();
    } else {
      this.patch({ status: "idle", active: false, rms: 0, peak: 0, level: 0, gateOpen: false });
    }
  }

  async stopAll(): Promise<void> {
    this.leases.clear();
    this.mutedMonitorAllowed = false;
    await this.teardownCapture("idle", null);
  }

  dispose(): void {
    this.disposed = true;
    this.leases.clear();
    this.mutedMonitorAllowed = false;
    void this.teardownCapture("idle", null);
    this.listeners.clear();
  }

  private async startCapture(): Promise<void> {
    const gen = ++this.captureGen;
    this.vadGate.reset();
    this.patch({
      status: "starting",
      active: false,
      rms: 0,
      peak: 0,
      level: 0,
      gateOpen: false,
      permissionError: null,
    });
    await this.releaseHardwareOnly();
    if (gen !== this.captureGen || !this.isCaptureAllowed()) {
      return;
    }

    const audioConstraints: boolean | MediaTrackConstraints = this.inputDeviceId
      ? { deviceId: { exact: this.inputDeviceId } }
      : true;

    let stream: MicPreviewStreamLike;
    try {
      stream = await this.getUserMediaFn({ audio: audioConstraints, video: false });
    } catch (err) {
      if (gen !== this.captureGen || !this.isCaptureAllowed()) {
        return;
      }
      const denied = isPermissionDeniedError(err);
      const message = denied
        ? "Microphone access denied. Enable microphone permission in browser settings to view live input levels."
        : err instanceof Error
          ? err.message
          : "Unable to access local microphone.";
      this.patch({
        status: denied ? "denied" : "error",
        active: false,
        rms: 0,
        peak: 0,
        level: 0,
        gateOpen: false,
        permissionError: message,
      });
      return;
    }

    if (gen !== this.captureGen || !this.isCaptureAllowed()) {
      for (const track of stream.getTracks()) {
        try {
          track.stop();
        } catch {
          // Ignore teardown errors.
        }
      }
      return;
    }

    try {
      const ctx = this.createAudioContextFn();
      const source = ctx.createMediaStreamSource(stream);
      const analyser = ctx.createAnalyser();
      analyser.fftSize = 512;
      // Intentionally DO NOT connect analyser to ctx.destination (zero playback / zero howling).
      source.connect(analyser);

      if (typeof ctx.resume === "function" && ctx.state === "suspended") {
        await ctx.resume().catch(() => undefined);
      }

      if (gen !== this.captureGen || !this.isCaptureAllowed()) {
        try {
          source.disconnect();
        } catch {
          // Ignore.
        }
        try {
          analyser.disconnect();
        } catch {
          // Ignore.
        }
        for (const track of stream.getTracks()) {
          try {
            track.stop();
          } catch {
            // Ignore.
          }
        }
        await ctx.close?.().catch(() => undefined);
        return;
      }

      this.stream = stream;
      this.audioContext = ctx;
      this.sourceNode = source;
      this.analyserNode = analyser;
      this.sampleBuffer = new Float32Array(new ArrayBuffer(analyser.fftSize * 4));

      this.patch({
        status: "active",
        active: true,
        permissionError: null,
      });

      void this.refreshDevices();

      this.pollTimer = this.setIntervalFn(() => {
        this.pollMeter();
      }, this.pollIntervalMs);
    } catch (err) {
      for (const track of stream.getTracks()) {
        try {
          track.stop();
        } catch {
          // Ignore.
        }
      }
      if (gen !== this.captureGen) return;
      this.patch({
        status: "error",
        active: false,
        rms: 0,
        peak: 0,
        level: 0,
        gateOpen: false,
        permissionError: err instanceof Error ? err.message : "Failed to initialize audio analyser.",
      });
    }
  }

  private pollMeter(): void {
    if (!this.analyserNode || !this.state.active) return;
    try {
      this.analyserNode.getFloatTimeDomainData(this.sampleBuffer);
      const { rms, peak, level } = computeRmsAndPeak(this.sampleBuffer, this.inputGain);
      const gateOpen = this.vadGate.evaluate(
        level,
        this.nowMs(),
        this.vadLowerThreshold,
        this.vadUpperThreshold,
        this.vadSilenceHoldMs,
      );
      this.patch({ rms, peak, level, gateOpen });
    } catch {
      // Ignore transient read errors while stopping.
    }
  }

  private async teardownCapture(
    status: LocalMicPreviewState["status"],
    permissionError: string | null,
  ): Promise<void> {
    this.captureGen += 1;
    this.vadGate.reset();
    await this.releaseHardwareOnly();
    this.patch({
      status,
      active: false,
      rms: 0,
      peak: 0,
      level: 0,
      gateOpen: false,
      permissionError,
    });
  }

  private async releaseHardwareOnly(): Promise<void> {
    if (this.pollTimer !== null) {
      this.clearIntervalFn(this.pollTimer);
      this.pollTimer = null;
    }
    if (this.sourceNode) {
      try {
        this.sourceNode.disconnect();
      } catch {
        // Ignore.
      }
      this.sourceNode = null;
    }
    if (this.analyserNode) {
      try {
        this.analyserNode.disconnect();
      } catch {
        // Ignore.
      }
      this.analyserNode = null;
    }
    if (this.stream) {
      for (const track of this.stream.getTracks()) {
        try {
          track.stop();
        } catch {
          // Ignore.
        }
      }
      this.stream = null;
    }
    if (this.audioContext) {
      const ctx = this.audioContext;
      this.audioContext = null;
      await ctx.close?.().catch(() => undefined);
    }
  }

  private patch(partial: Partial<LocalMicPreviewState>): void {
    this.state = { ...this.state, ...partial };
    const snap = this.getState();
    for (const listener of this.listeners) {
      listener(snap);
    }
  }
}
