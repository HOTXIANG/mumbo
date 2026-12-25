/**
 * Mumbo Web zero-dependency Server-Sent Events (SSE) client for
 * `GET /api/v1/events`.
 *
 * Consumes public channel mutations (`channel_created`, `channel_updated`,
 * `channel_deleted`), live participant presence updates (`presence_updated`),
 * sanitized live stream lifecycle events (`live_stream_started`,
 * `live_stream_updated`, `live_stream_ended`), and server `lag` notifications
 * with bounded exponential reconnect backoff.
 *
 * Compatible with TypeScript `strict: true` + `verbatimModuleSyntax: true`
 * and Node 22+/24+ native type stripping.
 */

import type { Channel, LiveStream, PresenceParticipant } from "./index.ts";
import {
  DEFAULT_RECONNECT_POLICY,
  computeReconnectDelayMs,
} from "./session.ts";
import type { ReconnectPolicy } from "./session.ts";

export type PublicEventType =
  | "channel_created"
  | "channel_updated"
  | "channel_deleted"
  | "presence_updated"
  | "live_stream_started"
  | "live_stream_updated"
  | "live_stream_ended";

export const PUBLIC_EVENT_TYPES: readonly PublicEventType[] = Object.freeze([
  "channel_created",
  "channel_updated",
  "channel_deleted",
  "presence_updated",
  "live_stream_started",
  "live_stream_updated",
  "live_stream_ended",
]);

const CHANNEL_EVENT_TYPES = new Set<PublicEventType>([
  "channel_created",
  "channel_updated",
  "channel_deleted",
]);

const LIVE_STREAM_EVENT_TYPES = new Set<PublicEventType>([
  "live_stream_started",
  "live_stream_updated",
  "live_stream_ended",
]);

const LIVE_STREAM_FORBIDDEN_KEYS = new Set([
  "stream_key",
  "whip_url",
  "streamKey",
  "whipUrl",
  "password",
  "token",
  "jwt",
  "secret",
]);

const VALID_LIVE_SOURCES = new Set(["screen_share", "whip"]);
const VALID_LIVE_PRESETS = new Set(["bypass", "720p30", "1080p60"]);
const VALID_LIVE_STATUSES = new Set(["pending", "buffering", "live", "ending", "error"]);

/**
 * Sanitizes an untrusted live-stream payload by copying only allowed public
 * schema fields and strictly dropping any secret fields (`stream_key`,
 * `whip_url`, `password`, `token`, etc.).
 */
export function sanitizeLiveStream(raw: unknown): LiveStream | null {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) {
    return null;
  }
  const obj = raw as Record<string, unknown>;
  const stream_id = typeof obj.stream_id === "string" ? obj.stream_id : "";
  const channel_id = typeof obj.channel_id === "string" ? obj.channel_id : "";
  const room_name = typeof obj.room_name === "string" ? obj.room_name : "";
  const participant_identity =
    typeof obj.participant_identity === "string" ? obj.participant_identity : "";
  const source = typeof obj.source === "string" && VALID_LIVE_SOURCES.has(obj.source)
    ? (obj.source as LiveStream["source"])
    : null;
  const status = typeof obj.status === "string" && VALID_LIVE_STATUSES.has(obj.status)
    ? (obj.status as LiveStream["status"])
    : null;

  if (!stream_id || !channel_id || !room_name || !participant_identity || !source || !status) {
    return null;
  }

  const sanitized: LiveStream = {
    stream_id,
    channel_id,
    room_name,
    source,
    participant_identity,
    status,
    has_audio: Boolean(obj.has_audio),
    has_video: Boolean(obj.has_video),
  };

  if (typeof obj.ingress_id === "string" && obj.ingress_id.length > 0) {
    sanitized.ingress_id = obj.ingress_id;
  }
  if (typeof obj.owner_identity === "string" && obj.owner_identity.length > 0) {
    sanitized.owner_identity = obj.owner_identity;
  }
  if (typeof obj.title === "string") {
    sanitized.title = obj.title;
  }
  if (typeof obj.preset === "string" && VALID_LIVE_PRESETS.has(obj.preset)) {
    sanitized.preset = obj.preset as LiveStream["preset"];
  }
  if (typeof obj.enable_transcoding === "boolean") {
    sanitized.enable_transcoding = obj.enable_transcoding;
  }
  if (typeof obj.has_stream_key === "boolean") {
    sanitized.has_stream_key = obj.has_stream_key;
  }
  if (typeof obj.track_sid === "string" && obj.track_sid.length > 0) {
    sanitized.track_sid = obj.track_sid;
  }
  if (typeof obj.started_at === "string" && obj.started_at.length > 0) {
    sanitized.started_at = obj.started_at;
  }
  if (typeof obj.updated_at === "string" && obj.updated_at.length > 0) {
    sanitized.updated_at = obj.updated_at;
  }

  // Defense-in-depth assertion: ensure no forbidden key ever survives.
  for (const key of LIVE_STREAM_FORBIDDEN_KEYS) {
    if (key in sanitized) {
      delete (sanitized as unknown as Record<string, unknown>)[key];
    }
  }

  return sanitized;
}

const PUBLIC_EVENT_TYPE_SET = new Set<string>(PUBLIC_EVENT_TYPES);
const USERINFO_IN_AUTHORITY_RE = /:\/\/[^/?#]*@/;
const CONTROL_CHAR_RE = /[\u0000-\u001F\u007F]/;

/**
 * Public event payload emitted by `GET /api/v1/events`.
 * Mirrors `server/internal/api/events_stream.go` (`PublicEvent`).
 */
export interface PublicEvent {
  id: number;
  timestamp: string;
  type: PublicEventType;
  channel_id?: string;
  room_name?: string;
  identity?: string;
  action?: string;
  channel?: Channel;
  participants?: PresenceParticipant[];
  live_stream?: LiveStream;
}

export interface LagEventPayload {
  dropped?: number;
  reason?: string;
  last_event_id?: string;
  [key: string]: unknown;
}

export type MumboEventStreamState =
  | "idle"
  | "connecting"
  | "open"
  | "reconnecting"
  | "closed";

export interface EventSourceMessageLike {
  data: string;
  lastEventId?: string;
  type?: string;
}

export type EventSourceListener = (event: EventSourceMessageLike) => void;

export interface EventSourceLike {
  onopen: ((event: unknown) => void) | null;
  onerror: ((event: unknown) => void) | null;
  onmessage: EventSourceListener | null;
  addEventListener(type: string, listener: EventSourceListener): void;
  removeEventListener?(type: string, listener: EventSourceListener): void;
  close(): void;
}

export interface EventSourceFactoryContext {
  lastEventId: string | null;
}

export type EventSourceFactory = (
  url: string,
  context: EventSourceFactoryContext,
) => EventSourceLike;

export interface MumboEventStreamOptions {
  baseUrl: string;
  types?: readonly PublicEventType[];
  lastEventId?: string | null;
  reconnectPolicy?: Partial<ReconnectPolicy>;
  eventSourceFactory?: EventSourceFactory;
  setTimeoutFn?: (fn: () => void, delayMs: number) => unknown;
  clearTimeoutFn?: (handle: unknown) => void;
  randomFn?: () => number;
  onEvent?: (event: PublicEvent) => void;
  onLag?: (lag: LagEventPayload) => void;
  onStateChange?: (state: MumboEventStreamState) => void;
  onError?: (error: Error) => void;
}

function defaultEventSourceFactory(url: string): EventSourceLike {
  const GlobalEventSource = (globalThis as { EventSource?: new (u: string) => EventSourceLike })
    .EventSource;
  if (typeof GlobalEventSource !== "function") {
    throw new Error("EventSource is not available in this environment; pass eventSourceFactory");
  }
  return new GlobalEventSource(url);
}

/**
 * Builds and validates the `GET /api/v1/events` SSE URL.
 * Rejects non-`http(s)` URLs and embedded credentials.
 */
export function buildEventsStreamUrl(
  baseUrl: string,
  options: { types?: readonly PublicEventType[] } = {},
): string {
  const trimmed = baseUrl.trim();
  if (trimmed.length === 0 || CONTROL_CHAR_RE.test(trimmed)) {
    throw new Error("baseUrl must be a non-empty http(s) URL");
  }

  let parsed: URL;
  try {
    parsed = new URL(trimmed);
  } catch {
    throw new Error("baseUrl must be a valid http(s) URL");
  }

  if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
    throw new Error("baseUrl must use http or https scheme");
  }
  if (
    parsed.username.length > 0 ||
    parsed.password.length > 0 ||
    USERINFO_IN_AUTHORITY_RE.test(trimmed)
  ) {
    throw new Error("baseUrl must not include embedded credentials");
  }

  const normalizedPath = parsed.pathname.replace(/\/+$/, "");
  const streamUrl = new URL(`${parsed.origin}${normalizedPath}/api/v1/events`);

  if (options.types && options.types.length > 0) {
    const validTypes: PublicEventType[] = [];
    const seen = new Set<PublicEventType>();
    for (const rawType of options.types) {
      if (!PUBLIC_EVENT_TYPE_SET.has(rawType)) {
        throw new Error(`unsupported event type: ${String(rawType)}`);
      }
      if (!seen.has(rawType)) {
        seen.add(rawType);
        validTypes.push(rawType);
      }
    }
    if (validTypes.length > 0) {
      streamUrl.searchParams.set("types", validTypes.join(","));
    }
  }

  return streamUrl.toString();
}

function parsePublicEvent(raw: string, fallbackType?: string): PublicEvent {
  const parsed = JSON.parse(raw) as Record<string, unknown>;
  if (!parsed || typeof parsed !== "object") {
    throw new Error("SSE event payload must be a JSON object");
  }
  const typeCandidate =
    typeof parsed.type === "string" && parsed.type.length > 0
      ? parsed.type
      : fallbackType;
  if (!typeCandidate || !PUBLIC_EVENT_TYPE_SET.has(typeCandidate)) {
    throw new Error(`unknown public event type: ${String(typeCandidate)}`);
  }
  const id = typeof parsed.id === "number" && Number.isFinite(parsed.id) ? parsed.id : 0;
  const timestamp = typeof parsed.timestamp === "string" ? parsed.timestamp : "";

  const event: PublicEvent = {
    id,
    timestamp,
    type: typeCandidate as PublicEventType,
  };
  if (typeof parsed.channel_id === "string") event.channel_id = parsed.channel_id;
  if (typeof parsed.room_name === "string") event.room_name = parsed.room_name;
  if (typeof parsed.identity === "string") event.identity = parsed.identity;
  if (typeof parsed.action === "string") event.action = parsed.action;
  if (parsed.channel && typeof parsed.channel === "object") {
    event.channel = parsed.channel as Channel;
  }
  if (Array.isArray(parsed.participants)) {
    event.participants = parsed.participants as PresenceParticipant[];
  }
  if (parsed.live_stream && typeof parsed.live_stream === "object") {
    const sanitized = sanitizeLiveStream(parsed.live_stream);
    if (sanitized) {
      event.live_stream = sanitized;
    }
  }
  return event;
}

/**
 * Reconnecting SSE subscriber for Mumbo's `GET /api/v1/events` stream.
 * Never persists auth tokens or secrets.
 */
export class MumboEventStreamClient {
  private readonly streamUrl: string;
  private readonly reconnectPolicy: Partial<ReconnectPolicy>;
  private readonly eventSourceFactory: EventSourceFactory;
  private readonly setTimeoutFn: (fn: () => void, delayMs: number) => unknown;
  private readonly clearTimeoutFn: (handle: unknown) => void;
  private readonly randomFn: () => number;

  private readonly eventListeners = new Set<(event: PublicEvent) => void>();
  private readonly lagListeners = new Set<(lag: LagEventPayload) => void>();
  private readonly stateListeners = new Set<(state: MumboEventStreamState) => void>();
  private readonly errorListeners = new Set<(error: Error) => void>();

  private state: MumboEventStreamState = "idle";
  private lastEventId: string | null;
  private source: EventSourceLike | null = null;
  private reconnectTimer: unknown = null;
  private reconnectAttempt = 0;
  private stopped = true;

  constructor(options: MumboEventStreamOptions) {
    this.streamUrl = buildEventsStreamUrl(options.baseUrl, { types: options.types });
    this.reconnectPolicy = options.reconnectPolicy ?? DEFAULT_RECONNECT_POLICY;
    this.eventSourceFactory = options.eventSourceFactory ?? defaultEventSourceFactory;
    this.setTimeoutFn = options.setTimeoutFn ?? ((fn, delayMs) => setTimeout(fn, delayMs));
    this.clearTimeoutFn = options.clearTimeoutFn ?? ((handle) => clearTimeout(handle as ReturnType<typeof setTimeout>));
    this.randomFn = options.randomFn ?? Math.random;
    this.lastEventId = options.lastEventId ?? null;

    if (options.onEvent) this.eventListeners.add(options.onEvent);
    if (options.onLag) this.lagListeners.add(options.onLag);
    if (options.onStateChange) this.stateListeners.add(options.onStateChange);
    if (options.onError) this.errorListeners.add(options.onError);
  }

  getUrl(): string {
    return this.streamUrl;
  }

  getState(): MumboEventStreamState {
    return this.state;
  }

  getLastEventId(): string | null {
    return this.lastEventId;
  }

  subscribe(listener: (event: PublicEvent) => void): () => void {
    this.eventListeners.add(listener);
    return () => {
      this.eventListeners.delete(listener);
    };
  }

  subscribeChannelEvents(listener: (event: PublicEvent) => void): () => void {
    return this.subscribe((event) => {
      if (CHANNEL_EVENT_TYPES.has(event.type)) {
        listener(event);
      }
    });
  }

  subscribePresenceEvents(listener: (event: PublicEvent) => void): () => void {
    return this.subscribe((event) => {
      if (event.type === "presence_updated") {
        listener(event);
      }
    });
  }

  subscribeLiveStreamEvents(listener: (event: PublicEvent) => void): () => void {
    return this.subscribe((event) => {
      if (LIVE_STREAM_EVENT_TYPES.has(event.type)) {
        listener(event);
      }
    });
  }

  subscribeLag(listener: (lag: LagEventPayload) => void): () => void {
    this.lagListeners.add(listener);
    return () => {
      this.lagListeners.delete(listener);
    };
  }

  subscribeState(listener: (state: MumboEventStreamState) => void): () => void {
    this.stateListeners.add(listener);
    return () => {
      this.stateListeners.delete(listener);
    };
  }

  start(): void {
    if (!this.stopped && this.source !== null) {
      return;
    }
    this.stopped = false;
    this.reconnectAttempt = 0;
    this.clearReconnectTimer();
    this.openConnection("connecting");
  }

  stop(): void {
    this.stopped = true;
    this.clearReconnectTimer();
    this.closeActiveSource();
    this.setState("closed");
  }

  private openConnection(initialState: "connecting" | "reconnecting"): void {
    this.closeActiveSource();
    this.setState(initialState);

    let es: EventSourceLike;
    try {
      es = this.eventSourceFactory(this.streamUrl, { lastEventId: this.lastEventId });
    } catch (err) {
      this.emitError(err instanceof Error ? err : new Error(String(err)));
      this.scheduleReconnect();
      return;
    }

    this.source = es;

    es.onopen = () => {
      if (this.stopped || this.source !== es) return;
      this.reconnectAttempt = 0;
      this.setState("open");
    };

    es.onmessage = (msg) => {
      if (this.stopped || this.source !== es) return;
      this.handlePublicEventFrame(msg, undefined);
    };

    for (const eventType of PUBLIC_EVENT_TYPES) {
      es.addEventListener(eventType, (msg) => {
        if (this.stopped || this.source !== es) return;
        this.handlePublicEventFrame(msg, eventType);
      });
    }

    es.addEventListener("lag", (msg) => {
      if (this.stopped || this.source !== es) return;
      this.handleLagFrame(msg);
    });

    es.onerror = () => {
      if (this.stopped || this.source !== es) return;
      this.closeActiveSource();
      this.scheduleReconnect();
    };
  }

  private handlePublicEventFrame(msg: EventSourceMessageLike, fallbackType?: string): void {
    let event: PublicEvent;
    try {
      event = parsePublicEvent(msg.data, fallbackType);
    } catch (err) {
      this.emitError(err instanceof Error ? err : new Error(String(err)));
      return;
    }

    const frameId =
      typeof msg.lastEventId === "string" && msg.lastEventId.trim().length > 0
        ? msg.lastEventId.trim()
        : event.id > 0
          ? String(event.id)
          : null;
    if (frameId !== null) {
      this.recordLastEventId(frameId);
    }

    for (const listener of this.eventListeners) {
      listener(event);
    }
  }

  private handleLagFrame(msg: EventSourceMessageLike): void {
    let payload: LagEventPayload;
    try {
      const parsed = JSON.parse(msg.data) as unknown;
      if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
        throw new Error("SSE lag payload must be a JSON object");
      }
      payload = parsed as LagEventPayload;
    } catch (err) {
      this.emitError(err instanceof Error ? err : new Error(String(err)));
      return;
    }

    if (typeof msg.lastEventId === "string" && msg.lastEventId.trim().length > 0) {
      this.recordLastEventId(msg.lastEventId.trim());
    } else if (typeof payload.last_event_id === "string" && payload.last_event_id.trim().length > 0) {
      this.recordLastEventId(payload.last_event_id.trim());
    }

    for (const listener of this.lagListeners) {
      listener(payload);
    }
  }

  private recordLastEventId(candidate: string): void {
    if (this.lastEventId === null) {
      this.lastEventId = candidate;
      return;
    }
    const prevNum = Number(this.lastEventId);
    const nextNum = Number(candidate);
    if (Number.isInteger(prevNum) && Number.isInteger(nextNum)) {
      if (nextNum > prevNum) {
        this.lastEventId = candidate;
      }
      return;
    }
    this.lastEventId = candidate;
  }

  private scheduleReconnect(): void {
    if (this.stopped) return;
    const delayMs = computeReconnectDelayMs(
      this.reconnectAttempt,
      this.reconnectPolicy,
      this.randomFn,
    );
    if (delayMs === null) {
      this.stopped = true;
      this.setState("closed");
      this.emitError(new Error("SSE reconnect max attempts exceeded"));
      return;
    }

    this.reconnectAttempt += 1;
    this.setState("reconnecting");
    this.clearReconnectTimer();
    this.reconnectTimer = this.setTimeoutFn(() => {
      this.reconnectTimer = null;
      if (this.stopped) return;
      this.openConnection("reconnecting");
    }, delayMs);
  }

  private closeActiveSource(): void {
    const current = this.source;
    this.source = null;
    if (current) {
      current.onopen = null;
      current.onerror = null;
      current.onmessage = null;
      current.close();
    }
  }

  private clearReconnectTimer(): void {
    if (this.reconnectTimer !== null) {
      this.clearTimeoutFn(this.reconnectTimer);
      this.reconnectTimer = null;
    }
  }

  private setState(next: MumboEventStreamState): void {
    if (this.state === next) return;
    this.state = next;
    for (const listener of this.stateListeners) {
      listener(next);
    }
  }

  private emitError(error: Error): void {
    for (const listener of this.errorListeners) {
      listener(error);
    }
  }
}
