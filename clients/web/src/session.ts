/**
 * Mumbo Web zero-dependency session primitives: SDK-decoupled voice transport
 * interface, deterministic session state controller, bounded exponential
 * reconnect backoff, and safe browser invite URL parser/builder.
 *
 * Compatible with TypeScript `strict: true` + `verbatimModuleSyntax: true`
 * and Node 22+/24+ native type stripping.
 */

import type {
  AudioProfilePreset,
  ChannelAudioProfile,
  TokenAudioMixConfig,
} from "./index.ts";
import type { WebConnectionState } from "./mcp.ts";

export type { WebConnectionState };

export type WebTransmitMode = "vad" | "ptt";

export interface WebVoiceJoinParams {
  url: string;
  token: string;
  channel_id: string;
  room_name: string;
  identity: string;
  display_name: string;
  audio_profile?: ChannelAudioProfile;
  audio_preset?: AudioProfilePreset;
  audio_mix?: TokenAudioMixConfig;
  e2ee_enabled?: boolean;
  voice_node_id?: string;
  voice_node_region?: string;
  stream_node_id?: string;
  stream_node_region?: string;
  stream_split?: boolean;
  live_room_name?: string;
}

export interface WebVoiceSessionSnapshot {
  connection_state: WebConnectionState;
  channel_id: string | null;
  room_name: string | null;
  identity: string | null;
  display_name: string | null;
  is_muted: boolean;
  is_deafened: boolean;
  transmit_mode: WebTransmitMode;
  is_ptt_pressed: boolean;
}

/**
 * Abstraction boundary between Mumbo's browser UI/session controller and the
 * underlying media transport (e.g. LiveKit JS SDK or offline test doubles).
 */
export interface WebVoiceTransport {
  connect(params: WebVoiceJoinParams): Promise<void>;
  disconnect(): Promise<void>;
  setMuted(muted: boolean): Promise<void>;
  setDeafened(deafened: boolean): Promise<void>;
  getSnapshot(): WebVoiceSessionSnapshot;
  subscribe?(listener: (snapshot: WebVoiceSessionSnapshot) => void): () => void;
}

export interface ReconnectPolicy {
  initialDelayMs: number;
  maxDelayMs: number;
  multiplier: number;
  jitterRatio: number;
  maxAttempts: number;
}

export const DEFAULT_RECONNECT_POLICY: Readonly<ReconnectPolicy> = Object.freeze({
  initialDelayMs: 500,
  maxDelayMs: 30_000,
  multiplier: 2,
  jitterRatio: 0.2,
  maxAttempts: 10,
});

export interface MumboInviteTarget {
  server: string;
  channel: string;
  invite?: string;
  channel_path?: string;
  name?: string;
}

const MAX_CHANNEL_LENGTH = 128;
const MAX_INVITE_CODE_LENGTH = 256;
const MAX_INVITE_NAME_LENGTH = 128;
const CONTROL_CHAR_RE = /[\u0000-\u001F\u007F]/;
const USERINFO_IN_AUTHORITY_RE = /:\/\/[^/?#]*@/;
const MUMBO_ACTION_HOSTS = new Set(["connect", "open", "join"]);
const JWT_TOKEN_RE =
  /\beyJ[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]*(?=$|[^A-Za-z0-9_-])/g;
const BEARER_TOKEN_RE = /\bBearer\s+[A-Za-z0-9._~+/-]+=*/gi;
const TOKEN_KV_RE =
  /((?:^|[\s?&;,{"'(])["']?(?:access_token|refresh_token|id_token|client_secret|api_secret|api_key|token|jwt|secret|password)["']?\s*[:=]\s*["']?)([^\s&"',;})]+)/gi;
const FORBIDDEN_INVITE_PARAMS = new Set([
  "password",
  "token",
  "jwt",
  "secret",
  "api_key",
  "api_secret",
  "access_token",
  "refresh_token",
  "id_token",
  "client_secret",
]);

function cloneConnectionState(state: WebConnectionState): WebConnectionState {
  switch (state.status) {
    case "disconnected":
      return { status: "disconnected" };
    case "connecting":
      return { status: "connecting", room_name: state.room_name };
    case "connected":
      return { status: "connected", room_name: state.room_name };
    case "failed":
      return { status: "failed", message: state.message };
  }
}

function redactSensitiveMessage(message: string, secrets: readonly string[]): string {
  let sanitized = message;
  for (const secret of secrets) {
    if (secret.length > 0) {
      sanitized = sanitized.split(secret).join("[REDACTED]");
    }
  }
  sanitized = sanitized
    .replace(JWT_TOKEN_RE, "[REDACTED_TOKEN]")
    .replace(BEARER_TOKEN_RE, "Bearer [REDACTED]")
    .replace(TOKEN_KV_RE, "$1[REDACTED]")
    .trim();
  return sanitized.length > 0 ? sanitized : "Voice connection failed";
}

function normalizeJoinParams(params: WebVoiceJoinParams): WebVoiceJoinParams {
  const url = params.url.trim();
  const token = params.token.trim();
  const channel_id = params.channel_id.trim();
  const room_name = params.room_name.trim();
  const identity = params.identity.trim();
  const display_name = params.display_name.trim() || identity;

  if (!url || !token || !channel_id || !room_name || !identity) {
    throw new Error("url, token, channel_id, room_name, and identity are required");
  }

  // Forward only media join fields, including policy when supplied by the server.
  const normalized: WebVoiceJoinParams = { url, token, channel_id, room_name, identity, display_name };
  if (params.audio_profile) normalized.audio_profile = params.audio_profile;
  if (params.audio_preset) normalized.audio_preset = params.audio_preset;
  if (params.audio_mix) normalized.audio_mix = params.audio_mix;
  if (typeof params.e2ee_enabled === "boolean") normalized.e2ee_enabled = params.e2ee_enabled;
  return normalized;
}

/**
 * Deterministic session controller wrapping a `WebVoiceTransport`.
 *
 * Enforces:
 * - explicit lifecycle transitions (`disconnected` -> `connecting` ->
 *   `connected` / `failed` -> `disconnected`),
 * - `deafened = true` implies `muted = true` while preserving prior mute intent
 *   across un-deafen transitions,
 * - PTT transmit gating (muted while PTT is released in `"ptt"` mode),
 * - generation-guarded async transitions and token redaction on errors.
 */
export interface MumboWebSessionControllerOptions {
  onMediaPublishError?: (message: string) => void;
}

export class MumboWebSessionController {
  private readonly transport: WebVoiceTransport;
  private readonly onMediaPublishError?: (message: string) => void;
  private readonly listeners = new Set<(snapshot: WebVoiceSessionSnapshot) => void>();
  private readonly unsubscribeTransport?: () => void;

  private connectionState: WebConnectionState = { status: "disconnected" };
  private channelId: string | null = null;
  private roomName: string | null = null;
  private identity: string | null = null;
  private displayName: string | null = null;
  private desiredMuted = false;
  private isMuted = false;
  private isDeafened = false;
  private transmitMode: WebTransmitMode = "vad";
  private isPttPressed = false;
  private connectGeneration = 0;
  private readonly inFlightSecrets = new Map<number, readonly string[]>();
  private readonly inFlightDisconnects = new Set<number>();

  constructor(transport: WebVoiceTransport, options?: MumboWebSessionControllerOptions) {
    this.transport = transport;
    this.onMediaPublishError = options?.onMediaPublishError;
    if (typeof transport.subscribe === "function") {
      this.unsubscribeTransport = transport.subscribe((snapshot) => {
        this.handleTransportSnapshot(snapshot);
      });
    }
  }

  getSnapshot(): WebVoiceSessionSnapshot {
    return {
      connection_state: cloneConnectionState(this.connectionState),
      channel_id: this.channelId,
      room_name: this.roomName,
      identity: this.identity,
      display_name: this.displayName,
      is_muted: this.isMuted,
      is_deafened: this.isDeafened,
      transmit_mode: this.transmitMode,
      is_ptt_pressed: this.isPttPressed,
    };
  }

  subscribe(listener: (snapshot: WebVoiceSessionSnapshot) => void): () => void {
    this.listeners.add(listener);
    return () => {
      this.listeners.delete(listener);
    };
  }

  dispose(): void {
    this.unsubscribeTransport?.();
    this.listeners.clear();
  }

  async connect(params: WebVoiceJoinParams): Promise<WebVoiceSessionSnapshot> {
    const normalized = normalizeJoinParams(params);
    const generation = ++this.connectGeneration;
    const secrets = [params.token, normalized.token];
    this.inFlightSecrets.set(generation, secrets);

    this.channelId = normalized.channel_id;
    this.roomName = normalized.room_name;
    this.identity = normalized.identity;
    this.displayName = normalized.display_name;
    this.connectionState = { status: "connecting", room_name: normalized.room_name };
    this.emit();

    let delegatedSecretCleanup = false;
    try {
      await this.transport.connect(normalized);
      if (generation !== this.connectGeneration) {
        return this.getSnapshot();
      }

      this.isMuted = this.computeEffectiveMuted();
      this.connectionState = { status: "connected", room_name: normalized.room_name };
      this.emit();

      // Apply initial deafen/mute (which triggers setMicrophoneEnabled) concurrently
      // under generation guard so mic acquisition never blocks connected state.
      delegatedSecretCleanup = true;
      void this.syncInitialMediaState(generation, secrets);
      return this.getSnapshot();
    } catch (err) {
      const rawMessage = err instanceof Error ? err.message : String(err);
      const safeMessage = redactSensitiveMessage(rawMessage, this.collectInFlightSecrets());
      if (generation === this.connectGeneration) {
        this.connectionState = { status: "failed", message: safeMessage };
        this.emit();
      }
      throw new Error(safeMessage);
    } finally {
      if (!delegatedSecretCleanup) {
        this.inFlightSecrets.delete(generation);
      }
    }
  }

  private async syncInitialMediaState(
    generation: number,
    secrets: readonly string[],
  ): Promise<void> {
    let attemptingUnmute = false;
    try {
      const transportSnap = this.transport.getSnapshot();
      if (transportSnap.is_deafened !== this.isDeafened) {
        await this.transport.setDeafened(this.isDeafened);
        if (generation !== this.connectGeneration) {
          return;
        }
      }
      const refreshedMuted = this.computeEffectiveMuted();
      this.isMuted = refreshedMuted;
      if (this.transport.getSnapshot().is_muted !== refreshedMuted) {
        attemptingUnmute = !refreshedMuted;
        await this.transport.setMuted(refreshedMuted);
        if (generation !== this.connectGeneration) {
          return;
        }
      }
      this.emit();
    } catch (err) {
      if (generation !== this.connectGeneration) {
        return;
      }
      const rawMessage = err instanceof Error ? err.message : String(err);
      const safeMessage = redactSensitiveMessage(rawMessage, [
        ...secrets,
        ...this.collectInFlightSecrets(),
      ]);
      if (attemptingUnmute) {
        this.isMuted = true;
        this.emit();
      }
      this.onMediaPublishError?.(safeMessage);
    } finally {
      this.inFlightSecrets.delete(generation);
    }
  }

  async disconnect(): Promise<WebVoiceSessionSnapshot> {
    const generation = ++this.connectGeneration;
    this.inFlightDisconnects.add(generation);
    try {
      await this.transport.disconnect();
      if (generation !== this.connectGeneration) {
        return this.getSnapshot();
      }
      this.connectionState = { status: "disconnected" };
      this.channelId = null;
      this.roomName = null;
      this.isPttPressed = false;
      this.isMuted = this.computeEffectiveMuted();
      this.emit();
      return this.getSnapshot();
    } finally {
      this.inFlightDisconnects.delete(generation);
    }
  }

  async setMuted(muted: boolean): Promise<WebVoiceSessionSnapshot> {
    this.desiredMuted = muted;
    return this.applyEffectiveMuteState();
  }

  async setDeafened(deafened: boolean): Promise<WebVoiceSessionSnapshot> {
    this.isDeafened = deafened;
    const effectiveMuted = this.computeEffectiveMuted();
    this.isMuted = effectiveMuted;
    await this.transport.setDeafened(deafened);
    await this.transport.setMuted(effectiveMuted);
    this.emit();
    return this.getSnapshot();
  }

  async setTransmitMode(mode: WebTransmitMode): Promise<WebVoiceSessionSnapshot> {
    if (mode !== "vad" && mode !== "ptt") {
      throw new RangeError(`invalid transmit mode: ${String(mode)}`);
    }
    this.transmitMode = mode;
    if (mode === "vad") {
      this.isPttPressed = false;
    }
    return this.applyEffectiveMuteState();
  }

  async setPttPressed(pressed: boolean): Promise<WebVoiceSessionSnapshot> {
    this.isPttPressed = pressed;
    return this.applyEffectiveMuteState();
  }

  private computeEffectiveMuted(): boolean {
    if (this.isDeafened) return true;
    if (this.transmitMode === "ptt" && !this.isPttPressed) return true;
    return this.desiredMuted;
  }

  private async applyEffectiveMuteState(): Promise<WebVoiceSessionSnapshot> {
    const effectiveMuted = this.computeEffectiveMuted();
    this.isMuted = effectiveMuted;
    await this.transport.setMuted(effectiveMuted);
    this.emit();
    return this.getSnapshot();
  }

  private collectInFlightSecrets(): string[] {
    const secrets: string[] = [];
    for (const pair of this.inFlightSecrets.values()) {
      secrets.push(...pair);
    }
    return secrets;
  }

  private handleTransportSnapshot(snapshot: WebVoiceSessionSnapshot): void {
    const incomingState =
      snapshot.connection_state.status === "failed"
        ? {
            status: "failed" as const,
            message: redactSensitiveMessage(
              snapshot.connection_state.message,
              this.collectInFlightSecrets(),
            ),
          }
        : cloneConnectionState(snapshot.connection_state);

    // Ignore stale transport events explicitly tagged for a different room.
    if (
      this.roomName !== null &&
      snapshot.room_name !== null &&
      snapshot.room_name !== this.roomName
    ) {
      return;
    }
    if (
      (incomingState.status === "connecting" || incomingState.status === "connected") &&
      this.roomName !== null &&
      incomingState.room_name !== this.roomName
    ) {
      return;
    }
    // Ignore `disconnected` events emitted by a superseded disconnect() call.
    if (incomingState.status === "disconnected") {
      for (const disconnectGen of this.inFlightDisconnects) {
        if (disconnectGen < this.connectGeneration) {
          return;
        }
      }
    }
    // Ignore untagged `failed` events from superseded connect() calls.
    if (incomingState.status === "failed" && snapshot.room_name === null) {
      for (const secretGen of this.inFlightSecrets.keys()) {
        if (secretGen < this.connectGeneration) {
          return;
        }
      }
    }

    const stateChanged =
      incomingState.status !== this.connectionState.status ||
      (incomingState.status === "connected" &&
        this.connectionState.status === "connected" &&
        incomingState.room_name !== this.connectionState.room_name) ||
      (incomingState.status === "connecting" &&
        this.connectionState.status === "connecting" &&
        incomingState.room_name !== this.connectionState.room_name) ||
      (incomingState.status === "failed" &&
        this.connectionState.status === "failed" &&
        incomingState.message !== this.connectionState.message);

    // Do not let an internal transport intermediate update erase controller state
    // while we have an active failure message that has already been sanitized.
    if (!stateChanged) {
      return;
    }

    this.connectionState = incomingState;
    if (incomingState.status === "disconnected") {
      this.channelId = null;
      this.roomName = null;
      this.isPttPressed = false;
    } else if (incomingState.status === "connected" || incomingState.status === "connecting") {
      this.roomName = incomingState.room_name;
      if (snapshot.channel_id !== null) this.channelId = snapshot.channel_id;
    }
    if (snapshot.is_deafened && !this.isDeafened) {
      this.isDeafened = true;
    }
    this.isMuted = this.computeEffectiveMuted();
    this.emit();
  }

  private emit(): void {
    const snap = this.getSnapshot();
    for (const listener of this.listeners) {
      listener(snap);
    }
  }
}

function resolveReconnectPolicy(policy: Partial<ReconnectPolicy>): ReconnectPolicy {
  const resolved: ReconnectPolicy = {
    initialDelayMs: policy.initialDelayMs ?? DEFAULT_RECONNECT_POLICY.initialDelayMs,
    maxDelayMs: policy.maxDelayMs ?? DEFAULT_RECONNECT_POLICY.maxDelayMs,
    multiplier: policy.multiplier ?? DEFAULT_RECONNECT_POLICY.multiplier,
    jitterRatio: policy.jitterRatio ?? DEFAULT_RECONNECT_POLICY.jitterRatio,
    maxAttempts: policy.maxAttempts ?? DEFAULT_RECONNECT_POLICY.maxAttempts,
  };

  if (!Number.isFinite(resolved.initialDelayMs) || resolved.initialDelayMs < 0) {
    throw new RangeError("initialDelayMs must be a finite number >= 0");
  }
  if (!Number.isFinite(resolved.maxDelayMs) || resolved.maxDelayMs < resolved.initialDelayMs) {
    throw new RangeError("maxDelayMs must be a finite number >= initialDelayMs");
  }
  if (!Number.isFinite(resolved.multiplier) || resolved.multiplier < 1) {
    throw new RangeError("multiplier must be a finite number >= 1");
  }
  if (!Number.isFinite(resolved.jitterRatio) || resolved.jitterRatio < 0 || resolved.jitterRatio > 1) {
    throw new RangeError("jitterRatio must be a finite number in [0, 1]");
  }
  if (!Number.isInteger(resolved.maxAttempts) || resolved.maxAttempts < 0) {
    throw new RangeError("maxAttempts must be a non-negative integer");
  }

  return resolved;
}

/**
 * Computes bounded exponential reconnect delay in milliseconds with optional
 * symmetric jitter. Returns `null` once `attempt >= maxAttempts`.
 */
export function computeReconnectDelayMs(
  attempt: number,
  policy: Partial<ReconnectPolicy> = DEFAULT_RECONNECT_POLICY,
  randomFn: () => number = Math.random,
): number | null {
  if (!Number.isInteger(attempt) || attempt < 0) {
    throw new RangeError("attempt must be a non-negative integer");
  }
  const resolved = resolveReconnectPolicy(policy);
  if (attempt >= resolved.maxAttempts) {
    return null;
  }

  const rawDelay = resolved.initialDelayMs * Math.pow(resolved.multiplier, attempt);
  const cappedDelay = Math.min(rawDelay, resolved.maxDelayMs);

  if (resolved.jitterRatio === 0) {
    return Math.round(cappedDelay);
  }

  const rawSample = randomFn();
  if (!Number.isFinite(rawSample)) {
    throw new RangeError("randomFn must return a finite number");
  }
  const sample = Math.min(1, Math.max(0, rawSample));
  const jitterFactor = 1 + (sample * 2 - 1) * resolved.jitterRatio;
  const jittered = cappedDelay * jitterFactor;
  return Math.min(resolved.maxDelayMs, Math.max(0, Math.round(jittered)));
}

function hasForbiddenKeyInDelimitedParams(raw: string): boolean {
  for (const part of raw.split(/[?&;]/)) {
    if (part.length === 0) continue;
    const eqIdx = part.indexOf("=");
    const rawKey = (eqIdx >= 0 ? part.slice(0, eqIdx) : part).trim();
    if (rawKey.length === 0) continue;
    let decodedKey = rawKey;
    try {
      decodedKey = decodeURIComponent(rawKey.replace(/\+/g, " "));
    } catch {
      // Keep rawKey when percent-encoding is malformed.
    }
    if (FORBIDDEN_INVITE_PARAMS.has(decodedKey.trim().toLowerCase())) {
      return true;
    }
  }
  return false;
}

function hasForbiddenQueryOrHashParam(parsed: URL): boolean {
  for (const key of parsed.searchParams.keys()) {
    if (FORBIDDEN_INVITE_PARAMS.has(key.toLowerCase())) {
      return true;
    }
  }
  if (parsed.search.length > 1 && hasForbiddenKeyInDelimitedParams(parsed.search.slice(1))) {
    return true;
  }
  if (parsed.hash.length > 1 && hasForbiddenKeyInDelimitedParams(parsed.hash.slice(1))) {
    return true;
  }
  return false;
}

function hasForbiddenParamsInRawUrl(raw: string): boolean {
  const hashIdx = raw.indexOf("#");
  if (hashIdx >= 0 && hasForbiddenKeyInDelimitedParams(raw.slice(hashIdx + 1))) {
    return true;
  }
  const withoutHash = hashIdx >= 0 ? raw.slice(0, hashIdx) : raw;
  const queryIdx = withoutHash.indexOf("?");
  if (queryIdx >= 0 && hasForbiddenKeyInDelimitedParams(withoutHash.slice(queryIdx + 1))) {
    return true;
  }
  return false;
}

function hasEmbeddedCredentials(raw: string, parsed: URL): boolean {
  return (
    parsed.username.length > 0 ||
    parsed.password.length > 0 ||
    USERINFO_IN_AUTHORITY_RE.test(raw)
  );
}

function normalizeServerOrigin(rawServer: string): string | null {
  const trimmed = rawServer.trim();
  if (trimmed.length === 0 || CONTROL_CHAR_RE.test(trimmed)) {
    return null;
  }
  let parsed: URL;
  try {
    parsed = new URL(trimmed);
  } catch {
    return null;
  }
  if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
    return null;
  }
  if (hasEmbeddedCredentials(trimmed, parsed)) {
    return null;
  }
  if (hasForbiddenQueryOrHashParam(parsed)) {
    return null;
  }
  if (!parsed.hostname || parsed.search.length > 0 || parsed.hash.length > 0) {
    return null;
  }
  const normalizedPath = parsed.pathname.replace(/\/+$/, "");
  return `${parsed.origin}${normalizedPath}`;
}

function normalizeChannelId(rawChannel: string): string | null {
  const trimmed = rawChannel.trim();
  if (
    trimmed.length === 0 ||
    trimmed.length > MAX_CHANNEL_LENGTH ||
    CONTROL_CHAR_RE.test(trimmed)
  ) {
    return null;
  }
  return trimmed;
}

function normalizeOptionalInvite(rawInvite: string | undefined): { valid: boolean; value?: string } {
  if (rawInvite === undefined) {
    return { valid: true };
  }
  const trimmed = rawInvite.trim();
  if (trimmed.length === 0) {
    return { valid: true };
  }
  if (trimmed.length > MAX_INVITE_CODE_LENGTH || CONTROL_CHAR_RE.test(trimmed)) {
    return { valid: false };
  }
  return { valid: true, value: trimmed };
}

function normalizeOptionalName(rawName: string | undefined): { valid: boolean; value?: string } {
  if (rawName === undefined) {
    return { valid: true };
  }
  const trimmed = rawName.trim();
  if (trimmed.length === 0) {
    return { valid: true };
  }
  if (trimmed.length > MAX_INVITE_NAME_LENGTH || CONTROL_CHAR_RE.test(trimmed)) {
    return { valid: false };
  }
  return { valid: true, value: trimmed };
}

function splitRawCustomSchemeParts(
  raw: string,
): { scheme: string; authority: string; path: string; query: string; hash: string } | null {
  const sep = raw.indexOf("://");
  if (sep <= 0) return null;
  const scheme = raw.slice(0, sep).toLowerCase();
  const rest = raw.slice(sep + 3);
  const hashIdx = rest.indexOf("#");
  const withoutHash = hashIdx >= 0 ? rest.slice(0, hashIdx) : rest;
  const hash = hashIdx >= 0 ? rest.slice(hashIdx + 1) : "";
  const queryIdx = withoutHash.indexOf("?");
  const withoutQuery = queryIdx >= 0 ? withoutHash.slice(0, queryIdx) : withoutHash;
  const query = queryIdx >= 0 ? withoutHash.slice(queryIdx + 1) : "";
  const slashIdx = withoutQuery.indexOf("/");
  const authority = slashIdx >= 0 ? withoutQuery.slice(0, slashIdx) : withoutQuery;
  const path = slashIdx >= 0 ? withoutQuery.slice(slashIdx) : "";
  return { scheme, authority, path, query, hash };
}

function deriveUniversalJoinServer(parsed: URL): string | null {
  const trimmedPath = parsed.pathname.replace(/\/+$/, "");
  if (!trimmedPath.toLowerCase().endsWith("/join")) {
    return null;
  }
  const prefix = trimmedPath.slice(0, -5);
  return `${parsed.origin}${prefix}`;
}

function getAllCaseInsensitive(params: URLSearchParams, name: string): string[] {
  const target = name.toLowerCase();
  const values: string[] = [];
  for (const [k, v] of params.entries()) {
    if (k.toLowerCase() === target) {
      values.push(v);
    }
  }
  return values;
}

/**
 * Safely parses a dual-track Mumbo deep link / invite URL:
 * - `mumbo://join?server=<url>&channel=<id>[&invite=<code>]` (plus `connect`/`open` and shorthand `mumbo://<host>[:<port>][/<path>]`)
 * - `https://<host>[:<port>][/<prefix>]/join?channel=<id>[&invite=<code>]` (and `http://`; `server` defaults to URL origin + prefix)
 *
 * Accepts canonical `channel` and backward-compatible alias `channel_id`.
 * Returns `null` when the URL or `server` parameter uses an unsupported scheme,
 * embeds URL credentials, omits required parameters, contains duplicate parameters,
 * or includes any forbidden credential query/fragment parameter.
 */
export function parseMumboInviteUrl(rawUrl: string): MumboInviteTarget | null {
  if (typeof rawUrl !== "string") {
    return null;
  }
  const trimmed = rawUrl.trim();
  if (trimmed.length === 0 || CONTROL_CHAR_RE.test(trimmed)) {
    return null;
  }

  const rawParts = splitRawCustomSchemeParts(trimmed);
  if (!rawParts) {
    return null;
  }

  const isMumboScheme = rawParts.scheme === "mumbo";
  const isHttpScheme = rawParts.scheme === "http" || rawParts.scheme === "https";
  if (!isMumboScheme && !isHttpScheme) {
    return null;
  }
  if (rawParts.authority.includes("@") || USERINFO_IN_AUTHORITY_RE.test(trimmed)) {
    return null;
  }
  if (hasForbiddenParamsInRawUrl(trimmed)) {
    return null;
  }

  let searchParams: URLSearchParams;
  let rawServerCandidate: string | null = null;

  if (isMumboScheme) {
    searchParams = new URLSearchParams(rawParts.query);
    const servers = getAllCaseInsensitive(searchParams, "server");
    if (servers.length > 1) {
      return null;
    }
    if (servers.length === 1 && servers[0].trim().length > 0) {
      rawServerCandidate = servers[0];
    } else {
      const authority = rawParts.authority.trim();
      if (!authority) {
        return null;
      }
      const lowerAuthority = authority.toLowerCase();
      if (
        MUMBO_ACTION_HOSTS.has(lowerAuthority) &&
        (rawParts.path === "" || rawParts.path === "/")
      ) {
        return null;
      }
      rawServerCandidate = `https://${authority}${rawParts.path}`;
    }
  } else {
    let parsed: URL;
    try {
      parsed = new URL(trimmed);
    } catch {
      return null;
    }
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
      return null;
    }
    if (hasEmbeddedCredentials(trimmed, parsed) || hasForbiddenQueryOrHashParam(parsed)) {
      return null;
    }
    searchParams = parsed.searchParams;
    const servers = getAllCaseInsensitive(searchParams, "server");
    if (servers.length > 1) {
      return null;
    }
    if (servers.length === 1 && servers[0].trim().length > 0) {
      rawServerCandidate = servers[0];
    } else {
      rawServerCandidate = deriveUniversalJoinServer(parsed);
    }
  }

  if (!rawServerCandidate) {
    return null;
  }

  const channelValues = getAllCaseInsensitive(searchParams, "channel");
  const channelAliasValues = getAllCaseInsensitive(searchParams, "channel_id");
  if (channelValues.length > 1 || channelAliasValues.length > 1) {
    return null;
  }
  const rawChannel = channelValues[0] ?? channelAliasValues[0];
  if (rawChannel === undefined) {
    return null;
  }

  const invites = getAllCaseInsensitive(searchParams, "invite");
  const channelPaths = getAllCaseInsensitive(searchParams, "channel_path");
  const names = getAllCaseInsensitive(searchParams, "name");
  const displayNames = getAllCaseInsensitive(searchParams, "display_name");
  if (invites.length > 1 || channelPaths.length > 1 || names.length > 1 || displayNames.length > 1) {
    return null;
  }

  const server = normalizeServerOrigin(rawServerCandidate);
  const channel = normalizeChannelId(rawChannel);
  if (!server || !channel) {
    return null;
  }

  const inviteResult = normalizeOptionalInvite(invites[0]);
  const channelPathResult = normalizeOptionalName(channelPaths[0]);
  const nameResult = normalizeOptionalName(displayNames[0] ?? names[0]);
  if (!inviteResult.valid || !channelPathResult.valid || !nameResult.valid) {
    return null;
  }

  const result: MumboInviteTarget = { server, channel };
  if (inviteResult.value !== undefined) {
    result.invite = inviteResult.value;
  }
  if (channelPathResult.value !== undefined) {
    result.channel_path = channelPathResult.value;
  }
  if (nameResult.value !== undefined) {
    result.name = nameResult.value;
  }
  return result;
}

/** Alias aligned with the unified cross-platform deep link naming. */
export const parseInviteUrl = parseMumboInviteUrl;

/**
 * Builds a safe Mumbo browser invite / join URL without embedding tokens or
 * credentials. Throws an `Error` if `baseUrl` or `target` fails validation.
 */
export function buildMumboInviteUrl(baseUrl: string, target: MumboInviteTarget): string {
  const trimmedBase = baseUrl.trim();
  if (trimmedBase.length === 0) {
    throw new Error("baseUrl must be a non-empty http(s) URL");
  }

  let parsed: URL;
  try {
    parsed = new URL(trimmedBase);
  } catch {
    throw new Error("baseUrl must be a valid http(s) URL");
  }

  if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
    throw new Error("baseUrl must use http or https scheme");
  }
  if (hasEmbeddedCredentials(trimmedBase, parsed)) {
    throw new Error("baseUrl must not include embedded credentials");
  }
  if (hasForbiddenQueryOrHashParam(parsed)) {
    throw new Error("baseUrl must not include token or secret parameters");
  }

  const server = normalizeServerOrigin(target.server);
  if (!server) {
    throw new Error("target.server must be a valid credential-free http(s) URL");
  }
  const channel = normalizeChannelId(target.channel);
  if (!channel) {
    throw new Error("target.channel must be a non-empty channel identifier");
  }
  const inviteResult = normalizeOptionalInvite(target.invite);
  if (!inviteResult.valid) {
    throw new Error("target.invite is invalid");
  }
  const channelPathResult = normalizeOptionalName(target.channel_path);
  if (!channelPathResult.valid) {
    throw new Error("target.channel_path is invalid");
  }
  const nameResult = normalizeOptionalName(target.name);
  if (!nameResult.valid) {
    throw new Error("target.name is invalid");
  }

  parsed.searchParams.set("server", server);
  parsed.searchParams.set("channel", channel);
  if (inviteResult.value !== undefined) {
    parsed.searchParams.set("invite", inviteResult.value);
  } else {
    parsed.searchParams.delete("invite");
  }
  if (channelPathResult.value !== undefined) {
    parsed.searchParams.set("channel_path", channelPathResult.value);
  } else {
    parsed.searchParams.delete("channel_path");
  }
  if (nameResult.value !== undefined) {
    parsed.searchParams.set("name", nameResult.value);
  } else {
    parsed.searchParams.delete("name");
  }

  return parsed.toString();
}
