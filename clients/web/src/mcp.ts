/**
 * Mumbo Web MCP (Model Context Protocol, spec 2025-03-26) client and
 * canonical client debug bridge. Zero runtime dependencies.
 *
 * Compatible with TypeScript `strict: true` + `verbatimModuleSyntax: true`
 * and Node 22+/24+ native type stripping.
 */

import { buildChannelTree } from "./index.ts";
import type { Channel } from "./index.ts";

export const MCP_PROTOCOL_VERSION = "2025-03-26";
export const JSONRPC_VERSION = "2.0";

export type JsonRpcId = string | number | null;

export interface JsonRpcRequest {
  jsonrpc: "2.0";
  id?: JsonRpcId;
  method: string;
  params?: Record<string, unknown>;
}

export interface JsonRpcError {
  code: number;
  message: string;
  data?: unknown;
}

export interface JsonRpcResponse {
  jsonrpc: "2.0";
  id: JsonRpcId;
  result?: unknown;
  error?: JsonRpcError;
}

export interface McpToolDefinition {
  name: string;
  description?: string;
  inputSchema: Record<string, unknown>;
}

export interface McpResourceDefinition {
  uri: string;
  name: string;
  mimeType?: string;
  description?: string;
}

export interface McpPromptArgument {
  name: string;
  description?: string;
  required?: boolean;
}

export interface McpPromptDefinition {
  name: string;
  description?: string;
  arguments?: McpPromptArgument[];
}

export interface McpContentBlock {
  type: "text";
  text: string;
}

export interface McpToolResult {
  content: McpContentBlock[];
  structuredContent?: unknown;
  isError?: boolean;
}

export interface McpInitializeResult {
  protocolVersion: string;
  capabilities: Record<string, unknown>;
  serverInfo: {
    name: string;
    version: string;
  };
  instructions?: string;
}

export type TalkingState = "passive" | "talking";

export type ChannelPresentationKind =
  | "channel"
  | "password_channel"
  | "category_folder"
  | "restricted_channel";

export type MessageScope = "channel" | "direct";

export type ReactionAction = "add" | "remove";

export type VoiceAITier = "off" | "standard" | "enhanced" | "ultra";

export type VoiceAIBvcLevel = "off" | "low" | "medium" | "high";

export type VoiceAIAecMode = "software_aec3" | "system" | "off";

export type LoopbackMode = "off" | "local" | "server";

export type LiveStageLayoutMode = "hidden" | "grid" | "spotlight";

export type LiveStageStreamSource = "screen_share" | "whip";

export type LiveStageStreamStatus = "live" | "pending" | "ended";

export interface MessageReactionSummary {
  emoji: string;
  count: number;
  reacted_by_me: boolean;
}

export interface VoiceAISnapshot {
  tier: VoiceAITier;
  bvc_level: VoiceAIBvcLevel;
  aec_mode: VoiceAIAecMode;
  rnnoise_enabled: boolean;
  priority_ducking_enabled: boolean;
  duck_factor: number;
  tts_enabled: boolean;
  runtime_active: boolean;
  fallback_reason: string | null;
}

export interface LoopbackSnapshot {
  mode: LoopbackMode;
  gain: number;
  is_active: boolean;
  output_muted: boolean;
  latency_ms?: number;
}

export interface LiveStageStreamSnapshot {
  id: string;
  participant_identity: string;
  source: LiveStageStreamSource;
  title: string;
  status: LiveStageStreamStatus;
}

export interface LiveStageSnapshot {
  layout_mode: LiveStageLayoutMode;
  focused_stream_id?: string;
  streams: LiveStageStreamSnapshot[];
  stream_count: number;
}

export interface SocialRelationSnapshot {
  identity: string;
  is_friend: boolean;
  is_ignored: boolean;
  alias?: string;
  note?: string;
}

export type MediaConnectionQuality = "unknown" | "excellent" | "good" | "poor" | "lost";

export type MediaTransportType = "unknown" | "udp" | "tcp" | "turn" | "webtransport";

export type MediaICEState =
  | "unknown"
  | "new"
  | "checking"
  | "connected"
  | "completed"
  | "disconnected"
  | "failed"
  | "closed";

export type AudioDirection = "input" | "output";

export type DiagnosticsLogLevel = "verbose" | "debug" | "info" | "warning" | "error";

export type DiagnosticsLogCategory =
  | "session"
  | "transport"
  | "audio"
  | "rack"
  | "network"
  | "ui"
  | "mcp"
  | "security";

/**
 * 32-bucket logarithmic callback latency histogram snapshot.
 * Contains only aggregate counts and microsecond durations — never audio samples.
 */
export interface AudioLatencyHistogramSnapshot {
  sample_count: number;
  avg_us: number;
  max_us: number;
  p95_us: number;
  p99_us: number;
  buckets: number[];
}

/**
 * 5s bidirectional audio callback watchdog snapshot.
 */
export interface AudioWatchdogSnapshot {
  is_active: boolean;
  is_monitoring: boolean;
  stall_threshold_ms: number;
  stalled_directions: AudioDirection[];
  backoff_attempt: number;
  next_recovery_allowed_in_ms: number;
  alert_emitted: boolean;
  input_ms_since_last_callback: number | null;
  output_ms_since_last_callback: number | null;
}

/**
 * Strictly redacted audio health snapshot exposed by `get_audio_health` and
 * `mumbo-client://audio-health`.
 */
export interface AudioHealthSnapshot {
  watchdog: AudioWatchdogSnapshot;
  input_latency: AudioLatencyHistogramSnapshot;
  output_latency: AudioLatencyHistogramSnapshot;
  updated_at: string;
}

/**
 * Structured, strictly redacted diagnostics log record.
 */
export interface DiagnosticsLogEntry {
  sequence_id: number;
  timestamp: string;
  level: DiagnosticsLogLevel;
  category: DiagnosticsLogCategory;
  message: string;
  metadata: Record<string, string>;
}

/**
 * Standardized cross-platform client media QoS snapshot aligned with
 * `protocol/openapi.yaml`. Contains only aggregated network metrics and
 * coarse transport/ICE state enums; never exposes candidate IPs, TURN
 * credentials, or room JWTs.
 */
export interface MediaQoSSnapshot {
  connection_quality: MediaConnectionQuality;
  rtt_ms: number | null;
  jitter_ms: number | null;
  packet_loss_ratio: number | null;
  bitrate_kbps: number | null;
  audio_codec: string | null;
  transport_type: MediaTransportType;
  ice_state: MediaICEState;
  updated_at: string;
}

export interface WebParticipant {
  id: string;
  display_name: string;
  channel_id: string;
  is_muted: boolean;
  is_deafened: boolean;
  talking_state: TalkingState;
}

export type WebConnectionState =
  | { status: "disconnected" }
  | { status: "connecting"; room_name: string }
  | { status: "connected"; room_name: string }
  | { status: "failed"; message: string };

export interface WebClientDebugEvent {
  id: number;
  timestamp: string;
  type: string;
  summary: string;
  data?: Record<string, unknown>;
}

export interface WebClientDebugState {
  platform: string;
  server_url: string | null;
  connection_state: WebConnectionState;
  selected_channel_id: string | null;
  identity: string | null;
  is_muted: boolean;
  is_deafened: boolean;
  transmit_mode: "vad" | "ptt";
  is_transmitting: boolean;
  channel_count: number;
  participant_count: number;
  chat_count: number;
  bookmark_count: number;
  event_count: number;
  dm_count: number;
  total_unread_count: number;
  total_unread_mention_count: number;
  loopback_mode: LoopbackMode;
  stage_layout_mode: LiveStageLayoutMode;
  voice_ai_tier: VoiceAITier;
}

export interface MumboServerMCPClientOptions {
  authToken?: string;
  fetchImpl?: typeof fetch;
}

/**
 * Streamable HTTP MCP client for `mumbo-server` (`/mcp`).
 */
export class MumboServerMCPClient {
  private readonly endpointUrl: string;
  private readonly authToken?: string;
  private readonly fetchImpl: typeof fetch;
  private sessionId: string | null = null;
  private nextId = 1;

  constructor(endpointUrl: string, options: MumboServerMCPClientOptions = {}) {
    this.endpointUrl = endpointUrl.replace(/\/+$/, "");
    this.authToken = options.authToken;
    this.fetchImpl = options.fetchImpl ?? fetch;
  }

  get currentSessionId(): string | null {
    return this.sessionId;
  }

  async initialize(clientInfo = { name: "mumbo-web", version: "0.1.0" }): Promise<McpInitializeResult> {
    const result = await this.rpc<McpInitializeResult>("initialize", {
      protocolVersion: MCP_PROTOCOL_VERSION,
      capabilities: {},
      clientInfo,
    });
    await this.notify("notifications/initialized");
    return result;
  }

  async ping(): Promise<Record<string, never>> {
    return this.rpc<Record<string, never>>("ping");
  }

  async listTools(): Promise<{ tools: McpToolDefinition[] }> {
    return this.rpc<{ tools: McpToolDefinition[] }>("tools/list");
  }

  async callTool(name: string, args: Record<string, unknown> = {}): Promise<McpToolResult> {
    return this.rpc<McpToolResult>("tools/call", { name, arguments: args });
  }

  async listResources(): Promise<{ resources: McpResourceDefinition[] }> {
    return this.rpc<{ resources: McpResourceDefinition[] }>("resources/list");
  }

  async readResource(uri: string): Promise<{ contents: Array<{ uri: string; mimeType?: string; text?: string }> }> {
    return this.rpc("resources/read", { uri });
  }

  async listPrompts(): Promise<{ prompts: McpPromptDefinition[] }> {
    return this.rpc<{ prompts: McpPromptDefinition[] }>("prompts/list");
  }

  async getPrompt(
    name: string,
    args: Record<string, string> = {},
  ): Promise<{ description?: string; messages: Array<{ role: string; content: McpContentBlock }> }> {
    return this.rpc("prompts/get", { name, arguments: args });
  }

  async closeSession(): Promise<void> {
    const headers: Record<string, string> = {};
    if (this.authToken) headers.Authorization = `Bearer ${this.authToken}`;
    if (this.sessionId) headers["Mcp-Session-Id"] = this.sessionId;
    await this.fetchImpl(this.endpointUrl, { method: "DELETE", headers });
    this.sessionId = null;
  }

  private async notify(method: string, params?: Record<string, unknown>): Promise<void> {
    const headers: Record<string, string> = {
      "Content-Type": "application/json",
      Accept: "application/json",
    };
    if (this.authToken) headers.Authorization = `Bearer ${this.authToken}`;
    if (this.sessionId) headers["Mcp-Session-Id"] = this.sessionId;

    const payload: JsonRpcRequest = { jsonrpc: JSONRPC_VERSION, method };
    if (params !== undefined) payload.params = params;

    const res = await this.fetchImpl(this.endpointUrl, {
      method: "POST",
      headers,
      body: JSON.stringify(payload),
    });
    const sid = res.headers.get("Mcp-Session-Id");
    if (sid) this.sessionId = sid;
  }

  private async rpc<T>(method: string, params?: Record<string, unknown>): Promise<T> {
    const id = this.nextId++;
    const headers: Record<string, string> = {
      "Content-Type": "application/json",
      Accept: "application/json",
    };
    if (this.authToken) headers.Authorization = `Bearer ${this.authToken}`;
    if (this.sessionId) headers["Mcp-Session-Id"] = this.sessionId;

    const payload: JsonRpcRequest = { jsonrpc: JSONRPC_VERSION, id, method };
    if (params !== undefined) payload.params = params;

    const res = await this.fetchImpl(this.endpointUrl, {
      method: "POST",
      headers,
      body: JSON.stringify(payload),
    });
    const sid = res.headers.get("Mcp-Session-Id");
    if (sid) this.sessionId = sid;

    if (!res.ok) {
      throw new Error(`MCP HTTP ${res.status}: ${await res.text()}`);
    }

    const body = (await res.json()) as JsonRpcResponse;
    if (body.error) {
      throw new Error(`MCP RPC error ${body.error.code}: ${body.error.message}`);
    }
    return body.result as T;
  }
}

const MAX_EVENT_LOG_CAPACITY = 256;
const MAX_DIAGNOSTICS_LOG_CAPACITY = 512;
const MAX_CHAT_HISTORY = 256;
const MAX_DM_LIST_LIMIT = 200;
const DEFAULT_EVENT_LIMIT = 50;
const AUDIO_HEALTH_BUCKET_COUNT = 32;
const DEFAULT_WATCHDOG_STALL_THRESHOLD_MS = 5000;
const REDACTED_VALUE = "<redacted>";
const REDACTED_IP = "<redacted-ip>";

const VOICE_AI_TIERS: readonly VoiceAITier[] = ["off", "standard", "enhanced", "ultra"];
const VOICE_AI_BVC_LEVELS: readonly VoiceAIBvcLevel[] = ["off", "low", "medium", "high"];
const VOICE_AI_AEC_MODES: readonly VoiceAIAecMode[] = ["software_aec3", "system", "off"];
const LOOPBACK_MODES: readonly LoopbackMode[] = ["off", "local", "server"];
const STAGE_LAYOUT_MODES: readonly LiveStageLayoutMode[] = ["hidden", "grid", "spotlight"];
const LIVE_STAGE_SOURCES: readonly LiveStageStreamSource[] = ["screen_share", "whip"];
const LIVE_STAGE_STATUSES: readonly LiveStageStreamStatus[] = ["live", "pending", "ended"];

const LOG_LEVEL_RANK: Record<DiagnosticsLogLevel, number> = {
  verbose: 0,
  debug: 1,
  info: 2,
  warning: 3,
  error: 4,
};

const VALID_LOG_LEVELS: readonly DiagnosticsLogLevel[] = [
  "verbose",
  "debug",
  "info",
  "warning",
  "error",
];

const VALID_LOG_CATEGORIES: readonly DiagnosticsLogCategory[] = [
  "session",
  "transport",
  "audio",
  "rack",
  "network",
  "ui",
  "mcp",
  "security",
];

const SENSITIVE_DIAGNOSTICS_KEYS = new Set<string>([
  "token",
  "jwt",
  "password",
  "secret",
  "authorization",
  "api_key",
  "apikey",
  "access_token",
  "refresh_token",
  "livekit_api_secret",
  "mumbo_mcp_auth_token",
  "stream_key",
  "streamkey",
  "whip_url",
  "whipurl",
  "ingest_url",
  "ingesturl",
  "message_text",
  "dm_text",
  "pcm",
  "audio_samples",
  "samples",
  "raw_audio",
  "ip",
  "client_ip",
  "remote_ip",
  "candidate_ip",
  "turn_credential",
]);

const BEARER_REGEX = /\b(Bearer)\s+([^\s,;"'<>\]\)]+)/gi;
const JWT_REGEX = /(?<![A-Za-z0-9_-])eyJ[A-Za-z0-9_-]+={0,2}\.[A-Za-z0-9_-]+={0,2}\.[A-Za-z0-9_-]+={0,2}(?![A-Za-z0-9_=-])/g;
const KEY_VALUE_SECRET_REGEX =
  /(?<![A-Za-z0-9_])(livekit[_-]api[_-]secret|mumbo[_-]mcp[_-]auth[_-]token|access[_-]token|refresh[_-]token|turn[_-]credential|audio[_-]samples|raw[_-]audio|stream[_-]?key|whip[_-]?url|ingest[_-]?url|api[_-]?key|password|secret|token|jwt|pcm)(\s*=\s*)("[^"]*"|'[^']*'|\[[^\]]*\]|[^\s&,;"'<>\]\)]+)/gi;
const COLON_SECRET_REGEX =
  /(?<![A-Za-z0-9_])(["']?(?:livekit[_-]api[_-]secret|mumbo[_-]mcp[_-]auth[_-]token|access[_-]token|refresh[_-]token|turn[_-]credential|audio[_-]samples|raw[_-]audio|stream[_-]?key|whip[_-]?url|ingest[_-]?url|api[_-]?key|password|secret|token|jwt|pcm)["']?)(\s*:\s*)("[^"]*"|'[^']*'|\[[^\]]*\]|[^\s&,;"'<>\]\)]+)/gi;
const IPV4_REGEX =
  /(?<![\d.])(?:(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\.){3}(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(?![\d.])/g;
const IPV6_REGEX =
  /(?<![A-Za-z0-9:])(?:(?:(?:[0-9a-fA-F]{1,4}:){6}|::(?:[0-9a-fA-F]{1,4}:){0,5}|(?:[0-9a-fA-F]{1,4}:){1,4}:(?:[0-9a-fA-F]{1,4}:){0,4})(?:(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\.){3}(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(?!\d)|(?:[0-9a-fA-F]{1,4}:){7}[0-9a-fA-F]{1,4}|(?:[0-9a-fA-F]{1,4}:){1,7}:|:(?::[0-9a-fA-F]{1,4}){1,7}|(?:[0-9a-fA-F]{1,4}:){1,6}:[0-9a-fA-F]{1,4}|(?:[0-9a-fA-F]{1,4}:){1,5}(?::[0-9a-fA-F]{1,4}){1,2}|(?:[0-9a-fA-F]{1,4}:){1,4}(?::[0-9a-fA-F]{1,4}){1,3}|(?:[0-9a-fA-F]{1,4}:){1,3}(?::[0-9a-fA-F]{1,4}){1,4}|(?:[0-9a-fA-F]{1,4}:){1,2}(?::[0-9a-fA-F]{1,4}){1,5}|[0-9a-fA-F]{1,4}:(?:(?::[0-9a-fA-F]{1,4}){1,6}))(?:%[A-Za-z0-9_.-]+)?(?![A-Za-z0-9:])/g;

function normalizeKey(key: string): string {
  return key.trim().toLowerCase().replace(/-/g, "_");
}

function isSensitiveDiagnosticsKey(key: string): boolean {
  return SENSITIVE_DIAGNOSTICS_KEYS.has(normalizeKey(key));
}

function replaceQuotedSecret(_match: string, prefix: string, sep: string, rawValue: string): string {
  if (rawValue.length >= 2 && rawValue.startsWith('"') && rawValue.endsWith('"')) {
    return `${prefix}${sep}"${REDACTED_VALUE}"`;
  }
  if (rawValue.length >= 2 && rawValue.startsWith("'") && rawValue.endsWith("'")) {
    return `${prefix}${sep}'${REDACTED_VALUE}'`;
  }
  return `${prefix}${sep}${REDACTED_VALUE}`;
}

function redactDiagnosticsText(input: string): string {
  if (!input) return input;
  let out = input.replace(BEARER_REGEX, `$1 ${REDACTED_VALUE}`);
  out = out.replace(KEY_VALUE_SECRET_REGEX, replaceQuotedSecret);
  out = out.replace(COLON_SECRET_REGEX, replaceQuotedSecret);
  out = out.replace(JWT_REGEX, REDACTED_VALUE);
  out = out.replace(IPV6_REGEX, REDACTED_IP);
  out = out.replace(IPV4_REGEX, REDACTED_IP);
  return out;
}

function redactDiagnosticsMetadata(metadata: Record<string, string>): Record<string, string> {
  const sanitized: Record<string, string> = {};
  for (const [key, value] of Object.entries(metadata)) {
    if (isSensitiveDiagnosticsKey(key)) {
      sanitized[key] = REDACTED_VALUE;
    } else {
      sanitized[key] = redactDiagnosticsText(String(value));
    }
  }
  return sanitized;
}

function sanitizeFiniteNonNegative(value: number): number {
  return Number.isFinite(value) && value >= 0 ? value : 0;
}

function emptyLatencyHistogram(): AudioLatencyHistogramSnapshot {
  return {
    sample_count: 0,
    avg_us: 0,
    max_us: 0,
    p95_us: 0,
    p99_us: 0,
    buckets: new Array<number>(AUDIO_HEALTH_BUCKET_COUNT).fill(0),
  };
}

function sanitizeLatencyHistogram(h: AudioLatencyHistogramSnapshot): AudioLatencyHistogramSnapshot {
  const buckets = new Array<number>(AUDIO_HEALTH_BUCKET_COUNT).fill(0);
  const limit = Math.min(h.buckets.length, AUDIO_HEALTH_BUCKET_COUNT);
  for (let i = 0; i < limit; i++) {
    const val = h.buckets[i];
    buckets[i] = Number.isFinite(val) && val > 0 ? Math.floor(val) : 0;
  }
  const p95 = sanitizeFiniteNonNegative(h.p95_us);
  const p99 = Math.max(p95, sanitizeFiniteNonNegative(h.p99_us));
  return {
    sample_count: Number.isFinite(h.sample_count) && h.sample_count > 0 ? Math.floor(h.sample_count) : 0,
    avg_us: sanitizeFiniteNonNegative(h.avg_us),
    max_us: sanitizeFiniteNonNegative(h.max_us),
    p95_us: p95,
    p99_us: p99,
    buckets,
  };
}

function defaultWatchdogSnapshot(): AudioWatchdogSnapshot {
  return {
    is_active: false,
    is_monitoring: false,
    stall_threshold_ms: DEFAULT_WATCHDOG_STALL_THRESHOLD_MS,
    stalled_directions: [],
    backoff_attempt: 0,
    next_recovery_allowed_in_ms: 0,
    alert_emitted: false,
    input_ms_since_last_callback: null,
    output_ms_since_last_callback: null,
  };
}

function sanitizeAudioHealth(snapshot: AudioHealthSnapshot): AudioHealthSnapshot {
  const stalledSet = new Set<AudioDirection>();
  for (const dir of snapshot.watchdog.stalled_directions) {
    if (dir === "input" || dir === "output") stalledSet.add(dir);
  }
  const stalledDirections: AudioDirection[] = Array.from(stalledSet).sort();
  const w = snapshot.watchdog;
  const inputMs =
    w.input_ms_since_last_callback === null
      ? null
      : Math.floor(sanitizeFiniteNonNegative(w.input_ms_since_last_callback));
  const outputMs =
    w.output_ms_since_last_callback === null
      ? null
      : Math.floor(sanitizeFiniteNonNegative(w.output_ms_since_last_callback));
  return {
    watchdog: {
      is_active: w.is_active === true,
      is_monitoring: w.is_monitoring === true,
      stall_threshold_ms:
        Number.isFinite(w.stall_threshold_ms) && w.stall_threshold_ms > 0
          ? Math.floor(w.stall_threshold_ms)
          : DEFAULT_WATCHDOG_STALL_THRESHOLD_MS,
      stalled_directions: stalledDirections,
      backoff_attempt:
        Number.isFinite(w.backoff_attempt) && w.backoff_attempt > 0
          ? Math.floor(w.backoff_attempt)
          : 0,
      next_recovery_allowed_in_ms: Math.floor(
        sanitizeFiniteNonNegative(w.next_recovery_allowed_in_ms),
      ),
      alert_emitted: w.alert_emitted === true,
      input_ms_since_last_callback: inputMs,
      output_ms_since_last_callback: outputMs,
    },
    input_latency: sanitizeLatencyHistogram(snapshot.input_latency),
    output_latency: sanitizeLatencyHistogram(snapshot.output_latency),
    updated_at: snapshot.updated_at || new Date().toISOString(),
  };
}

function inferLogCategory(eventType: string): DiagnosticsLogCategory {
  if (
    eventType.startsWith("audio_") ||
    eventType === "transmit_mode_changed" ||
    eventType.startsWith("loopback_") ||
    eventType.startsWith("voice_ai_") ||
    eventType === "participant_audio_updated"
  ) {
    return "audio";
  }
  if (
    eventType === "connected" ||
    eventType === "disconnected" ||
    eventType === "rpc_simulated"
  ) {
    return "transport";
  }
  if (eventType.startsWith("mcp_") || eventType === "session_initialized") {
    return "mcp";
  }
  if (eventType.startsWith("live_stage_")) {
    return "ui";
  }
  return "session";
}

function parseLogLevel(raw: string): DiagnosticsLogLevel | null {
  const norm = raw.trim().toLowerCase();
  return (VALID_LOG_LEVELS as readonly string[]).includes(norm)
    ? (norm as DiagnosticsLogLevel)
    : null;
}

function parseLogCategory(raw: string): DiagnosticsLogCategory | null {
  const norm = raw.trim().toLowerCase();
  return (VALID_LOG_CATEGORIES as readonly string[]).includes(norm)
    ? (norm as DiagnosticsLogCategory)
    : null;
}

const ERR_PARSE = -32700;
const ERR_INVALID_REQUEST = -32600;
const ERR_METHOD_NOT_FOUND = -32601;
const ERR_INVALID_PARAMS = -32602;

interface ChannelPresentationMeta {
  has_password: boolean;
  my_permissions?: Record<string, unknown>;
}

interface CachedMessage {
  id: string;
  numeric_id: number | null;
  scope: MessageScope;
  channel_id: string | null;
  peer_identity: string | null;
  sender: string;
  text: string;
  transport_mode: string | null;
  reply_to_id: string | null;
  attachment_ids: string[];
  reactions: Map<string, Set<string>>;
  edited_at_ms: number | null;
  deleted: boolean;
  deleted_at_ms: number | null;
  timestamp: string;
  timestamp_ms: number;
  mentioned_me: boolean;
}

interface SocialRelationEntry {
  identity: string;
  is_friend: boolean;
  is_ignored: boolean;
  alias: string | null;
  note: string | null;
}

/**
 * In-browser canonical Mumbo Client MCP Debug Bridge (v2).
 * Implements all 35 canonical tools, 12 resources, and 2 prompts.
 */
export class MumboWebClientMCPBridge {
  private readonly platform: string;
  private serverUrl: string | null;
  private connectionState: WebConnectionState = { status: "disconnected" };
  private selectedChannelId: string | null = null;
  private identity: string | null = null;
  private isMuted = false;
  private isDeafened = false;
  private transmitMode: "vad" | "ptt" = "vad";
  private isTransmitting = false;
  private channels: Channel[] = [];
  private channelMeta = new Map<string, ChannelPresentationMeta>();
  private participants: WebParticipant[] = [];
  private chatMessages: CachedMessage[] = [];
  private dmMessagesByPeer = new Map<string, CachedMessage[]>();
  private activeTypers = new Map<string, Set<string>>();
  private channelReadCursors = new Map<string, string>();
  private dmReadCursors = new Map<string, string>();
  private channelUnreadCounts = new Map<string, number>();
  private channelUnreadMentionCounts = new Map<string, number>();
  private dmUnreadCounts = new Map<string, number>();
  private pendingNotificationDestination: string | null = null;
  private socialRelations = new Map<string, SocialRelationEntry>();
  private ignoredIdentities = new Set<string>();
  private pinnedChannelIds = new Set<string>();
  private hiddenChannelIds = new Set<string>();
  private showHiddenChannels = false;
  private voiceAi: VoiceAISnapshot = {
    tier: "off",
    bvc_level: "off",
    aec_mode: "software_aec3",
    rnnoise_enabled: false,
    priority_ducking_enabled: false,
    duck_factor: 0.35,
    tts_enabled: false,
    runtime_active: false,
    fallback_reason: null,
  };
  private loopback: { mode: LoopbackMode; gain: number; latency_ms: number | null } = {
    mode: "off",
    gain: 1.0,
    latency_ms: null,
  };
  private stageLayoutMode: LiveStageLayoutMode = "hidden";
  private focusedStreamId: string | null = null;
  private liveStreams = new Map<string, LiveStageStreamSnapshot>();
  private participantAudio = new Map<string, { local_muted: boolean; local_volume: number }>();
  private inputDevices = [
    { id: "default-input", name: "System Default Microphone", kind: "input" },
    { id: "loopback-input", name: "Loopback Virtual Mic", kind: "input" },
  ];
  private outputDevices = [
    { id: "default-output", name: "System Default Speaker", kind: "output" },
    { id: "loopback-output", name: "Loopback Virtual Output", kind: "output" },
  ];
  private selectedInputDeviceId: string | null = "default-input";
  private selectedOutputDeviceId: string | null = "default-output";
  private bookmarks: Array<{
    id: string;
    name: string;
    base_url: string;
    identity: string;
    display_name: string;
  }> = [];
  private events: WebClientDebugEvent[] = [];
  private diagnosticsLogs: DiagnosticsLogEntry[] = [];
  private mediaQoS: MediaQoSSnapshot | null = null;
  private audioHealth: AudioHealthSnapshot | null = null;
  private nextEventId = 1;
  private nextDiagnosticsLogId = 1;
  private nextChatId = 1;
  private nextDmId = 1;

  constructor(options: { platform?: string; serverUrl?: string | null } = {}) {
    this.platform = options.platform ?? "web";
    this.serverUrl = options.serverUrl ?? null;
    this.recordEvent("session_initialized", "MumboWebClientMCPBridge ready");
  }

  getMediaQoS(): MediaQoSSnapshot | null {
    return this.mediaQoS;
  }

  setMediaQoS(snapshot: MediaQoSSnapshot | null): void {
    this.mediaQoS = snapshot;
  }

  getAudioHealth(): AudioHealthSnapshot | null {
    return this.audioHealth;
  }

  setAudioHealth(snapshot: AudioHealthSnapshot | null): void {
    this.audioHealth = snapshot === null ? null : sanitizeAudioHealth(snapshot);
  }

  recordDiagnosticsLog(
    level: DiagnosticsLogLevel,
    category: DiagnosticsLogCategory,
    message: string,
    metadata: Record<string, string> = {},
  ): DiagnosticsLogEntry {
    const entry: DiagnosticsLogEntry = {
      sequence_id: this.nextDiagnosticsLogId++,
      timestamp: new Date().toISOString(),
      level,
      category,
      message: redactDiagnosticsText(message),
      metadata: redactDiagnosticsMetadata(metadata),
    };
    if (this.diagnosticsLogs.length >= MAX_DIAGNOSTICS_LOG_CAPACITY) {
      this.diagnosticsLogs.shift();
    }
    this.diagnosticsLogs.push(entry);
    return entry;
  }

  private buildAudioHealthPayload(): Record<string, unknown> {
    if (this.audioHealth !== null) {
      return {
        available: true,
        connection_state: this.connectionState,
        watchdog: this.audioHealth.watchdog,
        latency: {
          input: this.audioHealth.input_latency,
          output: this.audioHealth.output_latency,
        },
        updated_at: this.audioHealth.updated_at,
      };
    }
    return {
      available: false,
      connection_state: this.connectionState,
      watchdog: defaultWatchdogSnapshot(),
      latency: {
        input: emptyLatencyHistogram(),
        output: emptyLatencyHistogram(),
      },
      updated_at: new Date().toISOString(),
    };
  }

  isIdentityIgnored(identity: string): boolean {
    return this.ignoredIdentities.has(identity.trim());
  }

  getState(): WebClientDebugState {
    const unread = this.computeUnreadTotals();
    return {
      platform: this.platform,
      server_url: this.serverUrl,
      connection_state: this.connectionState,
      selected_channel_id: this.selectedChannelId,
      identity: this.identity,
      is_muted: this.isMuted,
      is_deafened: this.isDeafened,
      transmit_mode: this.transmitMode,
      is_transmitting: this.isTransmitting,
      channel_count: this.channels.length,
      participant_count: this.participants.length,
      chat_count: this.chatMessages.length,
      bookmark_count: this.bookmarks.length,
      event_count: this.events.length,
      dm_count: this.totalDmCount(),
      total_unread_count: unread.total_unread_count,
      total_unread_mention_count: unread.total_unread_mention_count,
      loopback_mode: this.loopback.mode,
      stage_layout_mode: this.stageLayoutMode,
      voice_ai_tier: this.voiceAi.tier,
    };
  }

  /**
   * Attaches this debug bridge to `globalThis.__MUMBO_MCP__` for DevTools and
   * AI browser agents.
   */
  attachGlobalDebugBridge(): void {
    (globalThis as Record<string, unknown>).__MUMBO_MCP__ = this;
  }

  handleJson(raw: string): string | null {
    let parsed: unknown;
    try {
      parsed = JSON.parse(raw);
    } catch (err) {
      return JSON.stringify(errorResponse(null, ERR_PARSE, `parse error: ${String(err)}`));
    }

    if (Array.isArray(parsed)) {
      if (parsed.length === 0) {
        return JSON.stringify(errorResponse(null, ERR_INVALID_REQUEST, "empty JSON-RPC batch"));
      }
      const responses: JsonRpcResponse[] = [];
      for (const item of parsed) {
        const res = this.handleRequest(item as JsonRpcRequest);
        if (res !== null) responses.push(res);
      }
      return responses.length === 0 ? null : JSON.stringify(responses);
    }

    const res = this.handleRequest(parsed as JsonRpcRequest);
    return res === null ? null : JSON.stringify(res);
  }

  handleRequest(req: JsonRpcRequest): JsonRpcResponse | null {
    if (!req || typeof req !== "object") {
      return errorResponse(null, ERR_INVALID_REQUEST, "JSON-RPC request must be an object");
    }

    const isNotification = req.id === undefined;
    const replyId: JsonRpcId = isNotification ? null : (req.id ?? null);

    if (req.jsonrpc !== JSONRPC_VERSION || typeof req.method !== "string" || req.method.length === 0) {
      return isNotification ? null : errorResponse(replyId, ERR_INVALID_REQUEST, "invalid JSON-RPC 2.0 request");
    }

    if (req.method.startsWith("notifications/") || isNotification) {
      return null;
    }

    const params = req.params ?? {};
    try {
      const result = this.dispatch(req.method, params);
      return { jsonrpc: JSONRPC_VERSION, id: replyId, result };
    } catch (err) {
      if (err instanceof RpcDispatchError) {
        return errorResponse(replyId, err.code, err.message);
      }
      return errorResponse(replyId, -32603, String(err));
    }
  }

  private dispatch(method: string, params: Record<string, unknown>): unknown {
    switch (method) {
      case "initialize":
        return {
          protocolVersion: MCP_PROTOCOL_VERSION,
          capabilities: { tools: {}, resources: {}, prompts: {} },
          serverInfo: { name: "mumbo-web-mcp", version: "0.1.0" },
          instructions:
            "Use these tools to inspect and debug the Mumbo Web client session, channel tree, mock participants, audio state, and events.",
        };
      case "ping":
        return {};
      case "tools/list":
        return { tools: webToolDefinitions() };
      case "tools/call": {
        const name = params.name;
        if (typeof name !== "string" || name.length === 0) {
          throw new RpcDispatchError(ERR_INVALID_PARAMS, "tools/call requires 'name'");
        }
        const args =
          params.arguments && typeof params.arguments === "object"
            ? (params.arguments as Record<string, unknown>)
            : {};
        return this.callTool(name, args);
      }
      case "resources/list":
        return { resources: webResourceDefinitions() };
      case "resources/read": {
        const uri = params.uri;
        if (typeof uri !== "string" || uri.length === 0) {
          throw new RpcDispatchError(ERR_INVALID_PARAMS, "resources/read requires 'uri'");
        }
        return {
          contents: [
            {
              uri,
              mimeType: "application/json",
              text: this.readResource(uri),
            },
          ],
        };
      }
      case "prompts/list":
        return { prompts: webPromptDefinitions() };
      case "prompts/get": {
        const name = params.name;
        if (typeof name !== "string" || name.length === 0) {
          throw new RpcDispatchError(ERR_INVALID_PARAMS, "prompts/get requires 'name'");
        }
        const args =
          params.arguments && typeof params.arguments === "object"
            ? (params.arguments as Record<string, string>)
            : {};
        return getWebPrompt(name, args);
      }
      default:
        throw new RpcDispatchError(ERR_METHOD_NOT_FOUND, `method not found: ${method}`);
    }
  }

  private callTool(name: string, args: Record<string, unknown>): McpToolResult {
    switch (name) {
      case "client_get_state":
        return jsonToolResult(this.getState());

      case "client_get_channel_tree":
        return jsonToolResult({
          channel_count: this.channels.length,
          tree: this.buildEnrichedChannelTree(),
        });

      case "client_select_channel": {
        const channelId = typeof args.channel_id === "string" ? args.channel_id.trim() : "";
        if (!channelId) return errorToolResult("channel_id is required");
        if (this.channels.length > 0 && !this.channels.some((c) => c.id === channelId)) {
          return errorToolResult(`unknown channel_id: ${channelId}`);
        }
        this.selectedChannelId = channelId;
        this.recordEvent("channel_selected", channelId, { channel_id: channelId });
        return jsonToolResult({ selected_channel_id: channelId });
      }

      case "client_connect": {
        const channelId = typeof args.channel_id === "string" ? args.channel_id.trim() : "";
        const roomName = typeof args.room_name === "string" ? args.room_name.trim() : "";
        const url = typeof args.url === "string" ? args.url.trim() : "";
        const token = typeof args.token === "string" ? args.token.trim() : "";
        const identity = typeof args.identity === "string" ? args.identity.trim() : "";
        if (!channelId || !roomName || !url || !token || !identity) {
          return errorToolResult("channel_id, room_name, url, token, and identity are required");
        }
        if (this.channels.some((c) => c.id === channelId) && !this.isChannelEnterable(channelId)) {
          return errorToolResult("channel is not enterable");
        }
        this.selectedChannelId = channelId;
        this.identity = identity;
        this.connectionState = { status: "connected", room_name: roomName };
        // Never record the raw JWT token in event logs.
        this.recordEvent("connected", roomName, { channel_id: channelId, room_name: roomName, identity });
        return jsonToolResult(this.getState());
      }

      case "client_disconnect":
        this.connectionState = { status: "disconnected" };
        this.mediaQoS = null;
        this.audioHealth = null;
        this.recordEvent("disconnected", "voice transport disconnected");
        return jsonToolResult(this.getState());

      case "client_set_audio_state": {
        if (typeof args.deafened === "boolean") this.isDeafened = args.deafened;
        if (typeof args.muted === "boolean") this.isMuted = args.muted;
        if (this.isDeafened) this.isMuted = true;
        this.recordEvent("audio_state_changed", "updated mute/deafen state", {
          is_muted: this.isMuted,
          is_deafened: this.isDeafened,
        });
        return jsonToolResult({ is_muted: this.isMuted, is_deafened: this.isDeafened });
      }

      case "client_list_participants": {
        const filter = typeof args.channel_id === "string" ? args.channel_id.trim() : "";
        const items = filter
          ? this.participants.filter((p) => p.channel_id === filter)
          : this.participants;
        return jsonToolResult({ count: items.length, participants: items });
      }

      case "client_list_events": {
        const rawLimit = typeof args.limit === "number" ? Math.floor(args.limit) : DEFAULT_EVENT_LIMIT;
        const limit = Math.max(1, Math.min(rawLimit, MAX_EVENT_LOG_CAPACITY));
        const items = this.events.slice(-limit);
        return jsonToolResult({ count: items.length, events: items });
      }

      case "client_sync_channels": {
        if (!Array.isArray(args.channels)) {
          return errorToolResult("channels array is required");
        }
        const normalized: Channel[] = [];
        const nextMeta = new Map<string, ChannelPresentationMeta>();
        for (const item of args.channels) {
          if (!item || typeof item !== "object" || Array.isArray(item)) {
            return errorToolResult("each channel must be an object");
          }
          const rec = item as Record<string, unknown>;
          if (typeof rec.id !== "string" || typeof rec.name !== "string" || typeof rec.room_name !== "string") {
            return errorToolResult("each channel requires id, name, and room_name");
          }
          if (rec.has_password !== undefined && typeof rec.has_password !== "boolean") {
            return errorToolResult("has_password must be a boolean");
          }
          let myPermissions: Record<string, unknown> | undefined;
          if (rec.my_permissions !== undefined && rec.my_permissions !== null) {
            if (typeof rec.my_permissions !== "object" || Array.isArray(rec.my_permissions)) {
              return errorToolResult("my_permissions must be an object");
            }
            const permRec = rec.my_permissions as Record<string, unknown>;
            if (permRec.enter !== undefined && typeof permRec.enter !== "boolean") {
              return errorToolResult("my_permissions.enter must be a boolean");
            }
            if (permRec.speak !== undefined && typeof permRec.speak !== "boolean") {
              return errorToolResult("my_permissions.speak must be a boolean");
            }
            myPermissions = { ...permRec };
          }
          normalized.push({
            id: rec.id,
            parent_id: typeof rec.parent_id === "string" ? rec.parent_id : null,
            name: rec.name,
            description: typeof rec.description === "string" ? rec.description : "",
            position: typeof rec.position === "number" ? rec.position : 0,
            max_users: typeof rec.max_users === "number" ? rec.max_users : 0,
            room_name: rec.room_name,
            created_at: typeof rec.created_at === "string" ? rec.created_at : "",
          });
          nextMeta.set(rec.id, {
            has_password: rec.has_password === true,
            ...(myPermissions !== undefined ? { my_permissions: myPermissions } : {}),
          });
        }
        this.channels = normalized;
        this.channelMeta = nextMeta;
        const validIds = new Set(normalized.map((c) => c.id));
        for (const id of Array.from(this.pinnedChannelIds)) {
          if (!validIds.has(id)) this.pinnedChannelIds.delete(id);
        }
        for (const id of Array.from(this.hiddenChannelIds)) {
          if (!validIds.has(id)) this.hiddenChannelIds.delete(id);
        }
        this.recordEvent("channels_synced", `synced ${normalized.length} channels`, {
          channel_count: normalized.length,
        });
        return jsonToolResult({
          synced: true,
          channel_count: normalized.length,
          tree: this.buildEnrichedChannelTree(),
        });
      }

      case "client_simulate_participant": {
        const action = typeof args.action === "string" ? args.action.trim() : "";
        const id = typeof args.id === "string" ? args.id.trim() : "";
        if (!id) return errorToolResult("id is required");

        if (action === "remove") {
          const before = this.participants.length;
          this.participants = this.participants.filter((p) => p.id !== id);
          const removed = before !== this.participants.length;
          this.recordEvent("participant_removed", id, { id, removed });
          return jsonToolResult({
            action: "remove",
            id,
            removed,
            participant_count: this.participants.length,
          });
        }

        if (action === "upsert") {
          const displayName =
            typeof args.display_name === "string" && args.display_name.trim().length > 0
              ? args.display_name.trim()
              : id;
          const channelId =
            typeof args.channel_id === "string" && args.channel_id.trim().length > 0
              ? args.channel_id.trim()
              : (this.selectedChannelId ?? "root");
          const isDeafened = args.is_deafened === true;
          const isMuted = args.is_muted === true || isDeafened;
          const talkingState: TalkingState = args.talking_state === "talking" ? "talking" : "passive";

          const participant: WebParticipant = {
            id,
            display_name: displayName,
            channel_id: channelId,
            is_muted: isMuted,
            is_deafened: isDeafened,
            talking_state: talkingState,
          };
          const idx = this.participants.findIndex((p) => p.id === id);
          if (idx >= 0) {
            this.participants[idx] = participant;
          } else {
            this.participants.push(participant);
          }
          this.recordEvent("participant_upserted", id, { id, channel_id: channelId });
          return jsonToolResult({
            action: "upsert",
            participant,
            participant_count: this.participants.length,
          });
        }

        return errorToolResult("action must be 'upsert' or 'remove'");
      }

      case "get_media_qos":
        return jsonToolResult({
          available: this.mediaQoS !== null,
          connection_state: this.connectionState,
          qos: this.mediaQoS,
        });

      case "get_audio_health":
        return jsonToolResult(this.buildAudioHealthPayload());

      case "query_diagnostics_logs": {
        let minLevel: DiagnosticsLogLevel | null = null;
        if (typeof args.level === "string" && args.level.trim().length > 0) {
          minLevel = parseLogLevel(args.level);
          if (minLevel === null) {
            return errorToolResult(
              "invalid level: expected one of verbose, debug, info, warning, error",
            );
          }
        }
        let category: DiagnosticsLogCategory | null = null;
        if (typeof args.category === "string" && args.category.trim().length > 0) {
          category = parseLogCategory(args.category);
          if (category === null) {
            return errorToolResult(
              "invalid category: expected one of session, transport, audio, rack, network, ui, mcp, security",
            );
          }
        }
        const rawLimit =
          typeof args.limit === "number" && Number.isFinite(args.limit)
            ? Math.floor(args.limit)
            : DEFAULT_EVENT_LIMIT;
        const limit = Math.max(1, Math.min(rawLimit, MAX_EVENT_LOG_CAPACITY));
        const matched = this.diagnosticsLogs.filter((entry) => {
          if (minLevel !== null && LOG_LEVEL_RANK[entry.level] < LOG_LEVEL_RANK[minLevel]) {
            return false;
          }
          if (category !== null && entry.category !== category) {
            return false;
          }
          return true;
        });
        const entries = matched.slice(-limit).map((entry) => ({
          sequence_id: entry.sequence_id,
          timestamp: entry.timestamp,
          level: entry.level,
          category: entry.category,
          message: redactDiagnosticsText(entry.message),
          metadata: redactDiagnosticsMetadata(entry.metadata),
        }));
        return jsonToolResult({
          count: entries.length,
          total_buffered: this.diagnosticsLogs.length,
          filters: {
            level: minLevel,
            category,
            limit,
          },
          entries,
        });
      }

      case "client_set_transmit_mode": {
        const mode = typeof args.transmit_mode === "string" ? args.transmit_mode.trim() : "";
        if (mode !== "vad" && mode !== "ptt") {
          return errorToolResult("transmit_mode must be 'vad' or 'ptt'");
        }
        this.transmitMode = mode;
        if (typeof args.transmitting === "boolean") {
          this.isTransmitting = args.transmitting;
        } else if (mode === "vad") {
          this.isTransmitting = false;
        }
        this.recordEvent("transmit_mode_changed", mode, {
          transmit_mode: this.transmitMode,
          is_transmitting: this.isTransmitting,
        });
        return jsonToolResult({
          transmit_mode: this.transmitMode,
          is_transmitting: this.isTransmitting,
        });
      }

      case "client_send_chat": {
        const text = typeof args.text === "string" ? args.text.trim() : "";
        if (!text) return errorToolResult("text is required");
        const mode = typeof args.transport_mode === "string" ? args.transport_mode.trim() : "text_stream";
        if (mode !== "text_stream" && mode !== "legacy") {
          return errorToolResult("transport_mode must be 'text_stream' or 'legacy'");
        }
        const replyToId = parseOptionalTrimmedString(args.reply_to_id);
        if (replyToId === INVALID_ARG) {
          return errorToolResult("reply_to_id must be a string or null");
        }
        const attachmentIds = parseOptionalStringArray(args.attachment_ids);
        if (attachmentIds === INVALID_ARG) {
          return errorToolResult("attachment_ids must be an array of strings");
        }
        const mentionIdentities = parseOptionalStringArray(args.mention_identities);
        if (mentionIdentities === INVALID_ARG) {
          return errorToolResult("mention_identities must be an array of strings");
        }
        if (args.mention_all !== undefined && typeof args.mention_all !== "boolean") {
          return errorToolResult("mention_all must be a boolean");
        }
        const mentionAll = args.mention_all === true;
        const channelId =
          typeof args.channel_id === "string" && args.channel_id.trim().length > 0
            ? args.channel_id.trim()
            : (this.selectedChannelId ?? "root");
        const sender =
          typeof args.sender === "string" && args.sender.trim().length > 0
            ? args.sender.trim()
            : this.currentActorIdentity();
        const nowMs = Date.now();
        const numericId = this.nextChatId++;
        const me = this.currentActorIdentity();
        const mentionedMe = mentionAll || mentionIdentities.includes(me);
        const msg: CachedMessage = {
          id: String(numericId),
          numeric_id: numericId,
          scope: "channel",
          channel_id: channelId,
          peer_identity: null,
          sender,
          text,
          transport_mode: mode,
          reply_to_id: replyToId,
          attachment_ids: attachmentIds,
          reactions: new Map<string, Set<string>>(),
          edited_at_ms: null,
          deleted: false,
          deleted_at_ms: null,
          timestamp: new Date(nowMs).toISOString(),
          timestamp_ms: nowMs,
          mentioned_me: mentionedMe,
        };
        if (this.chatMessages.length >= MAX_CHAT_HISTORY) {
          this.chatMessages.shift();
        }
        this.chatMessages.push(msg);
        if (!this.isSelfSender(sender) && channelId !== this.selectedChannelId) {
          this.channelUnreadCounts.set(channelId, (this.channelUnreadCounts.get(channelId) ?? 0) + 1);
          if (mentionedMe) {
            this.channelUnreadMentionCounts.set(
              channelId,
              (this.channelUnreadMentionCounts.get(channelId) ?? 0) + 1,
            );
          }
        }
        // Security invariant: never record chat message text in event logs or diagnostics logs.
        this.recordEvent("chat_sent", channelId, { channel_id: channelId, transport_mode: mode });
        return jsonToolResult(this.serializeMessage(msg));
      }

      case "client_list_chat": {
        const filter = typeof args.channel_id === "string" ? args.channel_id.trim() : "";
        const rawLimit = typeof args.limit === "number" ? Math.floor(args.limit) : DEFAULT_EVENT_LIMIT;
        const limit = Math.max(1, Math.min(rawLimit, MAX_EVENT_LOG_CAPACITY));
        const filtered = filter
          ? this.chatMessages.filter((m) => m.channel_id === filter)
          : this.chatMessages;
        const items = filtered.slice(-limit).map((m) => this.serializeMessage(m));
        return jsonToolResult({ count: items.length, messages: items });
      }

      case "client_send_dm": {
        const peerIdentity = typeof args.peer_identity === "string" ? args.peer_identity.trim() : "";
        const text = typeof args.text === "string" ? args.text.trim() : "";
        if (!peerIdentity || !text) {
          return errorToolResult("peer_identity and text are required");
        }
        const replyToId = parseOptionalTrimmedString(args.reply_to_id);
        if (replyToId === INVALID_ARG) {
          return errorToolResult("reply_to_id must be a string or null");
        }
        const attachmentIds = parseOptionalStringArray(args.attachment_ids);
        if (attachmentIds === INVALID_ARG) {
          return errorToolResult("attachment_ids must be an array of strings");
        }
        const sender =
          typeof args.sender === "string" && args.sender.trim().length > 0
            ? args.sender.trim()
            : this.currentActorIdentity();
        const nowMs = Date.now();
        const msg: CachedMessage = {
          id: `dm-${this.nextDmId++}`,
          numeric_id: null,
          scope: "direct",
          channel_id: null,
          peer_identity: peerIdentity,
          sender,
          text,
          transport_mode: null,
          reply_to_id: replyToId,
          attachment_ids: attachmentIds,
          reactions: new Map<string, Set<string>>(),
          edited_at_ms: null,
          deleted: false,
          deleted_at_ms: null,
          timestamp: new Date(nowMs).toISOString(),
          timestamp_ms: nowMs,
          mentioned_me: false,
        };
        let list = this.dmMessagesByPeer.get(peerIdentity);
        if (!list) {
          list = [];
          this.dmMessagesByPeer.set(peerIdentity, list);
        }
        if (list.length >= MAX_CHAT_HISTORY) {
          list.shift();
        }
        list.push(msg);
        if (!this.isSelfSender(sender)) {
          this.dmUnreadCounts.set(peerIdentity, (this.dmUnreadCounts.get(peerIdentity) ?? 0) + 1);
        }
        // Security invariant: never record DM message text or peer identity in events/diagnostics logs.
        this.recordEvent("dm_sent", "direct message sent", {
          message_id: msg.id,
          scope: "direct",
        });
        return jsonToolResult({
          message: this.serializeMessage(msg),
          dm_count: this.totalDmCount(),
        });
      }

      case "client_list_dms": {
        const peerFilter =
          typeof args.peer_identity === "string" && args.peer_identity.trim().length > 0
            ? args.peer_identity.trim()
            : null;
        const rawLimit =
          typeof args.limit === "number" && Number.isFinite(args.limit)
            ? Math.floor(args.limit)
            : DEFAULT_EVENT_LIMIT;
        const limit = Math.max(1, Math.min(rawLimit, MAX_DM_LIST_LIMIT));
        if (peerFilter === null) {
          const conversations = this.buildDmConversations();
          return jsonToolResult({ conversations, count: conversations.length });
        }
        const allMsgs = this.dmMessagesByPeer.get(peerFilter) ?? [];
        const slice = allMsgs.slice(-limit).map((m) => this.serializeMessage(m));
        const unreadCount = this.dmUnreadCounts.get(peerFilter) ?? 0;
        const peerLastRead = this.dmReadCursors.get(peerFilter);
        return jsonToolResult({
          peer_identity: peerFilter,
          messages: slice,
          count: slice.length,
          unread_count: unreadCount,
          ...(peerLastRead !== undefined ? { peer_last_read_id: peerLastRead } : {}),
        });
      }

      case "client_edit_message": {
        const scope = typeof args.scope === "string" ? args.scope.trim() : "";
        if (scope !== "channel" && scope !== "direct") {
          return errorToolResult("scope must be 'channel' or 'direct'");
        }
        const messageId = parseMessageIdArg(args.message_id);
        const text = typeof args.text === "string" ? args.text.trim() : "";
        if (!messageId || !text) {
          return errorToolResult("message_id and non-empty text are required");
        }
        const found = this.findMessage(scope, messageId, args);
        if ("error" in found) return errorToolResult(found.error);
        if (found.message.deleted) {
          return errorToolResult("cannot edit a deleted message");
        }
        found.message.text = text;
        found.message.edited_at_ms = Date.now();
        // Security invariant: never record message text body in events/diagnostics logs.
        this.recordEvent("message_edited", "message edited", {
          message_id: found.message.id,
          scope,
        });
        return jsonToolResult({ message: this.serializeMessage(found.message) });
      }

      case "client_delete_message": {
        const scope = typeof args.scope === "string" ? args.scope.trim() : "";
        if (scope !== "channel" && scope !== "direct") {
          return errorToolResult("scope must be 'channel' or 'direct'");
        }
        const messageId = parseMessageIdArg(args.message_id);
        if (!messageId) {
          return errorToolResult("message_id is required");
        }
        const found = this.findMessage(scope, messageId, args);
        if ("error" in found) return errorToolResult(found.error);
        if (!found.message.deleted) {
          found.message.deleted = true;
          found.message.deleted_at_ms = Date.now();
          found.message.text = "";
          found.message.attachment_ids = [];
        }
        this.recordEvent("message_deleted", "message deleted", {
          message_id: found.message.id,
          scope,
        });
        return jsonToolResult({ message: this.serializeMessage(found.message), deleted: true });
      }

      case "client_toggle_reaction": {
        const scope = typeof args.scope === "string" ? args.scope.trim() : "";
        if (scope !== "channel" && scope !== "direct") {
          return errorToolResult("scope must be 'channel' or 'direct'");
        }
        const messageId = parseMessageIdArg(args.message_id);
        if (!messageId) {
          return errorToolResult("message_id is required");
        }
        const emoji = typeof args.emoji === "string" ? args.emoji.trim() : "";
        if (!emoji || emoji.includes("/") || emoji.includes("\\")) {
          return errorToolResult("emoji must be a non-empty string without '/' or '\\'");
        }
        const action = typeof args.action === "string" ? args.action.trim() : "";
        if (action !== "add" && action !== "remove") {
          return errorToolResult("action must be 'add' or 'remove'");
        }
        const actor =
          typeof args.actor === "string" && args.actor.trim().length > 0
            ? args.actor.trim()
            : this.currentActorIdentity();
        const found = this.findMessage(scope, messageId, args);
        if ("error" in found) return errorToolResult(found.error);
        if (found.message.deleted) {
          return errorToolResult("cannot react to a deleted message");
        }
        if (action === "add") {
          let actors = found.message.reactions.get(emoji);
          if (!actors) {
            actors = new Set<string>();
            found.message.reactions.set(emoji, actors);
          }
          actors.add(actor);
        } else {
          const actors = found.message.reactions.get(emoji);
          if (actors) {
            actors.delete(actor);
            if (actors.size === 0) found.message.reactions.delete(emoji);
          }
        }
        const reactions = this.serializeReactions(found.message.reactions);
        this.recordEvent("reaction_toggled", action, {
          message_id: found.message.id,
          scope,
          action,
        });
        return jsonToolResult({
          message_id: found.message.id,
          scope,
          emoji,
          action,
          reactions,
        });
      }

      case "client_set_typing": {
        const scope = typeof args.scope === "string" ? args.scope.trim() : "";
        if (scope !== "channel" && scope !== "direct") {
          return errorToolResult("scope must be 'channel' or 'direct'");
        }
        const targetId = typeof args.target_id === "string" ? args.target_id.trim() : "";
        if (!targetId) {
          return errorToolResult("target_id is required");
        }
        if (typeof args.is_typing !== "boolean") {
          return errorToolResult("is_typing must be a boolean");
        }
        const identity =
          typeof args.identity === "string" && args.identity.trim().length > 0
            ? args.identity.trim()
            : this.currentActorIdentity();
        const key = `${scope}:${targetId}`;
        let typers = this.activeTypers.get(key);
        if (args.is_typing) {
          if (!typers) {
            typers = new Set<string>();
            this.activeTypers.set(key, typers);
          }
          typers.add(identity);
        } else if (typers) {
          typers.delete(identity);
          if (typers.size === 0) this.activeTypers.delete(key);
        }
        const activeList = Array.from(this.activeTypers.get(key) ?? []).sort();
        return jsonToolResult({
          scope,
          target_id: targetId,
          identity,
          is_typing: args.is_typing,
          active_typers: activeList,
        });
      }

      case "client_mark_read": {
        const scope = typeof args.scope === "string" ? args.scope.trim() : "";
        if (scope !== "channel" && scope !== "direct") {
          return errorToolResult("scope must be 'channel' or 'direct'");
        }
        const targetId = typeof args.target_id === "string" ? args.target_id.trim() : "";
        const lastReadId = parseMessageIdArg(args.last_read_message_id);
        if (!targetId || !lastReadId) {
          return errorToolResult("target_id and last_read_message_id are required");
        }
        let resultCursor: string;
        let unreadCount = 0;
        let unreadMentionCount = 0;
        if (scope === "channel") {
          const msgs = this.chatMessages.filter((m) => m.channel_id === targetId);
          resultCursor = advanceReadCursor(this.channelReadCursors.get(targetId), lastReadId, msgs);
          this.channelReadCursors.set(targetId, resultCursor);
          const cursorIdx = msgs.findIndex(
            (m) => m.id === resultCursor || (m.numeric_id !== null && String(m.numeric_id) === resultCursor),
          );
          if (cursorIdx >= 0) {
            for (let i = cursorIdx + 1; i < msgs.length; i++) {
              const m = msgs[i];
              if (!this.isSelfSender(m.sender)) {
                unreadCount++;
                if (m.mentioned_me) unreadMentionCount++;
              }
            }
          }
          if (unreadCount === 0) {
            this.channelUnreadCounts.delete(targetId);
            this.channelUnreadMentionCounts.delete(targetId);
          } else {
            this.channelUnreadCounts.set(targetId, unreadCount);
            if (unreadMentionCount === 0) {
              this.channelUnreadMentionCounts.delete(targetId);
            } else {
              this.channelUnreadMentionCounts.set(targetId, unreadMentionCount);
            }
          }
        } else {
          const msgs = this.dmMessagesByPeer.get(targetId) ?? [];
          resultCursor = advanceReadCursor(this.dmReadCursors.get(targetId), lastReadId, msgs);
          this.dmReadCursors.set(targetId, resultCursor);
          const cursorIdx = msgs.findIndex((m) => m.id === resultCursor);
          if (cursorIdx >= 0) {
            for (let i = cursorIdx + 1; i < msgs.length; i++) {
              if (!this.isSelfSender(msgs[i].sender)) unreadCount++;
            }
          }
          unreadMentionCount = 0;
          if (unreadCount === 0) {
            this.dmUnreadCounts.delete(targetId);
          } else {
            this.dmUnreadCounts.set(targetId, unreadCount);
          }
        }
        return jsonToolResult({
          scope,
          target_id: targetId,
          last_read_message_id: resultCursor,
          unread_count: unreadCount,
          unread_mention_count: unreadMentionCount,
        });
      }

      case "client_set_social_relation": {
        const targetIdentity = typeof args.identity === "string" ? args.identity.trim() : "";
        if (!targetIdentity) {
          return errorToolResult("identity is required");
        }
        if (args.is_friend !== undefined && typeof args.is_friend !== "boolean") {
          return errorToolResult("is_friend must be a boolean");
        }
        if (args.is_ignored !== undefined && typeof args.is_ignored !== "boolean") {
          return errorToolResult("is_ignored must be a boolean");
        }
        const aliasArg = "alias" in args ? parseOptionalTrimmedString(args.alias) : undefined;
        if (aliasArg === INVALID_ARG) {
          return errorToolResult("alias must be a string or null");
        }
        const noteArg = "note" in args ? parseOptionalTrimmedString(args.note) : undefined;
        if (noteArg === INVALID_ARG) {
          return errorToolResult("note must be a string or null");
        }
        const current = this.socialRelations.get(targetIdentity) ?? {
          identity: targetIdentity,
          is_friend: false,
          is_ignored: false,
          alias: null,
          note: null,
        };
        const updated: SocialRelationEntry = {
          identity: targetIdentity,
          is_friend: typeof args.is_friend === "boolean" ? args.is_friend : current.is_friend,
          is_ignored: typeof args.is_ignored === "boolean" ? args.is_ignored : current.is_ignored,
          alias: aliasArg === undefined ? current.alias : aliasArg,
          note: noteArg === undefined ? current.note : noteArg,
        };
        this.socialRelations.set(targetIdentity, updated);
        if (updated.is_ignored) {
          this.ignoredIdentities.add(targetIdentity);
        } else {
          this.ignoredIdentities.delete(targetIdentity);
        }
        return jsonToolResult(serializeSocialRelation(updated));
      }

      case "client_set_channel_preference": {
        if (args.pinned !== undefined && typeof args.pinned !== "boolean") {
          return errorToolResult("pinned must be a boolean");
        }
        if (args.hidden !== undefined && typeof args.hidden !== "boolean") {
          return errorToolResult("hidden must be a boolean");
        }
        if (args.show_hidden_channels !== undefined && typeof args.show_hidden_channels !== "boolean") {
          return errorToolResult("show_hidden_channels must be a boolean");
        }
        const hasChannelFlag = args.pinned !== undefined || args.hidden !== undefined;
        const channelId =
          typeof args.channel_id === "string" && args.channel_id.trim().length > 0
            ? args.channel_id.trim()
            : null;
        if (hasChannelFlag && channelId === null) {
          return errorToolResult("channel_id is required when setting pinned or hidden");
        }
        if (channelId !== null && !this.channels.some((c) => c.id === channelId)) {
          return errorToolResult("unknown channel_id");
        }
        if (channelId !== null && typeof args.pinned === "boolean") {
          if (args.pinned) this.pinnedChannelIds.add(channelId);
          else this.pinnedChannelIds.delete(channelId);
        }
        if (channelId !== null && typeof args.hidden === "boolean") {
          if (args.hidden) this.hiddenChannelIds.add(channelId);
          else this.hiddenChannelIds.delete(channelId);
        }
        if (typeof args.show_hidden_channels === "boolean") {
          this.showHiddenChannels = args.show_hidden_channels;
        }
        return jsonToolResult(this.buildChannelPreferences());
      }

      case "client_get_voice_ai":
        return jsonToolResult({ ...this.voiceAi });

      case "client_set_voice_ai": {
        let tier = this.voiceAi.tier;
        if (args.tier !== undefined) {
          if (typeof args.tier !== "string" || !(VOICE_AI_TIERS as readonly string[]).includes(args.tier.trim())) {
            return errorToolResult("tier must be one of: off, standard, enhanced, ultra");
          }
          tier = args.tier.trim() as VoiceAITier;
        }
        let bvcLevel = this.voiceAi.bvc_level;
        if (args.bvc_level !== undefined) {
          if (
            typeof args.bvc_level !== "string" ||
            !(VOICE_AI_BVC_LEVELS as readonly string[]).includes(args.bvc_level.trim())
          ) {
            return errorToolResult("bvc_level must be one of: off, low, medium, high");
          }
          bvcLevel = args.bvc_level.trim() as VoiceAIBvcLevel;
        }
        let aecMode = this.voiceAi.aec_mode;
        if (args.aec_mode !== undefined) {
          if (
            typeof args.aec_mode !== "string" ||
            !(VOICE_AI_AEC_MODES as readonly string[]).includes(args.aec_mode.trim())
          ) {
            return errorToolResult("aec_mode must be one of: software_aec3, system, off");
          }
          aecMode = args.aec_mode.trim() as VoiceAIAecMode;
        }
        if (args.rnnoise_enabled !== undefined && typeof args.rnnoise_enabled !== "boolean") {
          return errorToolResult("rnnoise_enabled must be a boolean");
        }
        if (args.priority_ducking_enabled !== undefined && typeof args.priority_ducking_enabled !== "boolean") {
          return errorToolResult("priority_ducking_enabled must be a boolean");
        }
        if (args.tts_enabled !== undefined && typeof args.tts_enabled !== "boolean") {
          return errorToolResult("tts_enabled must be a boolean");
        }
        let duckFactor = this.voiceAi.duck_factor;
        if (args.duck_factor !== undefined) {
          if (typeof args.duck_factor !== "number" || !Number.isFinite(args.duck_factor)) {
            return errorToolResult("duck_factor must be a finite number");
          }
          duckFactor = Math.max(0.0, Math.min(1.0, args.duck_factor));
        }
        const rnnoiseEnabled =
          typeof args.rnnoise_enabled === "boolean" ? args.rnnoise_enabled : this.voiceAi.rnnoise_enabled;
        const priorityDuckingEnabled =
          typeof args.priority_ducking_enabled === "boolean"
            ? args.priority_ducking_enabled
            : this.voiceAi.priority_ducking_enabled;
        const ttsEnabled =
          typeof args.tts_enabled === "boolean" ? args.tts_enabled : this.voiceAi.tts_enabled;
        this.voiceAi = {
          tier,
          bvc_level: bvcLevel,
          aec_mode: aecMode,
          rnnoise_enabled: rnnoiseEnabled,
          priority_ducking_enabled: priorityDuckingEnabled,
          duck_factor: duckFactor,
          tts_enabled: ttsEnabled,
          runtime_active: tier !== "off" || rnnoiseEnabled,
          fallback_reason: this.voiceAi.fallback_reason,
        };
        this.recordEvent("voice_ai_updated", "voice ai updated", {
          tier: this.voiceAi.tier,
          bvc_level: this.voiceAi.bvc_level,
          aec_mode: this.voiceAi.aec_mode,
          rnnoise_enabled: this.voiceAi.rnnoise_enabled,
          runtime_active: this.voiceAi.runtime_active,
        });
        return jsonToolResult({ ...this.voiceAi });
      }

      case "client_set_loopback": {
        const mode = typeof args.mode === "string" ? args.mode.trim() : "";
        if (!(LOOPBACK_MODES as readonly string[]).includes(mode)) {
          return errorToolResult("mode must be one of: off, local, server");
        }
        let gain = this.loopback.gain;
        if (args.gain !== undefined) {
          if (typeof args.gain !== "number" || !Number.isFinite(args.gain)) {
            return errorToolResult("gain must be a finite number");
          }
          gain = Math.max(0.0, Math.min(2.0, args.gain));
        }
        this.loopback = {
          mode: mode as LoopbackMode,
          gain,
          latency_ms: this.loopback.latency_ms,
        };
        const snapshot = this.buildLoopbackSnapshot();
        this.recordEvent("loopback_updated", snapshot.mode, {
          mode: snapshot.mode,
          gain: snapshot.gain,
          is_active: snapshot.is_active,
          output_muted: snapshot.output_muted,
        });
        return jsonToolResult(snapshot);
      }

      case "client_set_live_stage": {
        let nextLayout = this.stageLayoutMode;
        if ("layout_mode" in args && args.layout_mode !== undefined) {
          const layoutArg = typeof args.layout_mode === "string" ? args.layout_mode.trim() : "";
          if (!(STAGE_LAYOUT_MODES as readonly string[]).includes(layoutArg)) {
            return errorToolResult("layout_mode must be one of: hidden, grid, spotlight");
          }
          nextLayout = layoutArg as LiveStageLayoutMode;
        }
        let nextFocused = this.focusedStreamId;
        if ("focused_stream_id" in args) {
          const parsedFocus = parseOptionalTrimmedString(args.focused_stream_id);
          if (parsedFocus === INVALID_ARG) {
            return errorToolResult("focused_stream_id must be a string or null");
          }
          nextFocused = parsedFocus;
        }
        let streamOp: (() => void) | null = null;
        if ("simulate_stream" in args && args.simulate_stream !== null && args.simulate_stream !== undefined) {
          if (typeof args.simulate_stream !== "object" || Array.isArray(args.simulate_stream)) {
            return errorToolResult("simulate_stream must be an object");
          }
          const sim = args.simulate_stream as Record<string, unknown>;
          const action = typeof sim.action === "string" ? sim.action.trim() : "";
          const streamId = typeof sim.id === "string" ? sim.id.trim() : "";
          if (!streamId) {
            return errorToolResult("simulate_stream.id is required");
          }
          if (action === "remove") {
            streamOp = () => {
              this.liveStreams.delete(streamId);
              if (this.focusedStreamId === streamId) {
                this.focusedStreamId = null;
              }
            };
          } else if (action === "upsert") {
            const existing = this.liveStreams.get(streamId);
            const rawSource =
              sim.source === undefined ? (existing?.source ?? "screen_share") : typeof sim.source === "string" ? sim.source.trim() : "";
            if (!(LIVE_STAGE_SOURCES as readonly string[]).includes(rawSource)) {
              return errorToolResult("simulate_stream.source must be 'screen_share' or 'whip'");
            }
            const rawStatus =
              sim.status === undefined ? (existing?.status ?? "live") : typeof sim.status === "string" ? sim.status.trim() : "";
            if (!(LIVE_STAGE_STATUSES as readonly string[]).includes(rawStatus)) {
              return errorToolResult("simulate_stream.status must be 'live', 'pending', or 'ended'");
            }
            const participantIdentity =
              typeof sim.participant_identity === "string" && sim.participant_identity.trim().length > 0
                ? sim.participant_identity.trim()
                : (existing?.participant_identity ?? this.currentActorIdentity());
            const title =
              typeof sim.title === "string" && sim.title.trim().length > 0
                ? sim.title.trim()
                : (existing?.title ?? streamId);
            // Security invariant: never store or return WHIP stream keys or ingest URLs.
            const entry: LiveStageStreamSnapshot = {
              id: streamId,
              participant_identity: participantIdentity,
              source: rawSource as LiveStageStreamSource,
              title,
              status: rawStatus as LiveStageStreamStatus,
            };
            streamOp = () => {
              this.liveStreams.set(streamId, entry);
            };
          } else {
            return errorToolResult("simulate_stream.action must be 'upsert' or 'remove'");
          }
        }
        this.stageLayoutMode = nextLayout;
        this.focusedStreamId = nextFocused;
        streamOp?.();
        this.recordEvent("live_stage_updated", this.stageLayoutMode, {
          layout_mode: this.stageLayoutMode,
          stream_count: this.liveStreams.size,
        });
        return jsonToolResult(this.buildLiveStageSnapshot());
      }

      case "client_get_unread_summary":
        return jsonToolResult(this.buildUnreadSummary());

      case "client_set_participant_audio": {
        const pid = typeof args.participant_id === "string" ? args.participant_id.trim() : "";
        if (!pid) return errorToolResult("participant_id is required");
        const cur = this.participantAudio.get(pid) ?? { local_muted: false, local_volume: 1.0 };
        if (typeof args.local_muted === "boolean") cur.local_muted = args.local_muted;
        if (typeof args.local_volume === "number" && Number.isFinite(args.local_volume)) {
          cur.local_volume = Math.max(0.0, Math.min(2.0, args.local_volume));
        }
        this.participantAudio.set(pid, cur);
        this.recordEvent("participant_audio_updated", pid, { participant_id: pid, ...cur });
        return jsonToolResult({ participant_id: pid, ...cur });
      }

      case "client_list_audio_devices":
        return jsonToolResult({
          input_devices: this.inputDevices,
          output_devices: this.outputDevices,
          selected_input_device_id: this.selectedInputDeviceId,
          selected_output_device_id: this.selectedOutputDeviceId,
        });

      case "client_select_audio_device": {
        const kind = typeof args.kind === "string" ? args.kind.trim() : "";
        const deviceId = typeof args.device_id === "string" ? args.device_id.trim() : "";
        if (!deviceId) return errorToolResult("device_id is required");
        if (kind === "input") {
          if (!this.inputDevices.some((d) => d.id === deviceId)) {
            return errorToolResult("unknown input device_id");
          }
          this.selectedInputDeviceId = deviceId;
        } else if (kind === "output") {
          if (!this.outputDevices.some((d) => d.id === deviceId)) {
            return errorToolResult("unknown output device_id");
          }
          this.selectedOutputDeviceId = deviceId;
        } else {
          return errorToolResult("kind must be 'input' or 'output'");
        }
        this.recordEvent("audio_device_selected", deviceId, { kind, device_id: deviceId });
        return jsonToolResult({ kind, selected_device_id: deviceId });
      }

      case "client_manage_bookmarks": {
        const action = typeof args.action === "string" ? args.action.trim() : "";
        if (action === "list") {
          return jsonToolResult({ count: this.bookmarks.length, bookmarks: this.bookmarks });
        }
        if (action === "add") {
          const baseUrl = typeof args.base_url === "string" ? args.base_url.trim() : "";
          const identity = typeof args.identity === "string" ? args.identity.trim() : "";
          if (!baseUrl || !identity) return errorToolResult("base_url and identity are required");
          const id =
            typeof args.id === "string" && args.id.trim().length > 0
              ? args.id.trim()
              : `bm-${this.bookmarks.length + 1}`;
          const bm = {
            id,
            name: typeof args.name === "string" && args.name.trim().length > 0 ? args.name.trim() : baseUrl,
            base_url: baseUrl,
            identity,
            display_name:
              typeof args.display_name === "string" && args.display_name.trim().length > 0
                ? args.display_name.trim()
                : identity,
          };
          const idx = this.bookmarks.findIndex((b) => b.id === id);
          if (idx >= 0) this.bookmarks[idx] = bm;
          else this.bookmarks.push(bm);
          return jsonToolResult({ bookmark: bm, count: this.bookmarks.length });
        }
        if (action === "remove") {
          const id = typeof args.id === "string" ? args.id.trim() : "";
          if (!id) return errorToolResult("id is required");
          const before = this.bookmarks.length;
          this.bookmarks = this.bookmarks.filter((b) => b.id !== id);
          return jsonToolResult({
            removed: this.bookmarks.length !== before,
            id,
            count: this.bookmarks.length,
          });
        }
        return errorToolResult("action must be 'list', 'add', or 'remove'");
      }

      case "client_simulate_rpc": {
        const method = typeof args.method === "string" ? args.method.trim() : "";
        if (method.startsWith("lk.rpc")) {
          return errorToolResult("reserved lk.rpc prefix is forbidden");
        }
        if (!method.startsWith("mumbo.rpc.") || method.length <= "mumbo.rpc.".length) {
          return errorToolResult("method must start with 'mumbo.rpc.'");
        }
        const target = typeof args.target_channel_id === "string" ? args.target_channel_id.trim() : "";
        if (target) this.selectedChannelId = target;
        this.recordEvent("rpc_simulated", method, { method });
        return jsonToolResult({
          accepted: true,
          method,
          selected_channel_id: this.selectedChannelId,
        });
      }

      default:
        throw new RpcDispatchError(ERR_METHOD_NOT_FOUND, `unknown tool: ${name}`);
    }
  }

  private readResource(uri: string): string {
    switch (uri) {
      case "mumbo-client://state":
        return JSON.stringify(this.getState(), null, 2);
      case "mumbo-client://channels":
        return JSON.stringify(
          {
            channels: this.channels.map((ch) => this.serializeChannel(ch)),
            tree: this.buildEnrichedChannelTree(),
          },
          null,
          2,
        );
      case "mumbo-client://participants":
        return JSON.stringify(
          { count: this.participants.length, participants: this.participants },
          null,
          2,
        );
      case "mumbo-client://events":
        return JSON.stringify(
          { count: this.events.length, events: this.events },
          null,
          2,
        );
      case "mumbo-client://media-qos":
        return JSON.stringify(
          {
            available: this.mediaQoS !== null,
            connection_state: this.connectionState,
            qos: this.mediaQoS,
          },
          null,
          2,
        );
      case "mumbo-client://chat": {
        const messages = this.chatMessages.map((m) => this.serializeMessage(m));
        return JSON.stringify({ count: messages.length, messages }, null, 2);
      }
      case "mumbo-client://audio":
        return JSON.stringify(
          {
            transmit_mode: this.transmitMode,
            is_transmitting: this.isTransmitting,
            input_devices: this.inputDevices,
            output_devices: this.outputDevices,
            selected_input_device_id: this.selectedInputDeviceId,
            selected_output_device_id: this.selectedOutputDeviceId,
            participant_audio: Object.fromEntries(this.participantAudio.entries()),
          },
          null,
          2,
        );
      case "mumbo-client://audio-health":
        return JSON.stringify(this.buildAudioHealthPayload(), null, 2);
      case "mumbo-client://direct-messages": {
        const messagesByPeer: Record<string, Array<Record<string, unknown>>> = {};
        for (const [peer, msgs] of Array.from(this.dmMessagesByPeer.entries()).sort(([a], [b]) =>
          a < b ? -1 : a > b ? 1 : 0,
        )) {
          messagesByPeer[peer] = msgs.map((m) => this.serializeMessage(m));
        }
        const activeDmTypers: Record<string, string[]> = {};
        for (const [key, typers] of this.activeTypers.entries()) {
          if (key.startsWith("direct:") && typers.size > 0) {
            activeDmTypers[key.slice("direct:".length)] = Array.from(typers).sort();
          }
        }
        return JSON.stringify(
          {
            conversations: this.buildDmConversations(),
            messages_by_peer: messagesByPeer,
            active_dm_typers: activeDmTypers,
            total_dm_count: this.totalDmCount(),
          },
          null,
          2,
        );
      }
      case "mumbo-client://social": {
        const relations = Array.from(this.socialRelations.values())
          .sort((a, b) => (a.identity < b.identity ? -1 : a.identity > b.identity ? 1 : 0))
          .map((r) => serializeSocialRelation(r));
        const prefs = this.buildChannelPreferences();
        return JSON.stringify({ relations, ...prefs }, null, 2);
      }
      case "mumbo-client://voice-ai":
        return JSON.stringify(
          {
            voice_ai: { ...this.voiceAi },
            loopback: this.buildLoopbackSnapshot(),
          },
          null,
          2,
        );
      case "mumbo-client://live-stage":
        return JSON.stringify(this.buildLiveStageSnapshot(), null, 2);
      default:
        throw new RpcDispatchError(ERR_INVALID_PARAMS, `unknown resource: ${uri}`);
    }
  }

  private currentActorIdentity(): string {
    return this.identity && this.identity.trim().length > 0 ? this.identity.trim() : "local";
  }

  private isSelfSender(sender: string): boolean {
    return sender === this.currentActorIdentity();
  }

  private isChannelEnterable(channelId: string): boolean {
    const meta = this.channelMeta.get(channelId);
    return meta?.my_permissions?.enter !== false;
  }

  private serializeChannel(ch: Channel): Record<string, unknown> {
    const meta = this.channelMeta.get(ch.id);
    return {
      id: ch.id,
      parent_id: ch.parent_id,
      name: ch.name,
      description: ch.description,
      position: ch.position,
      max_users: ch.max_users,
      has_password: meta?.has_password === true,
      room_name: ch.room_name,
      created_at: ch.created_at,
      ...(meta?.my_permissions !== undefined ? { my_permissions: meta.my_permissions } : {}),
    };
  }

  private buildEnrichedChannelTree(): Array<Record<string, unknown>> {
    const convert = (node: { channel: Channel; children: Array<{ channel: Channel; children: unknown[] }> }): Record<string, unknown> => {
      const enterable = this.isChannelEnterable(node.channel.id);
      const hasPassword = this.channelMeta.get(node.channel.id)?.has_password === true;
      let presentationKind: ChannelPresentationKind;
      if (!enterable && node.children.length > 0) {
        presentationKind = "category_folder";
      } else if (!enterable) {
        presentationKind = "restricted_channel";
      } else if (hasPassword) {
        presentationKind = "password_channel";
      } else {
        presentationKind = "channel";
      }
      return {
        channel: this.serializeChannel(node.channel),
        presentation_kind: presentationKind,
        is_enterable: enterable,
        children: node.children.map((child) =>
          convert(child as { channel: Channel; children: Array<{ channel: Channel; children: unknown[] }> }),
        ),
      };
    };
    return buildChannelTree(this.channels).map((node) => convert(node));
  }

  private totalDmCount(): number {
    let total = 0;
    for (const msgs of this.dmMessagesByPeer.values()) {
      total += msgs.length;
    }
    return total;
  }

  private serializeReactions(reactions: Map<string, Set<string>>): MessageReactionSummary[] {
    const me = this.currentActorIdentity();
    const out: MessageReactionSummary[] = [];
    for (const emoji of Array.from(reactions.keys()).sort()) {
      const actors = reactions.get(emoji);
      if (actors && actors.size > 0) {
        out.push({ emoji, count: actors.size, reacted_by_me: actors.has(me) });
      }
    }
    return out;
  }

  private serializeMessage(msg: CachedMessage): Record<string, unknown> {
    const out: Record<string, unknown> = {
      id: msg.numeric_id !== null ? msg.numeric_id : msg.id,
      scope: msg.scope,
      ...(msg.channel_id !== null ? { channel_id: msg.channel_id } : {}),
      ...(msg.peer_identity !== null ? { peer_identity: msg.peer_identity } : {}),
      sender: msg.sender,
      text: msg.text,
      ...(msg.transport_mode !== null ? { transport_mode: msg.transport_mode } : {}),
      ...(msg.reply_to_id !== null ? { reply_to_id: msg.reply_to_id } : {}),
      attachment_ids: [...msg.attachment_ids],
      reactions: this.serializeReactions(msg.reactions),
      ...(msg.edited_at_ms !== null ? { edited_at_ms: msg.edited_at_ms } : {}),
      deleted: msg.deleted,
      ...(msg.deleted_at_ms !== null ? { deleted_at_ms: msg.deleted_at_ms } : {}),
      ...(msg.scope === "channel" ? { timestamp: msg.timestamp } : {}),
      timestamp_ms: msg.timestamp_ms,
    };
    return out;
  }

  private buildDmConversations(): Array<Record<string, unknown>> {
    const entries = Array.from(this.dmMessagesByPeer.entries()).sort(([peerA, msgsA], [peerB, msgsB]) => {
      const tsA = msgsA.length > 0 ? msgsA[msgsA.length - 1].timestamp_ms : Number.MIN_SAFE_INTEGER;
      const tsB = msgsB.length > 0 ? msgsB[msgsB.length - 1].timestamp_ms : Number.MIN_SAFE_INTEGER;
      if (tsA !== tsB) return tsB - tsA;
      return peerA < peerB ? -1 : peerA > peerB ? 1 : 0;
    });
    return entries.map(([peer, msgs]) => {
      const last = msgs.length > 0 ? msgs[msgs.length - 1] : null;
      const unreadCount = this.dmUnreadCounts.get(peer) ?? 0;
      const peerLastRead = this.dmReadCursors.get(peer);
      return {
        peer_identity: peer,
        message_count: msgs.length,
        unread_count: unreadCount,
        ...(last !== null
          ? { last_message_id: last.id, last_timestamp_ms: last.timestamp_ms }
          : {}),
        ...(peerLastRead !== undefined ? { peer_last_read_id: peerLastRead } : {}),
      };
    });
  }

  private findMessage(
    scope: MessageScope,
    messageId: string,
    args: Record<string, unknown>,
  ): { message: CachedMessage } | { error: string } {
    if (scope === "channel") {
      const channelId = typeof args.channel_id === "string" ? args.channel_id.trim() : "";
      if (!channelId) {
        return { error: "channel_id is required when scope is 'channel'" };
      }
      const msg = this.chatMessages.find(
        (m) =>
          m.channel_id === channelId &&
          (m.id === messageId || (m.numeric_id !== null && String(m.numeric_id) === messageId)),
      );
      return msg ? { message: msg } : { error: "message not found" };
    }
    const peerIdentity = typeof args.peer_identity === "string" ? args.peer_identity.trim() : "";
    if (!peerIdentity) {
      return { error: "peer_identity is required when scope is 'direct'" };
    }
    const msg = (this.dmMessagesByPeer.get(peerIdentity) ?? []).find((m) => m.id === messageId);
    return msg ? { message: msg } : { error: "message not found" };
  }

  private buildChannelPreferences(): {
    pinned_channel_ids: string[];
    hidden_channel_ids: string[];
    show_hidden_channels: boolean;
  } {
    return {
      pinned_channel_ids: Array.from(this.pinnedChannelIds).sort(),
      hidden_channel_ids: Array.from(this.hiddenChannelIds).sort(),
      show_hidden_channels: this.showHiddenChannels,
    };
  }

  private buildLoopbackSnapshot(): LoopbackSnapshot {
    return {
      mode: this.loopback.mode,
      gain: this.loopback.gain,
      is_active: this.loopback.mode !== "off",
      output_muted: this.isDeafened,
      ...(this.loopback.latency_ms !== null ? { latency_ms: this.loopback.latency_ms } : {}),
    };
  }

  private buildLiveStageSnapshot(): LiveStageSnapshot {
    const streams = Array.from(this.liveStreams.values())
      .sort((a, b) => (a.id < b.id ? -1 : a.id > b.id ? 1 : 0))
      .map((s) => ({
        id: s.id,
        participant_identity: s.participant_identity,
        source: s.source,
        title: s.title,
        status: s.status,
      }));
    return {
      layout_mode: this.stageLayoutMode,
      ...(this.focusedStreamId !== null ? { focused_stream_id: this.focusedStreamId } : {}),
      streams,
      stream_count: streams.length,
    };
  }

  private computeUnreadTotals(): { total_unread_count: number; total_unread_mention_count: number } {
    let totalUnread = 0;
    let totalMentions = 0;
    for (const count of this.channelUnreadCounts.values()) {
      totalUnread += count;
    }
    for (const count of this.dmUnreadCounts.values()) {
      totalUnread += count;
    }
    for (const count of this.channelUnreadMentionCounts.values()) {
      totalMentions += count;
    }
    return {
      total_unread_count: totalUnread,
      total_unread_mention_count: totalMentions,
    };
  }

  private buildUnreadSummary(): Record<string, unknown> {
    const totals = this.computeUnreadTotals();
    const channelIds = new Set<string>([
      ...this.channelUnreadCounts.keys(),
      ...this.channelUnreadMentionCounts.keys(),
    ]);
    const channelUnreads: Record<string, { unread_count: number; unread_mention_count: number }> = {};
    for (const id of Array.from(channelIds).sort()) {
      const unreadCount = this.channelUnreadCounts.get(id) ?? 0;
      const mentionCount = this.channelUnreadMentionCounts.get(id) ?? 0;
      if (unreadCount > 0 || mentionCount > 0) {
        channelUnreads[id] = {
          unread_count: unreadCount,
          unread_mention_count: mentionCount,
        };
      }
    }
    const dmUnreads: Record<string, number> = {};
    for (const peer of Array.from(this.dmUnreadCounts.keys()).sort()) {
      const count = this.dmUnreadCounts.get(peer) ?? 0;
      if (count > 0) {
        dmUnreads[peer] = count;
      }
    }
    return {
      total_unread_count: totals.total_unread_count,
      total_unread_mention_count: totals.total_unread_mention_count,
      channel_unreads: channelUnreads,
      dm_unreads: dmUnreads,
      ...(this.pendingNotificationDestination !== null
        ? { pending_notification_destination: this.pendingNotificationDestination }
        : {}),
    };
  }

  private recordEvent(type: string, summary: string, data?: Record<string, unknown>): void {
    const ev: WebClientDebugEvent = {
      id: this.nextEventId++,
      timestamp: new Date().toISOString(),
      type,
      summary,
      ...(data !== undefined ? { data } : {}),
    };
    if (this.events.length >= MAX_EVENT_LOG_CAPACITY) {
      this.events.shift();
    }
    this.events.push(ev);

    const metadata: Record<string, string> = {};
    if (data !== undefined) {
      for (const [k, v] of Object.entries(data)) {
        if (typeof v === "string") metadata[k] = v;
        else if (typeof v === "number" || typeof v === "boolean") metadata[k] = String(v);
      }
    }
    this.recordDiagnosticsLog("info", inferLogCategory(type), `${type}: ${summary}`, metadata);
  }
}

const INVALID_ARG = Symbol("invalid_arg");

function parseOptionalTrimmedString(raw: unknown): string | null | typeof INVALID_ARG {
  if (raw === undefined || raw === null) return null;
  if (typeof raw !== "string") return INVALID_ARG;
  const trimmed = raw.trim();
  return trimmed.length > 0 ? trimmed : null;
}

function parseOptionalStringArray(raw: unknown): string[] | typeof INVALID_ARG {
  if (raw === undefined || raw === null) return [];
  if (!Array.isArray(raw)) return INVALID_ARG;
  const out: string[] = [];
  for (const item of raw) {
    if (typeof item !== "string") return INVALID_ARG;
    const trimmed = item.trim();
    if (trimmed.length > 0) out.push(trimmed);
  }
  return out;
}

function parseMessageIdArg(raw: unknown): string | null {
  if (typeof raw === "string") {
    const trimmed = raw.trim();
    return trimmed.length > 0 ? trimmed : null;
  }
  if (typeof raw === "number" && Number.isSafeInteger(raw) && raw >= 0) {
    return String(raw);
  }
  return null;
}

function advanceReadCursor(
  existing: string | undefined,
  candidate: string,
  messages: CachedMessage[],
): string {
  if (existing === undefined) return candidate;
  const findIdx = (id: string) =>
    messages.findIndex((m) => m.id === id || (m.numeric_id !== null && String(m.numeric_id) === id));
  const curIdx = findIdx(existing);
  const newIdx = findIdx(candidate);
  if (curIdx >= 0 && newIdx >= 0) {
    return newIdx >= curIdx ? candidate : existing;
  }
  if (curIdx >= 0 && newIdx < 0) {
    return existing;
  }
  return candidate;
}

function serializeSocialRelation(entry: SocialRelationEntry): SocialRelationSnapshot {
  return {
    identity: entry.identity,
    is_friend: entry.is_friend,
    is_ignored: entry.is_ignored,
    ...(entry.alias !== null ? { alias: entry.alias } : {}),
    ...(entry.note !== null ? { note: entry.note } : {}),
  };
}

class RpcDispatchError extends Error {
  readonly code: number;
  constructor(code: number, message: string) {
    super(message);
    this.code = code;
  }
}

function errorResponse(id: JsonRpcId, code: number, message: string): JsonRpcResponse {
  return { jsonrpc: JSONRPC_VERSION, id, error: { code, message } };
}

function jsonToolResult(payload: unknown): McpToolResult {
  return {
    content: [{ type: "text", text: JSON.stringify(payload, null, 2) }],
    structuredContent: payload,
  };
}

function errorToolResult(message: string): McpToolResult {
  return {
    content: [{ type: "text", text: message }],
    isError: true,
  };
}

function webToolDefinitions(): McpToolDefinition[] {
  return [
    {
      name: "client_get_state",
      description: "Return a snapshot of platform, server URL, connection state, selected channel, identity, mute/deafen flags, and counts.",
      inputSchema: { type: "object", additionalProperties: false, properties: {} },
    },
    {
      name: "client_get_channel_tree",
      description: "Return the hierarchical channel tree built from the client's cached channels.",
      inputSchema: { type: "object", additionalProperties: false, properties: {} },
    },
    {
      name: "client_select_channel",
      description:
        "Select a channel in the client state by channel_id. Returns isError=true when channels are synced and do not contain channel_id; when zero channels are synced, any non-empty channel_id is accepted.",
      inputSchema: {
        type: "object",
        additionalProperties: false,
        required: ["channel_id"],
        properties: { channel_id: { type: "string", minLength: 1 } },
      },
    },
    {
      name: "client_connect",
      description: "Connect the client's voice transport using explicit join token parameters.",
      inputSchema: {
        type: "object",
        additionalProperties: false,
        required: ["channel_id", "room_name", "url", "token", "identity"],
        properties: {
          channel_id: { type: "string", minLength: 1 },
          room_name: { type: "string", minLength: 1 },
          url: { type: "string", minLength: 1 },
          token: { type: "string", minLength: 1 },
          identity: { type: "string", minLength: 1 },
          display_name: { type: "string" },
        },
      },
    },
    {
      name: "client_disconnect",
      description: "Disconnect the client's active voice transport session.",
      inputSchema: { type: "object", additionalProperties: false, properties: {} },
    },
    {
      name: "client_set_audio_state",
      description: "Update mute and/or deafen state (enforcing deafened=true implies muted=true).",
      inputSchema: {
        type: "object",
        additionalProperties: false,
        properties: {
          muted: { type: "boolean" },
          deafened: { type: "boolean" },
        },
      },
    },
    {
      name: "client_list_participants",
      description: "List participants currently tracked by the client, optionally filtered by channel_id.",
      inputSchema: {
        type: "object",
        additionalProperties: false,
        properties: { channel_id: { type: "string" } },
      },
    },
    {
      name: "client_list_events",
      description: "Read recent client debug events.",
      inputSchema: {
        type: "object",
        additionalProperties: false,
        properties: {
          limit: { type: "integer", minimum: 1, maximum: MAX_EVENT_LOG_CAPACITY, default: DEFAULT_EVENT_LIMIT },
        },
      },
    },
    {
      name: "client_sync_channels",
      description: "Replace the client's cached channel list for offline UI and tree debugging.",
      inputSchema: {
        type: "object",
        additionalProperties: false,
        required: ["channels"],
        properties: {
          channels: {
            type: "array",
            items: {
              type: "object",
              required: ["id", "name", "room_name"],
              properties: {
                id: { type: "string" },
                parent_id: { type: ["string", "null"] },
                name: { type: "string" },
                description: { type: "string" },
                position: { type: "integer" },
                max_users: { type: "integer" },
                room_name: { type: "string" },
                created_at: { type: "string" },
                has_password: { type: "boolean" },
                my_permissions: {
                  type: "object",
                  properties: {
                    enter: { type: "boolean" },
                    speak: { type: "boolean" },
                  },
                },
              },
            },
          },
        },
      },
    },
    {
      name: "client_simulate_participant",
      description: "Upsert or remove a mock participant for offline UI, speaking indicator, and presence debugging.",
      inputSchema: {
        type: "object",
        additionalProperties: false,
        required: ["action", "id"],
        properties: {
          action: { type: "string", enum: ["upsert", "remove"] },
          id: { type: "string", minLength: 1 },
          display_name: { type: "string" },
          channel_id: { type: "string" },
          is_muted: { type: "boolean" },
          is_deafened: { type: "boolean" },
          talking_state: { type: "string", enum: ["passive", "talking"] },
        },
      },
    },
    {
      name: "get_media_qos",
      description:
        "Read the client's standardized MediaQoSSnapshot (connection quality, RTT, jitter, packet loss ratio, bitrate, audio codec, transport type, ICE state, updated_at). Read-only, loopback/debug-only, and strictly redacted: never exposes candidate IPs, TURN credentials, or room JWTs.",
      inputSchema: { type: "object", additionalProperties: false, properties: {} },
    },
    {
      name: "client_set_transmit_mode",
      description: "Set transmit mode ('vad' or 'ptt') and optional PTT transmitting state.",
      inputSchema: {
        type: "object",
        required: ["transmit_mode"],
        properties: {
          transmit_mode: { type: "string", enum: ["vad", "ptt"] },
          transmitting: { type: "boolean" },
        },
      },
    },
    {
      name: "client_send_chat",
      description: "Send a text chat message over mumbo.text.chat or legacy transport mode.",
      inputSchema: {
        type: "object",
        required: ["text"],
        properties: {
          channel_id: { type: "string" },
          text: { type: "string" },
          sender: { type: "string" },
          transport_mode: { type: "string", enum: ["text_stream", "legacy"] },
          reply_to_id: { type: ["string", "null"] },
          attachment_ids: { type: "array", items: { type: "string" } },
          mention_all: { type: "boolean" },
          mention_identities: { type: "array", items: { type: "string" } },
        },
      },
    },
    {
      name: "client_list_chat",
      description: "List cached chat messages optionally filtered by channel_id and limit.",
      inputSchema: {
        type: "object",
        properties: {
          channel_id: { type: "string" },
          limit: { type: "integer" },
        },
      },
    },
    {
      name: "client_set_participant_audio",
      description: "Configure local mute and/or local volume (clamped 0.0..2.0) for a participant.",
      inputSchema: {
        type: "object",
        required: ["participant_id"],
        properties: {
          participant_id: { type: "string" },
          local_muted: { type: "boolean" },
          local_volume: { type: "number" },
        },
      },
    },
    {
      name: "client_list_audio_devices",
      description: "List available audio input/output devices and currently selected device IDs.",
      inputSchema: { type: "object", additionalProperties: false, properties: {} },
    },
    {
      name: "client_select_audio_device",
      description: "Select active input or output audio device by device_id.",
      inputSchema: {
        type: "object",
        required: ["kind", "device_id"],
        properties: {
          kind: { type: "string", enum: ["input", "output"] },
          device_id: { type: "string" },
        },
      },
    },
    {
      name: "client_manage_bookmarks",
      description: "List, add, or remove saved server bookmarks.",
      inputSchema: {
        type: "object",
        required: ["action"],
        properties: {
          action: { type: "string", enum: ["list", "add", "remove"] },
          id: { type: "string" },
          name: { type: "string" },
          base_url: { type: "string" },
          identity: { type: "string" },
          display_name: { type: "string" },
        },
      },
    },
    {
      name: "client_simulate_rpc",
      description: "Simulate a participant RPC call (requires mumbo.rpc.* prefix; rejects reserved lk.rpc* prefix).",
      inputSchema: {
        type: "object",
        required: ["method", "payload"],
        properties: {
          method: { type: "string" },
          payload: { type: "string" },
          source_identity: { type: "string" },
          target_channel_id: { type: "string" },
        },
      },
    },
    {
      name: "get_audio_health",
      description:
        "Read the client's strictly redacted audio health snapshot (5s watchdog stall state, recovery backoff status, and bidirectional input/output callback latency histogram with P95/P99 microseconds). Read-only, loopback/debug-only, and strictly redacted: never exposes raw IPs, JWTs, passwords, secrets, or audio samples.",
      inputSchema: { type: "object", additionalProperties: false, properties: {} },
    },
    {
      name: "query_diagnostics_logs",
      description:
        "Query the client's bounded, strictly redacted structured diagnostics log ring buffer. Supports filtering by minimum level, category, and limit (clamped 1..256, default 50). Never exposes raw IPs, JWTs, passwords, secrets, Bearer tokens, or audio samples.",
      inputSchema: {
        type: "object",
        additionalProperties: false,
        properties: {
          level: { type: "string", enum: ["verbose", "debug", "info", "warning", "error"] },
          category: {
            type: "string",
            enum: ["session", "transport", "audio", "rack", "network", "ui", "mcp", "security"],
          },
          limit: {
            type: "integer",
            minimum: 1,
            maximum: MAX_EVENT_LOG_CAPACITY,
            default: DEFAULT_EVENT_LIMIT,
          },
        },
      },
    },
    {
      name: "client_send_dm",
      description:
        "Send and cache a 1:1 direct message for a peer identity without recording message text in events or diagnostics logs.",
      inputSchema: {
        type: "object",
        additionalProperties: false,
        required: ["peer_identity", "text"],
        properties: {
          peer_identity: { type: "string", minLength: 1 },
          text: { type: "string", minLength: 1 },
          sender: { type: "string" },
          reply_to_id: { type: ["string", "null"] },
          attachment_ids: { type: "array", items: { type: "string" } },
        },
      },
    },
    {
      name: "client_list_dms",
      description:
        "List DM conversation summaries (when peer_identity is omitted) or cached DM messages for a specific peer.",
      inputSchema: {
        type: "object",
        additionalProperties: false,
        properties: {
          peer_identity: { type: "string" },
          limit: { type: "integer", minimum: 1, maximum: MAX_DM_LIST_LIMIT, default: DEFAULT_EVENT_LIMIT },
        },
      },
    },
    {
      name: "client_edit_message",
      description:
        "Edit a cached non-deleted channel or direct message by ID without recording message text in events or diagnostics logs.",
      inputSchema: {
        type: "object",
        additionalProperties: false,
        required: ["scope", "message_id", "text"],
        properties: {
          scope: { type: "string", enum: ["channel", "direct"] },
          message_id: { type: ["string", "integer"] },
          text: { type: "string", minLength: 1 },
          channel_id: { type: "string" },
          peer_identity: { type: "string" },
        },
      },
    },
    {
      name: "client_delete_message",
      description: "Idempotently tombstone a cached channel or direct message by ID.",
      inputSchema: {
        type: "object",
        additionalProperties: false,
        required: ["scope", "message_id"],
        properties: {
          scope: { type: "string", enum: ["channel", "direct"] },
          message_id: { type: ["string", "integer"] },
          channel_id: { type: "string" },
          peer_identity: { type: "string" },
        },
      },
    },
    {
      name: "client_toggle_reaction",
      description: "Idempotently add or remove an emoji reaction on a non-deleted channel or direct message.",
      inputSchema: {
        type: "object",
        additionalProperties: false,
        required: ["scope", "message_id", "emoji", "action"],
        properties: {
          scope: { type: "string", enum: ["channel", "direct"] },
          message_id: { type: ["string", "integer"] },
          emoji: { type: "string", minLength: 1 },
          action: { type: "string", enum: ["add", "remove"] },
          actor: { type: "string" },
          channel_id: { type: "string" },
          peer_identity: { type: "string" },
        },
      },
    },
    {
      name: "client_set_typing",
      description: "Update active typing indicator state for a channel or direct conversation.",
      inputSchema: {
        type: "object",
        additionalProperties: false,
        required: ["scope", "target_id", "is_typing"],
        properties: {
          scope: { type: "string", enum: ["channel", "direct"] },
          target_id: { type: "string", minLength: 1 },
          is_typing: { type: "boolean" },
          identity: { type: "string" },
        },
      },
    },
    {
      name: "client_mark_read",
      description: "Advance the read cursor monotonically and recompute unread and mention counters.",
      inputSchema: {
        type: "object",
        additionalProperties: false,
        required: ["scope", "target_id", "last_read_message_id"],
        properties: {
          scope: { type: "string", enum: ["channel", "direct"] },
          target_id: { type: "string", minLength: 1 },
          last_read_message_id: { type: ["string", "integer"] },
        },
      },
    },
    {
      name: "client_set_social_relation",
      description: "Upsert friend, ignore, alias, and note social relation preferences for an identity.",
      inputSchema: {
        type: "object",
        additionalProperties: false,
        required: ["identity"],
        properties: {
          identity: { type: "string", minLength: 1 },
          is_friend: { type: "boolean" },
          is_ignored: { type: "boolean" },
          alias: { type: ["string", "null"] },
          note: { type: ["string", "null"] },
        },
      },
    },
    {
      name: "client_set_channel_preference",
      description: "Update pinned channels, hidden channels, and show_hidden_channels preference.",
      inputSchema: {
        type: "object",
        additionalProperties: false,
        properties: {
          channel_id: { type: "string" },
          pinned: { type: "boolean" },
          hidden: { type: "boolean" },
          show_hidden_channels: { type: "boolean" },
        },
      },
    },
    {
      name: "client_get_voice_ai",
      description: "Return the current Voice AI configuration and runtime snapshot.",
      inputSchema: { type: "object", additionalProperties: false, properties: {} },
    },
    {
      name: "client_set_voice_ai",
      description: "Update Voice AI tier, BVC level, AEC mode, RNNoise, ducking, and TTS settings.",
      inputSchema: {
        type: "object",
        additionalProperties: false,
        properties: {
          tier: { type: "string", enum: ["off", "standard", "enhanced", "ultra"] },
          bvc_level: { type: "string", enum: ["off", "low", "medium", "high"] },
          aec_mode: { type: "string", enum: ["software_aec3", "system", "off"] },
          rnnoise_enabled: { type: "boolean" },
          priority_ducking_enabled: { type: "boolean" },
          duck_factor: { type: "number", minimum: 0.0, maximum: 1.0 },
          tts_enabled: { type: "boolean" },
        },
      },
    },
    {
      name: "client_set_loopback",
      description: "Configure local or server audio loopback mode and clamped gain (0.0..2.0).",
      inputSchema: {
        type: "object",
        additionalProperties: false,
        required: ["mode"],
        properties: {
          mode: { type: "string", enum: ["off", "local", "server"] },
          gain: { type: "number", minimum: 0.0, maximum: 2.0 },
        },
      },
    },
    {
      name: "client_set_live_stage",
      description:
        "Configure Live Stage layout mode, focused stream, and simulated streams (never stores or returns WHIP stream keys or ingest URLs).",
      inputSchema: {
        type: "object",
        additionalProperties: false,
        properties: {
          layout_mode: { type: "string", enum: ["hidden", "grid", "spotlight"] },
          focused_stream_id: { type: ["string", "null"] },
          simulate_stream: {
            type: "object",
            required: ["action", "id"],
            properties: {
              action: { type: "string", enum: ["upsert", "remove"] },
              id: { type: "string", minLength: 1 },
              participant_identity: { type: "string" },
              source: { type: "string", enum: ["screen_share", "whip"] },
              title: { type: "string" },
              status: { type: "string", enum: ["live", "pending", "ended"] },
            },
          },
        },
      },
    },
    {
      name: "client_get_unread_summary",
      description: "Return total unread counts, unread mention counts, and per-channel / per-DM unread breakdowns.",
      inputSchema: { type: "object", additionalProperties: false, properties: {} },
    },
  ];
}

function webResourceDefinitions(): McpResourceDefinition[] {
  return [
    { uri: "mumbo-client://state", name: "Client Session State", mimeType: "application/json" },
    { uri: "mumbo-client://channels", name: "Client Channel Tree", mimeType: "application/json" },
    { uri: "mumbo-client://participants", name: "Client Participants", mimeType: "application/json" },
    { uri: "mumbo-client://events", name: "Client Debug Events", mimeType: "application/json" },
    {
      uri: "mumbo-client://media-qos",
      name: "Client Media QoS",
      mimeType: "application/json",
      description: "Aggregated client media QoS snapshot without candidate IPs, TURN credentials, or room JWTs.",
    },
    { uri: "mumbo-client://chat", name: "Client Chat Messages", mimeType: "application/json" },
    { uri: "mumbo-client://audio", name: "Client Audio Devices & Mode", mimeType: "application/json" },
    {
      uri: "mumbo-client://audio-health",
      name: "Client Audio Health",
      mimeType: "application/json",
      description:
        "Redacted 5s audio watchdog state and bidirectional P95/P99 callback latency histogram without raw IPs, JWTs, passwords, secrets, or audio samples.",
    },
    {
      uri: "mumbo-client://direct-messages",
      name: "Client Direct Messages",
      mimeType: "application/json",
      description: "DM conversation summaries, cached messages by peer, active DM typers, and total DM count.",
    },
    {
      uri: "mumbo-client://social",
      name: "Client Social Relations & Channel Preferences",
      mimeType: "application/json",
      description: "Friend/ignore/alias/note social relations plus pinned/hidden channel preferences.",
    },
    {
      uri: "mumbo-client://voice-ai",
      name: "Client Voice AI & Loopback",
      mimeType: "application/json",
      description: "Current Voice AI configuration/runtime state and loopback status.",
    },
    {
      uri: "mumbo-client://live-stage",
      name: "Client Live Stage",
      mimeType: "application/json",
      description: "Live Stage layout mode, focused stream, and active streams without WHIP stream keys or ingest URLs.",
    },
  ];
}

function webPromptDefinitions(): McpPromptDefinition[] {
  return [
    {
      name: "diagnose_client_session",
      description: "Inspect client connection state, audio mute/deafen state, participants, and recent events.",
      arguments: [],
    },
    {
      name: "verify_channel_tree_ui",
      description: "Validate channel tree hierarchy, sorting, and mock participant rendering offline.",
      arguments: [{ name: "channel_id", description: "Optional channel ID to focus on.", required: false }],
    },
  ];
}

function getWebPrompt(name: string, args: Record<string, string>) {
  switch (name) {
    case "diagnose_client_session":
      return {
        description: "Diagnose the current Mumbo Web client session.",
        messages: [
          {
            role: "user",
            content: {
              type: "text",
              text: "Call client_get_state, client_list_participants, and client_list_events. Summarize connection health, mute/deafen state, active channel, and any unexpected transitions.",
            },
          },
        ],
      };
    case "verify_channel_tree_ui": {
      const channelId = args.channel_id && args.channel_id.trim().length > 0 ? args.channel_id.trim() : "root";
      return {
        description: "Verify channel tree hierarchy and participant UI offline.",
        messages: [
          {
            role: "user",
            content: {
              type: "text",
              text: `Call client_get_channel_tree, client_select_channel(channel_id="${channelId}"), client_simulate_participant to add a talking mock user in "${channelId}", and verify client_list_participants reflects the update cleanly.`,
            },
          },
        ],
      };
    }
    default:
      throw new RpcDispatchError(ERR_INVALID_PARAMS, `unknown prompt: ${name}`);
  }
}
