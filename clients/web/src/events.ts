/**
 * Mumbo Web zero-dependency Server-Sent Events (SSE) client for
 * `GET /api/v1/events`.
 *
 * Consumes public channel mutations (`channel_created`, `channel_updated`,
 * `channel_deleted`), live participant presence updates (`presence_updated`),
 * persistent channel messages (`message_created`), read cursor updates
 * (`read_cursor_updated`), sanitized live stream lifecycle events
 * (`live_stream_started`, `live_stream_updated`, `live_stream_ended`), and
 * server `lag` notifications with bounded exponential reconnect backoff.
 *
 * When a `bearerToken` is supplied, ALWAYS streams via `fetch()` with the
 * `Authorization: Bearer <token>` header (never query-string tokens or
 * `EventSource` URL leaks).
 *
 * Compatible with TypeScript `strict: true` + `verbatimModuleSyntax: true`
 * and Node 22+/24+ native type stripping.
 */

import {
  isValidReactionEmoji,
  sanitizeMentionIdentities,
  sanitizeReactionSummaries,
} from "./attachments.ts";
import type { ChannelMessageDTO, MessageReactionsUpdatedPayload } from "./attachments.ts";
import type {
  Channel,
  LiveStream,
  PresenceParticipant,
  ReadCursorUpdatedPayload,
  TypingUpdatedPayload,
} from "./index.ts";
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
  | "message_created"
  | "message_updated"
  | "message_deleted"
  | "direct_message_created"
  | "direct_message_updated"
  | "direct_message_deleted"
  | "message_reactions_updated"
  | "read_cursor_updated"
  | "typing_updated"
  | "live_stream_started"
  | "live_stream_updated"
  | "live_stream_ended";

export const PUBLIC_EVENT_TYPES: readonly PublicEventType[] = Object.freeze([
  "channel_created",
  "channel_updated",
  "channel_deleted",
  "presence_updated",
  "message_created",
  "message_updated",
  "message_deleted",
  "direct_message_created",
  "direct_message_updated",
  "direct_message_deleted",
  "message_reactions_updated",
  "read_cursor_updated",
  "typing_updated",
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

const READ_CURSOR_FORBIDDEN_KEYS = new Set([
  "stream_key",
  "whip_url",
  "streamKey",
  "whipUrl",
  "password",
  "token",
  "jwt",
  "secret",
  "api_secret",
  "auth_token",
  "authorization",
]);

const VALID_READ_CURSOR_SCOPES = new Set(["channel", "direct"]);

/**
 * Validates and sanitizes a `read_cursor_updated` event payload.
 * - Rejects objects carrying forbidden secret keys.
 * - Intentionally omits `unread_count` per the `#523` privacy contract.
 */
export function sanitizeReadCursorPayload(raw: unknown): ReadCursorUpdatedPayload | null {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) {
    return null;
  }
  const obj = raw as Record<string, unknown>;
  for (const key of READ_CURSOR_FORBIDDEN_KEYS) {
    if (key in obj && obj[key] !== undefined) {
      throw new Error(`forbidden key in read_cursor_updated payload: ${key}`);
    }
  }
  const scope =
    typeof obj.scope === "string" && VALID_READ_CURSOR_SCOPES.has(obj.scope)
      ? (obj.scope as ReadCursorUpdatedPayload["scope"])
      : null;
  const identity = typeof obj.identity === "string" ? obj.identity.trim() : "";
  const last_read_message_id =
    typeof obj.last_read_message_id === "string" ? obj.last_read_message_id.trim() : "";
  const updated_at = typeof obj.updated_at === "string" ? obj.updated_at : "";

  if (!scope || !identity || !last_read_message_id) {
    return null;
  }

  const sanitized: ReadCursorUpdatedPayload = {
    scope,
    identity,
    last_read_message_id,
    updated_at,
  };
  if (typeof obj.channel_id === "string" && obj.channel_id.trim().length > 0) {
    sanitized.channel_id = obj.channel_id.trim();
  }
  if (typeof obj.peer_identity === "string" && obj.peer_identity.trim().length > 0) {
    sanitized.peer_identity = obj.peer_identity.trim();
  }
  if (
    typeof obj.last_read_seq === "number" &&
    Number.isFinite(obj.last_read_seq) &&
    obj.last_read_seq >= 0
  ) {
    sanitized.last_read_seq = Math.floor(obj.last_read_seq);
  }
  if (typeof obj.display_name === "string") {
    const trimmedName = obj.display_name.trim();
    if (trimmedName.length > 0) {
      sanitized.display_name = trimmedName;
    }
  }
  if (typeof obj.has_avatar === "boolean") {
    sanitized.has_avatar = obj.has_avatar;
  }
  if (sanitized.has_avatar !== false && typeof obj.avatar_etag === "string") {
    const trimmedEtag = obj.avatar_etag.trim();
    if (trimmedEtag.length > 0) {
      sanitized.avatar_etag = trimmedEtag;
    }
  }
  if (scope === "channel" && !sanitized.channel_id) {
    return null;
  }
  if (scope === "direct" && !sanitized.peer_identity) {
    return null;
  }
  return sanitized;
}

/**
 * Validates and sanitizes an ephemeral `typing_updated` event payload.
 * - Rejects objects carrying forbidden secret keys.
 * - Enforces `scope: "channel" | "direct"`, non-empty `identity`, boolean
 *   `is_typing`, `channel_id` for channel scope, and `peer_identity` for direct scope.
 */
export function sanitizeTypingUpdatedPayload(raw: unknown): TypingUpdatedPayload | null {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) {
    return null;
  }
  const obj = raw as Record<string, unknown>;
  for (const key of READ_CURSOR_FORBIDDEN_KEYS) {
    if (key in obj && obj[key] !== undefined) {
      throw new Error(`forbidden key in typing_updated payload: ${key}`);
    }
  }
  const scope =
    typeof obj.scope === "string" && VALID_READ_CURSOR_SCOPES.has(obj.scope)
      ? (obj.scope as TypingUpdatedPayload["scope"])
      : null;
  const identity = typeof obj.identity === "string" ? obj.identity.trim() : "";
  const is_typing = typeof obj.is_typing === "boolean" ? obj.is_typing : null;
  const updated_at = typeof obj.updated_at === "string" ? obj.updated_at : "";

  if (!scope || !identity || is_typing === null) {
    return null;
  }

  const sanitized: TypingUpdatedPayload = {
    scope,
    identity,
    is_typing,
    updated_at,
  };
  if (typeof obj.channel_id === "string" && obj.channel_id.trim().length > 0) {
    sanitized.channel_id = obj.channel_id.trim();
  }
  if (typeof obj.peer_identity === "string" && obj.peer_identity.trim().length > 0) {
    sanitized.peer_identity = obj.peer_identity.trim();
  }
  if (typeof obj.expires_at === "string" && obj.expires_at.trim().length > 0) {
    sanitized.expires_at = obj.expires_at.trim();
  }
  if (typeof obj.display_name === "string") {
    const trimmedName = obj.display_name.trim();
    if (trimmedName.length > 0) {
      sanitized.display_name = trimmedName;
    }
  }
  if (typeof obj.has_avatar === "boolean") {
    sanitized.has_avatar = obj.has_avatar;
  }
  if (sanitized.has_avatar !== false && typeof obj.avatar_etag === "string") {
    const trimmedEtag = obj.avatar_etag.trim();
    if (trimmedEtag.length > 0) {
      sanitized.avatar_etag = trimmedEtag;
    }
  }
  if (scope === "channel" && !sanitized.channel_id) {
    return null;
  }
  if (scope === "direct" && !sanitized.peer_identity) {
    return null;
  }
  return sanitized;
}

/**
 * Validates and sanitizes a `message_reactions_updated` event payload.
 * Rejects objects carrying forbidden secret keys and intentionally omits
 * `reacted_by_me` (which differs per viewer).
 */
export function sanitizeMessageReactionsUpdatedPayload(
  raw: unknown,
): MessageReactionsUpdatedPayload | null {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) {
    return null;
  }
  const obj = raw as Record<string, unknown>;
  for (const key of READ_CURSOR_FORBIDDEN_KEYS) {
    if (key in obj && obj[key] !== undefined) {
      throw new Error(`forbidden key in message_reactions_updated payload: ${key}`);
    }
  }
  const message_id = typeof obj.message_id === "string" ? obj.message_id.trim() : "";
  const scope =
    typeof obj.scope === "string" && VALID_READ_CURSOR_SCOPES.has(obj.scope)
      ? (obj.scope as MessageReactionsUpdatedPayload["scope"])
      : null;
  const emoji = typeof obj.emoji === "string" ? obj.emoji.trim() : "";
  const actor = typeof obj.actor === "string" ? obj.actor.trim() : "";
  const action =
    obj.action === "added" || obj.action === "removed" ? obj.action : null;
  const count =
    typeof obj.count === "number" && Number.isFinite(obj.count) && obj.count >= 0
      ? Math.floor(obj.count)
      : null;
  const updated_at = typeof obj.updated_at === "string" ? obj.updated_at : "";

  if (!message_id || !scope || !emoji || !isValidReactionEmoji(emoji) || !actor || !action || count === null) {
    return null;
  }

  const sanitized: MessageReactionsUpdatedPayload = {
    message_id,
    scope,
    emoji,
    count,
    actor,
    action,
    updated_at,
  };
  if (typeof obj.channel_id === "string" && obj.channel_id.trim().length > 0) {
    sanitized.channel_id = obj.channel_id.trim();
  }
  if (typeof obj.peer_identity === "string" && obj.peer_identity.trim().length > 0) {
    sanitized.peer_identity = obj.peer_identity.trim();
  }
  if (scope === "channel" && !sanitized.channel_id) {
    return null;
  }
  if (scope === "direct" && !sanitized.peer_identity) {
    return null;
  }
  return sanitized;
}

/**
 * Validates and normalizes a `message_created` event message payload.
 */
function sanitizeMessagePayload(raw: unknown): ChannelMessageDTO | null {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) {
    return null;
  }
  const obj = raw as Record<string, unknown>;
  const id = typeof obj.id === "string" ? obj.id.trim() : "";
  const sender_identity = typeof obj.sender_identity === "string" ? obj.sender_identity.trim() : "";
  if (!id || !sender_identity) {
    return null;
  }
  const seq = typeof obj.seq === "number" && Number.isFinite(obj.seq) && obj.seq >= 0
    ? Math.floor(obj.seq)
    : 0;
  const format = obj.format === "markdown" ? "markdown" : "plain";
  const msg: ChannelMessageDTO = {
    id,
    seq,
    client_msg_id: typeof obj.client_msg_id === "string" ? obj.client_msg_id : "",
    scope: typeof obj.scope === "string" ? obj.scope : "channel",
    sender_identity,
    body: typeof obj.body === "string" ? obj.body : "",
    format,
    created_at: typeof obj.created_at === "string" ? obj.created_at : "",
  };
  if (typeof obj.channel_id === "string" && obj.channel_id.length > 0) {
    msg.channel_id = obj.channel_id;
  }
  if (typeof obj.sender_display_name === "string" && obj.sender_display_name.length > 0) {
    msg.sender_display_name = obj.sender_display_name;
  }
  if (typeof obj.recipient_identity === "string" && obj.recipient_identity.length > 0) {
    msg.recipient_identity = obj.recipient_identity;
  }
  if (typeof obj.reply_to_id === "string" && obj.reply_to_id.length > 0) {
    msg.reply_to_id = obj.reply_to_id;
  }
  if (typeof obj.tree_root_id === "string" && obj.tree_root_id.length > 0) {
    msg.tree_root_id = obj.tree_root_id;
  }
  if (Array.isArray(obj.attachment_ids)) {
    msg.attachment_ids = obj.attachment_ids.filter(
      (x): x is string => typeof x === "string" && x.length > 0,
    );
  }
  if (Array.isArray(obj.mention_identities)) {
    const mentions = sanitizeMentionIdentities(obj.mention_identities);
    if (mentions.length > 0) {
      msg.mention_identities = mentions;
    }
  }
  // Never propagate mention_all on direct-message scopes.
  if (msg.scope !== "direct" && obj.mention_all === true) {
    msg.mention_all = true;
  }
  if (typeof obj.edited_at === "string" && obj.edited_at.trim().length > 0) {
    msg.edited_at = obj.edited_at.trim();
  }
  if (typeof obj.deleted_at === "string" && obj.deleted_at.trim().length > 0) {
    msg.deleted_at = obj.deleted_at.trim();
  }
  if (!msg.deleted_at && Array.isArray(obj.reactions)) {
    const reactions = sanitizeReactionSummaries(obj.reactions);
    if (reactions.length > 0) {
      msg.reactions = reactions;
    }
  }
  return msg;
}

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
  message?: ChannelMessageDTO;
  reaction?: MessageReactionsUpdatedPayload;
  read_cursor?: ReadCursorUpdatedPayload;
  typing?: TypingUpdatedPayload;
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
  /**
   * Optional join JWT sent strictly via the `Authorization: Bearer <token>`
   * header over `fetch()` streaming. Never appended to URL query parameters.
   */
  bearerToken?: string | null;
  fetchImpl?: typeof fetch;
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

export interface ParsedSseFrame {
  event?: string;
  data: string;
  id?: string;
}

/**
 * Incremental zero-dependency SSE wire-format parser.
 * Preserves omission of `id:` (undefined when absent, never synthesized).
 */
export class SseLineParser {
  private buffer = "";
  private currentEvent: string | undefined = undefined;
  private currentId: string | undefined = undefined;
  private dataLines: string[] = [];

  push(chunk: string): ParsedSseFrame[] {
    if (!chunk) return [];
    this.buffer += chunk;
    const frames: ParsedSseFrame[] = [];

    let idx = 0;
    while (idx < this.buffer.length) {
      const nl = this.buffer.indexOf("\n", idx);
      const cr = this.buffer.indexOf("\r", idx);
      if (nl === -1 && cr === -1) break;
      let lineEnd: number;
      let nextIdx: number;
      if (cr !== -1 && (nl === -1 || cr < nl)) {
        lineEnd = cr;
        if (cr + 1 < this.buffer.length && this.buffer[cr + 1] === "\n") {
          nextIdx = cr + 2;
        } else if (cr + 1 === this.buffer.length) {
          // Wait for potential trailing \n of CRLF split across chunks.
          break;
        } else {
          nextIdx = cr + 1;
        }
      } else {
        lineEnd = nl;
        nextIdx = nl + 1;
      }

      const line = this.buffer.slice(idx, lineEnd);
      idx = nextIdx;
      const frame = this.processLine(line);
      if (frame) frames.push(frame);
    }

    this.buffer = this.buffer.slice(idx);
    return frames;
  }

  private processLine(line: string): ParsedSseFrame | null {
    if (line.length === 0) {
      if (this.dataLines.length === 0) {
        this.currentEvent = undefined;
        this.currentId = undefined;
        return null;
      }
      const frame: ParsedSseFrame = {
        data: this.dataLines.join("\n"),
      };
      if (this.currentEvent !== undefined) frame.event = this.currentEvent;
      if (this.currentId !== undefined) frame.id = this.currentId;
      this.currentEvent = undefined;
      this.currentId = undefined;
      this.dataLines = [];
      return frame;
    }

    // Comment / heartbeat line
    if (line.startsWith(":")) {
      return null;
    }

    const colon = line.indexOf(":");
    const field = colon === -1 ? line : line.slice(0, colon);
    let value = colon === -1 ? "" : line.slice(colon + 1);
    if (value.startsWith(" ")) {
      value = value.slice(1);
    }

    switch (field) {
      case "event":
        this.currentEvent = value;
        break;
      case "data":
        this.dataLines.push(value);
        break;
      case "id":
        if (!value.includes("\u0000")) {
          this.currentId = value;
        }
        break;
      default:
        break;
    }
    return null;
  }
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

/**
 * Returns whether an incoming SSE event frame is allowed to advance the public
 * `Last-Event-ID` cursor. Ephemeral private frames (`direct_message_created`,
 * `read_cursor_updated` with `scope: "direct"`) and frames with empty/`0` IDs
 * strictly return `false`.
 */
export function shouldAdvancePublicEventID(
  event: Pick<PublicEvent, "id" | "type" | "read_cursor" | "reaction">,
  sseId?: string | null,
): boolean {
  if (
    event.type === "direct_message_created" ||
    event.type === "direct_message_updated" ||
    event.type === "direct_message_deleted" ||
    event.type === "typing_updated"
  ) {
    return false;
  }
  if (event.type === "read_cursor_updated" && event.read_cursor?.scope === "direct") {
    return false;
  }
  if (event.type === "message_reactions_updated" && event.reaction?.scope === "direct") {
    return false;
  }
  const trimmedSseId = typeof sseId === "string" ? sseId.trim() : "";
  if (trimmedSseId.length > 0) {
    return trimmedSseId !== "0";
  }
  return typeof event.id === "number" && Number.isFinite(event.id) && event.id > 0;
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
  if (
    event.type === "message_created" ||
    event.type === "message_updated" ||
    event.type === "message_deleted"
  ) {
    const sanitizedMsg = sanitizeMessagePayload(parsed.message);
    if (!sanitizedMsg) {
      throw new Error(`invalid ${event.type} event payload`);
    }
    event.message = sanitizedMsg;
    if (!event.channel_id && sanitizedMsg.channel_id) {
      event.channel_id = sanitizedMsg.channel_id;
    }
  }
  if (
    event.type === "direct_message_created" ||
    event.type === "direct_message_updated" ||
    event.type === "direct_message_deleted"
  ) {
    const sanitizedMsg = sanitizeMessagePayload(parsed.message);
    if (!sanitizedMsg || sanitizedMsg.scope !== "direct" || !sanitizedMsg.recipient_identity) {
      throw new Error(`invalid ${event.type} event payload`);
    }
    // Enforce zero mention_all and ephemeral id: 0 on private DM events.
    delete sanitizedMsg.mention_all;
    event.id = 0;
    event.message = sanitizedMsg;
    delete event.channel_id;
  }
  if (event.type === "message_reactions_updated") {
    const sanitizedReaction = sanitizeMessageReactionsUpdatedPayload(parsed.reaction);
    if (!sanitizedReaction) {
      throw new Error("invalid message_reactions_updated event payload");
    }
    event.reaction = sanitizedReaction;
    if (sanitizedReaction.scope === "direct") {
      event.id = 0;
      delete event.channel_id;
      delete event.room_name;
    } else if (!event.channel_id && sanitizedReaction.channel_id) {
      event.channel_id = sanitizedReaction.channel_id;
    }
  }
  if (event.type === "read_cursor_updated") {
    const sanitizedCursor = sanitizeReadCursorPayload(parsed.read_cursor);
    if (!sanitizedCursor) {
      throw new Error("invalid read_cursor_updated event payload");
    }
    event.read_cursor = sanitizedCursor;
    if (!event.channel_id && sanitizedCursor.channel_id) {
      event.channel_id = sanitizedCursor.channel_id;
    }
  }
  if (event.type === "typing_updated") {
    const sanitizedTyping = sanitizeTypingUpdatedPayload(parsed.typing);
    if (!sanitizedTyping) {
      throw new Error("invalid typing_updated event payload");
    }
    event.id = 0;
    event.typing = sanitizedTyping;
    if (sanitizedTyping.scope === "direct") {
      delete event.channel_id;
      delete event.room_name;
    } else if (!event.channel_id && sanitizedTyping.channel_id) {
      event.channel_id = sanitizedTyping.channel_id;
    }
  }
  return event;
}

/**
 * Reconnecting SSE subscriber for Mumbo's `GET /api/v1/events` stream.
 * Uses `fetch()` streaming with `Authorization: Bearer <join JWT>` header ONLY
 * when a bearer token is configured (never query-string tokens).
 */
export class MumboEventStreamClient {
  private readonly streamUrl: string;
  private readonly reconnectPolicy: Partial<ReconnectPolicy>;
  private readonly eventSourceFactory?: EventSourceFactory;
  private readonly fetchImpl?: typeof fetch;
  private readonly setTimeoutFn: (fn: () => void, delayMs: number) => unknown;
  private readonly clearTimeoutFn: (handle: unknown) => void;
  private readonly randomFn: () => number;

  private readonly eventListeners = new Set<(event: PublicEvent) => void>();
  private readonly lagListeners = new Set<(lag: LagEventPayload) => void>();
  private readonly stateListeners = new Set<(state: MumboEventStreamState) => void>();
  private readonly errorListeners = new Set<(error: Error) => void>();

  private state: MumboEventStreamState = "idle";
  private lastEventId: string | null;
  private bearerToken: string | null;
  private source: EventSourceLike | null = null;
  private fetchAbort: AbortController | null = null;
  private connectionGen = 0;
  private reconnectTimer: unknown = null;
  private reconnectAttempt = 0;
  private stopped = true;

  constructor(options: MumboEventStreamOptions) {
    this.streamUrl = buildEventsStreamUrl(options.baseUrl, { types: options.types });
    this.reconnectPolicy = options.reconnectPolicy ?? DEFAULT_RECONNECT_POLICY;
    this.eventSourceFactory = options.eventSourceFactory;
    this.fetchImpl =
      options.fetchImpl ??
      (typeof globalThis.fetch === "function"
        ? (input, init) => globalThis.fetch(input, init)
        : undefined);
    this.setTimeoutFn = options.setTimeoutFn ?? ((fn, delayMs) => setTimeout(fn, delayMs));
    this.clearTimeoutFn = options.clearTimeoutFn ?? ((handle) => clearTimeout(handle as ReturnType<typeof setTimeout>));
    this.randomFn = options.randomFn ?? Math.random;
    this.lastEventId = options.lastEventId ?? null;
    const trimmedToken = options.bearerToken?.trim() ?? "";
    this.bearerToken = trimmedToken.length > 0 ? trimmedToken : null;

    if (options.onEvent) this.eventListeners.add(options.onEvent);
    if (options.onLag) this.lagListeners.add(options.onLag);
    if (options.onStateChange) this.stateListeners.add(options.onStateChange);
    if (options.onError) this.errorListeners.add(options.onError);
  }

  getBearerTokenPresent(): boolean {
    return this.bearerToken !== null;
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

  subscribeMessageEvents(listener: (event: PublicEvent) => void): () => void {
    return this.subscribe((event) => {
      if (event.type === "message_created") {
        listener(event);
      }
    });
  }

  subscribeMessageUpdatedEvents(listener: (event: PublicEvent) => void): () => void {
    return this.subscribe((event) => {
      if (event.type === "message_updated") {
        listener(event);
      }
    });
  }

  subscribeDirectMessageEvents(listener: (event: PublicEvent) => void): () => void {
    return this.subscribe((event) => {
      if (event.type === "direct_message_created") {
        listener(event);
      }
    });
  }

  subscribeDirectMessageUpdatedEvents(listener: (event: PublicEvent) => void): () => void {
    return this.subscribe((event) => {
      if (event.type === "direct_message_updated") {
        listener(event);
      }
    });
  }

  subscribeMessageDeletedEvents(listener: (event: PublicEvent) => void): () => void {
    return this.subscribe((event) => {
      if (event.type === "message_deleted") {
        listener(event);
      }
    });
  }

  subscribeDirectMessageDeletedEvents(listener: (event: PublicEvent) => void): () => void {
    return this.subscribe((event) => {
      if (event.type === "direct_message_deleted") {
        listener(event);
      }
    });
  }

  subscribeMessageReactionsUpdatedEvents(listener: (event: PublicEvent) => void): () => void {
    return this.subscribe((event) => {
      if (event.type === "message_reactions_updated") {
        listener(event);
      }
    });
  }

  subscribeReadCursorEvents(listener: (event: PublicEvent) => void): () => void {
    return this.subscribe((event) => {
      if (event.type === "read_cursor_updated") {
        listener(event);
      }
    });
  }

  subscribeTypingEvents(listener: (event: PublicEvent) => void): () => void {
    return this.subscribe((event) => {
      if (event.type === "typing_updated") {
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

  /**
   * Updates the Bearer token sent via `Authorization` header. If actively
   * running and the token changed, immediately aborts the prior connection and
   * reconnects with the updated header (never query-string tokens).
   */
  setBearerToken(token: string | null): void {
    const trimmed = token?.trim() ?? "";
    const next = trimmed.length > 0 ? trimmed : null;
    if (this.bearerToken === next) return;
    this.bearerToken = next;
    if (!this.stopped) {
      this.reconnectAttempt = 0;
      this.clearReconnectTimer();
      this.openConnection("reconnecting");
    }
  }

  start(): void {
    if (!this.stopped && (this.source !== null || this.fetchAbort !== null)) {
      return;
    }
    this.stopped = false;
    this.reconnectAttempt = 0;
    this.clearReconnectTimer();
    this.openConnection("connecting");
  }

  stop(): void {
    this.stopped = true;
    this.bearerToken = null;
    this.connectionGen += 1;
    this.clearReconnectTimer();
    this.closeActiveSource();
    this.setState("closed");
  }

  private openConnection(initialState: "connecting" | "reconnecting"): void {
    this.closeActiveSource();
    const gen = ++this.connectionGen;
    this.setState(initialState);

    // Strictly use fetch() streaming with Authorization: Bearer header whenever
    // a bearerToken is set OR when fetchImpl is preferred without a custom EventSourceFactory.
    const mustUseFetchStream = this.bearerToken !== null || (!this.eventSourceFactory && Boolean(this.fetchImpl));
    if (mustUseFetchStream) {
      if (!this.fetchImpl) {
        this.emitError(new Error("fetch is required for authenticated header-only SSE streaming"));
        this.scheduleReconnect();
        return;
      }
      void this.runFetchStream(gen);
      return;
    }

    const factory = this.eventSourceFactory ?? defaultEventSourceFactory;
    let es: EventSourceLike;
    try {
      es = factory(this.streamUrl, { lastEventId: this.lastEventId });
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

  private async runFetchStream(gen: number): Promise<void> {
    const fetchFn = this.fetchImpl;
    if (!fetchFn) return;
    const abort = new AbortController();
    this.fetchAbort = abort;

    const headers: Record<string, string> = {
      Accept: "text/event-stream",
    };
    if (this.bearerToken) {
      headers.Authorization = `Bearer ${this.bearerToken}`;
    }
    if (this.lastEventId) {
      headers["Last-Event-ID"] = this.lastEventId;
    }

    try {
      const response = await fetchFn(this.streamUrl, {
        method: "GET",
        headers,
        cache: "no-store",
        signal: abort.signal,
      });
      if (this.stopped || gen !== this.connectionGen || abort.signal.aborted) {
        return;
      }
      if (!response.ok || !response.body) {
        throw new Error(`SSE stream HTTP ${response.status}`);
      }
      this.reconnectAttempt = 0;
      this.setState("open");

      const reader = response.body.getReader();
      const decoder = new TextDecoder("utf-8");
      const parser = new SseLineParser();

      while (!this.stopped && gen === this.connectionGen && !abort.signal.aborted) {
        const { done, value } = await reader.read();
        if (done) break;
        if (this.stopped || gen !== this.connectionGen || abort.signal.aborted) {
          try {
            await reader.cancel();
          } catch {
            // Ignore reader cancel errors.
          }
          return;
        }
        const text = decoder.decode(value, { stream: true });
        const frames = parser.push(text);
        for (const frame of frames) {
          if (this.stopped || gen !== this.connectionGen) return;
          if (frame.event === "lag") {
            this.handleLagFrame({
              data: frame.data,
              lastEventId: frame.id,
              type: frame.event,
            });
          } else {
            this.handlePublicEventFrame(
              {
                data: frame.data,
                lastEventId: frame.id,
                type: frame.event,
              },
              frame.event,
            );
          }
        }
      }
      const tail = decoder.decode();
      if (tail && !this.stopped && gen === this.connectionGen) {
        const frames = parser.push(tail);
        for (const frame of frames) {
          if (frame.event === "lag") {
            this.handleLagFrame({ data: frame.data, lastEventId: frame.id, type: frame.event });
          } else {
            this.handlePublicEventFrame(
              { data: frame.data, lastEventId: frame.id, type: frame.event },
              frame.event,
            );
          }
        }
      }
      if (!this.stopped && gen === this.connectionGen) {
        this.closeActiveSource();
        this.scheduleReconnect();
      }
    } catch (err) {
      if (this.stopped || gen !== this.connectionGen || abort.signal.aborted) {
        return;
      }
      this.emitError(err instanceof Error ? err : new Error(String(err)));
      this.closeActiveSource();
      this.scheduleReconnect();
    } finally {
      if (this.fetchAbort === abort) {
        this.fetchAbort = null;
      }
    }
  }

  private handlePublicEventFrame(msg: EventSourceMessageLike, fallbackType?: string): void {
    let event: PublicEvent;
    try {
      event = parsePublicEvent(msg.data, fallbackType);
    } catch (err) {
      this.emitError(err instanceof Error ? err : new Error(String(err)));
      return;
    }

    if (shouldAdvancePublicEventID(event, msg.lastEventId)) {
      const frameId =
        typeof msg.lastEventId === "string" && msg.lastEventId.trim().length > 0
          ? msg.lastEventId.trim()
          : event.id > 0
            ? String(event.id)
            : null;
      if (frameId !== null && frameId !== "0") {
        this.recordLastEventId(frameId);
      }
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
    const abort = this.fetchAbort;
    this.fetchAbort = null;
    if (abort) {
      abort.abort();
    }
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
