/**
 * Mumbo Web client protocol types and minimal control-plane client.
 * Mirrors protocol/openapi.yaml 1:1. Zero runtime dependencies.
 */

export interface HealthResponse {
  status: string;
}

export interface ServerInfo {
  name: string;
  version: string;
  protocol_version: string;
  livekit_url: string;
  root_channel_id: string;
  channel_count: number;
  mcp_endpoint?: string;
  server_loopback_enabled?: boolean;
}

export type E2EEMode = "none" | "sframe_shared_key" | "sframe_ratchet";

export type ChannelAudioProfile = "voice" | "low_bandwidth" | "music_hifi";

export type NoiseCancellationMode = "none" | "webrtc_ns" | "plugin_optional";

export interface AudioProfilePreset {
  profile: ChannelAudioProfile;
  max_bitrate_bps: number;
  stereo: boolean;
  dtx: boolean;
  red: boolean;
  in_band_fec: boolean;
  sample_rate_hz: 48000;
  recommended_aec: boolean;
  recommended_ns: boolean;
  recommended_agc: boolean;
  noise_cancellation_mode: NoiseCancellationMode;
}

export interface Channel {
  id: string;
  parent_id: string | null;
  name: string;
  description: string;
  position: number;
  max_users: number;
  audio_profile?: ChannelAudioProfile;
  allow_screen_share?: boolean;
  allow_video?: boolean;
  room_name: string;
  e2ee_enabled?: boolean;
  e2ee_mode?: E2EEMode;
  created_at: string;
}

export interface ChannelsResponse {
  channels: Channel[];
}

export interface CreateChannelRequest {
  parent_id: string;
  name: string;
  description?: string;
  position?: number;
  max_users?: number;
  audio_profile?: ChannelAudioProfile;
  allow_screen_share?: boolean;
  allow_video?: boolean;
  e2ee_enabled?: boolean;
  e2ee_mode?: E2EEMode;
}

export interface JoinTokenRequest {
  identity: string;
  display_name?: string;
  metadata?: string;
}

export interface JoinTokenResponse {
  url: string;
  token: string;
  channel_id: string;
  room_name: string;
  identity: string;
  display_name: string;
  audio_profile?: ChannelAudioProfile;
  audio_preset?: AudioProfilePreset;
  e2ee_enabled?: boolean;
  e2ee_mode?: E2EEMode;
  expires_at: string;
}

export interface PresenceParticipant {
  identity: string;
  display_name: string;
  channel_id: string;
  room_name: string;
  is_muted: boolean;
  metadata?: string;
  attributes?: Record<string, string>;
  hidden?: boolean;
  agent?: boolean;
  recorder?: boolean;
  joined_at: string;
}

export interface PresenceResponse {
  participants: PresenceParticipant[];
}

export interface APIErrorEnvelope {
  error: {
    code: string;
    message: string;
  };
}

export interface ChannelNode {
  channel: Channel;
  children: ChannelNode[];
}

export interface FlatChannelRow {
  channel: Channel;
  depth: number;
}

export class MumboAPIError extends Error {
  readonly status: number;
  readonly code: string;

  constructor(status: number, code: string, message: string) {
    super(message);
    this.name = "MumboAPIError";
    this.status = status;
    this.code = code;
  }
}

/**
 * Builds a deterministic hierarchical channel tree sorted by `(position, lower(name), id)`.
 * Channels whose `parent_id` is null or missing from `channels` become top-level roots.
 * Cyclic parent graphs (including self-parenting) are not dropped: after building normal
 * roots, remaining unplaced cycle members are deterministically promoted as fallback roots
 * in `(position, lower(name), id)` order without duplicating channel IDs.
 */
export function buildChannelTree(channels: Channel[]): ChannelNode[] {
  const byParent = new Map<string | null, Channel[]>();
  const knownIds = new Set(channels.map((ch) => ch.id));

  for (const ch of channels) {
    const parentKey = ch.parent_id !== null && knownIds.has(ch.parent_id) ? ch.parent_id : null;
    const bucket = byParent.get(parentKey) ?? [];
    bucket.push(ch);
    byParent.set(parentKey, bucket);
  }

  const compare = (a: Channel, b: Channel): number => {
    if (a.position !== b.position) {
      return a.position - b.position;
    }
    const aName = a.name.toLowerCase();
    const bName = b.name.toLowerCase();
    if (aName !== bName) {
      return aName < bName ? -1 : 1;
    }
    if (a.id !== b.id) {
      return a.id < b.id ? -1 : 1;
    }
    return 0;
  };

  const placed = new Set<string>();
  const buildSubtree = (channel: Channel): ChannelNode | null => {
    if (placed.has(channel.id)) {
      return null;
    }
    placed.add(channel.id);
    return {
      channel,
      children: build(channel.id),
    };
  };
  const build = (parentId: string | null): ChannelNode[] => {
    const children = (byParent.get(parentId) ?? []).slice().sort(compare);
    const nodes: ChannelNode[] = [];
    for (const channel of children) {
      const node = buildSubtree(channel);
      if (node !== null) {
        nodes.push(node);
      }
    }
    return nodes;
  };

  const roots = build(null);
  const remaining = channels.filter((ch) => !placed.has(ch.id)).sort(compare);
  for (const channel of remaining) {
    const node = buildSubtree(channel);
    if (node !== null) {
      roots.push(node);
    }
  }
  return roots;
}

export function filterChannelTree(
  nodes: ChannelNode[],
  query: string,
  participantTermsByChannel: Readonly<Record<string, readonly string[]>> = {},
): ChannelNode[] {
  const trimmed = query.trim();
  if (trimmed.length === 0) {
    return nodes;
  }
  const needle = trimmed.toLowerCase();

  const filterNode = (node: ChannelNode): ChannelNode | null => {
    const filteredChildren: ChannelNode[] = [];
    for (const child of node.children) {
      const kept = filterNode(child);
      if (kept !== null) {
        filteredChildren.push(kept);
      }
    }

    const channelMatches =
      node.channel.name.toLowerCase().includes(needle) ||
      node.channel.description.toLowerCase().includes(needle);
    const participantTerms = participantTermsByChannel[node.channel.id] ?? [];
    const participantMatches = participantTerms.some((term) => term.toLowerCase().includes(needle));

    if (channelMatches || participantMatches || filteredChildren.length > 0) {
      return {
        channel: node.channel,
        children: filteredChildren,
      };
    }
    return null;
  };

  const result: ChannelNode[] = [];
  for (const node of nodes) {
    const kept = filterNode(node);
    if (kept !== null) {
      result.push(kept);
    }
  }
  return result;
}

export function flattenChannelTree(nodes: ChannelNode[], startDepth = 0): FlatChannelRow[] {
  const rows: FlatChannelRow[] = [];
  const visit = (list: ChannelNode[], depth: number): void => {
    for (const node of list) {
      rows.push({ channel: node.channel, depth });
      if (node.children.length > 0) {
        visit(node.children, depth + 1);
      }
    }
  };
  visit(nodes, startDepth);
  return rows;
}

export class MumboAPIClient {
  private readonly baseUrl: string;
  private readonly fetchImpl: typeof fetch;

  constructor(baseUrl: string, fetchImpl: typeof fetch = fetch) {
    this.baseUrl = baseUrl.replace(/\/+$/, "");
    this.fetchImpl = fetchImpl;
  }

  async healthz(): Promise<HealthResponse> {
    return this.request<HealthResponse>("GET", "/healthz");
  }

  async getServerInfo(): Promise<ServerInfo> {
    return this.request<ServerInfo>("GET", "/api/v1/server");
  }

  async listChannels(): Promise<Channel[]> {
    const res = await this.request<ChannelsResponse>("GET", "/api/v1/channels");
    return res.channels;
  }

  async getChannel(id: string): Promise<Channel> {
    return this.request<Channel>("GET", `/api/v1/channels/${encodeURIComponent(id)}`);
  }

  async createChannel(body: CreateChannelRequest): Promise<Channel> {
    return this.request<Channel>("POST", "/api/v1/channels", body);
  }

  async deleteChannel(id: string): Promise<void> {
    await this.request<void>("DELETE", `/api/v1/channels/${encodeURIComponent(id)}`);
  }

  async requestJoinToken(channelId: string, body: JoinTokenRequest): Promise<JoinTokenResponse> {
    return this.request<JoinTokenResponse>(
      "POST",
      `/api/v1/channels/${encodeURIComponent(channelId)}/token`,
      body,
    );
  }

  async listPresence(): Promise<PresenceParticipant[]> {
    const res = await this.request<PresenceResponse>("GET", "/api/v1/presence");
    return res.participants;
  }

  async createLoopbackSession(
    body: import("./loopback.ts").CreateLoopbackSessionRequest,
  ): Promise<import("./loopback.ts").LoopbackSessionResponse> {
    return this.request("POST", "/api/v1/loopback/session", body);
  }

  async deleteLoopbackSession(sessionId: string): Promise<void> {
    const trimmed = sessionId.trim();
    if (!trimmed) {
      throw new Error("loopback session_id must not be empty");
    }
    try {
      await this.request<void>("DELETE", `/api/v1/loopback/session/${encodeURIComponent(trimmed)}`);
    } catch (err) {
      if (err instanceof MumboAPIError && err.status === 404) {
        return;
      }
      throw err;
    }
  }

  private async request<T>(method: string, path: string, body?: unknown): Promise<T> {
    const headers: Record<string, string> = { Accept: "application/json" };
    const init: RequestInit = { method, headers };

    if (body !== undefined) {
      headers["Content-Type"] = "application/json";
      init.body = JSON.stringify(body);
    }

    const res = await this.fetchImpl(`${this.baseUrl}${path}`, init);
    if (!res.ok) {
      let code = "http_error";
      let message = `HTTP ${res.status}`;
      try {
        const parsed = (await res.json()) as Partial<APIErrorEnvelope>;
        if (parsed.error?.code) code = parsed.error.code;
        if (parsed.error?.message) message = parsed.error.message;
      } catch {
        // Fallback to HTTP status message when response body is not JSON.
      }
      throw new MumboAPIError(res.status, code, message);
    }

    if (res.status === 204) {
      return undefined as T;
    }

    return (await res.json()) as T;
  }
}

export {
  JSONRPC_VERSION,
  MCP_PROTOCOL_VERSION,
  MumboServerMCPClient,
  MumboWebClientMCPBridge,
} from "./mcp.ts";
export type {
  AudioDirection,
  AudioHealthSnapshot,
  AudioLatencyHistogramSnapshot,
  AudioWatchdogSnapshot,
  DiagnosticsLogCategory,
  DiagnosticsLogEntry,
  DiagnosticsLogLevel,
  JsonRpcError,
  JsonRpcId,
  JsonRpcRequest,
  JsonRpcResponse,
  McpContentBlock,
  McpInitializeResult,
  McpPromptArgument,
  McpPromptDefinition,
  McpResourceDefinition,
  McpToolDefinition,
  McpToolResult,
  MediaConnectionQuality,
  MediaICEState,
  MediaQoSSnapshot,
  MediaTransportType,
  MumboServerMCPClientOptions,
  TalkingState,
  WebClientDebugEvent,
  WebClientDebugState,
  WebConnectionState,
  WebParticipant,
} from "./mcp.ts";

/**
 * Standardized LiveKit Text/Byte Streams, Data Tracks, and Participant RPC
 * topic names and limits aligned 1:1 with protocol/openapi.yaml.
 * Legacy "mumbo.chat" remains read-compatible during migration.
 */
export const MUMBO_REALTIME_TOPICS = {
  legacyChat: "mumbo.chat",
  textPrefix: "mumbo.text.",
  textChat: "mumbo.text.chat",
  textTyping: "mumbo.text.typing",
  textCaption: "mumbo.text.caption",
  bytesPrefix: "mumbo.bytes.",
  bytesAttachment: "mumbo.bytes.attachment",
  bytesPreset: "mumbo.bytes.preset",
  telemetryPrefix: "mumbo.telemetry.",
  telemetryAudioLevel: "mumbo.telemetry.audio_level",
  telemetrySpatial: "mumbo.telemetry.spatial",
  telemetryState: "mumbo.telemetry.state",
  rpcPrefix: "mumbo.rpc.",
  rpcPing: "mumbo.rpc.ping",
  rpcChannelSync: "mumbo.rpc.channel_sync",
  rpcPresetRequest: "mumbo.rpc.preset_request",
  reservedLiveKitRpcPrefix: "lk.rpc",
} as const;

export const MUMBO_STREAM_LIMITS = {
  payloadVersion: 1,
  maxTextBytes: 65_536,
  maxByteStreamBytes: 10_485_760,
  maxDataTrackFrameBytes: 16_384,
  maxRpcPayloadBytes: 65_536,
  maxConcurrentStreams: 16,
  defaultRpcTimeoutSeconds: 15,
  dataNonceBytes: 16,
} as const;

export type MumboChatTransportMode = "legacy" | "text_stream";
export type MumboTextOperation = "create" | "update" | "delete" | "reaction";

export interface MumboTextMessagePayload {
  version: 1;
  id: string;
  topic:
    | typeof MUMBO_REALTIME_TOPICS.textChat
    | typeof MUMBO_REALTIME_TOPICS.textTyping
    | typeof MUMBO_REALTIME_TOPICS.textCaption;
  /** Informational only; receivers MUST replace with SFU-verified participant identity. */
  sender_id?: string;
  /** Informational only; receivers MUST replace with SFU-verified participant name. */
  sender_name?: string;
  /** Informational only; receivers MUST replace with local active channel ID. */
  channel_id?: string;
  body: string;
  operation: MumboTextOperation;
  generated: boolean;
  sent_at: string;
}

export interface MumboByteStreamMetadata {
  version: 1;
  topic:
    | typeof MUMBO_REALTIME_TOPICS.bytesAttachment
    | typeof MUMBO_REALTIME_TOPICS.bytesPreset;
  name?: string;
  mime_type: string;
  total_bytes?: number;
}

export interface MumboTelemetryFramePayload {
  version: 1;
  topic:
    | typeof MUMBO_REALTIME_TOPICS.telemetryAudioLevel
    | typeof MUMBO_REALTIME_TOPICS.telemetrySpatial
    | typeof MUMBO_REALTIME_TOPICS.telemetryState;
  timestamp_ms: number;
}

export type MumboRpcMethodName =
  | typeof MUMBO_REALTIME_TOPICS.rpcPing
  | typeof MUMBO_REALTIME_TOPICS.rpcChannelSync
  | typeof MUMBO_REALTIME_TOPICS.rpcPresetRequest
  | `mumbo.rpc.${string}`;

export interface MumboRpcEnvelope {
  version: 1;
  method: MumboRpcMethodName;
  payload: string;
}

export function isValidMumboTopic(topic: string): boolean {
  const trimmed = topic.trim();
  if (trimmed.length === 0 || trimmed.length > 256) return false;
  if (trimmed.startsWith(MUMBO_REALTIME_TOPICS.reservedLiveKitRpcPrefix)) return false;
  return (
    trimmed === MUMBO_REALTIME_TOPICS.legacyChat ||
    (trimmed.startsWith(MUMBO_REALTIME_TOPICS.textPrefix) &&
      trimmed.length > MUMBO_REALTIME_TOPICS.textPrefix.length) ||
    (trimmed.startsWith(MUMBO_REALTIME_TOPICS.bytesPrefix) &&
      trimmed.length > MUMBO_REALTIME_TOPICS.bytesPrefix.length) ||
    (trimmed.startsWith(MUMBO_REALTIME_TOPICS.telemetryPrefix) &&
      trimmed.length > MUMBO_REALTIME_TOPICS.telemetryPrefix.length)
  );
}

export function isValidMumboRpcMethod(method: string): boolean {
  const trimmed = method.trim();
  if (trimmed.length <= MUMBO_REALTIME_TOPICS.rpcPrefix.length || trimmed.length > 256) {
    return false;
  }
  if (trimmed.startsWith(MUMBO_REALTIME_TOPICS.reservedLiveKitRpcPrefix)) return false;
  return trimmed.startsWith(MUMBO_REALTIME_TOPICS.rpcPrefix);
}

export {
  MumboEventStreamClient,
  PUBLIC_EVENT_TYPES,
  buildEventsStreamUrl,
} from "./events.ts";
export type {
  EventSourceFactory,
  EventSourceFactoryContext,
  EventSourceLike,
  EventSourceListener,
  EventSourceMessageLike,
  LagEventPayload,
  MumboEventStreamOptions,
  MumboEventStreamState,
  PublicEvent,
  PublicEventType,
} from "./events.ts";

export {
  DEFAULT_AUDIO_QUALITY_SETTINGS,
  DEFAULT_LIVEKIT_ROOM_OPTIONS,
  DEFAULT_POST_VAD_AGC_CONFIG,
  DEFAULT_SAMPLE_RATE_HZ,
  DEFAULT_VOICE_BITRATE_BPS,
  LiveKitWebVoiceTransport,
  MAX_OPUS_BITRATE_BPS,
  MIN_OPUS_BITRATE_BPS,
  RemoteTrackAudioMixer,
  SUPPORTED_BITRATE_TIERS_BPS,
  aggregateRtcStatsReports,
  buildAudioCaptureDefaults,
  buildAudioPublishDefaults,
  buildLiveKitRoomOptions,
  clampBitrateBps,
  createPostVADAGCState,
  effectivePostVADAGCEnabled,
  formatBitrateTierLabel,
  isDuplicateIdentityReason,
  mapLiveKitConnectionQuality,
  processPostVADAGCFrame,
  resolveLocalSpeakingState,
  softLimitSample,
  validateE2EEConfig,
} from "./livekit-transport.ts";
export type {
  AudioQualitySettings,
  E2EEConfig,
  E2EEKeyDerivation,
  ExternalE2EEKeyProviderLike,
  LiveKitAudioPublishDefaults,
  LiveKitByteStreamReaderLike,
  LiveKitEventHandler,
  LiveKitExtendedSnapshot,
  LiveKitLocalAudioTrackLike,
  LiveKitLocalParticipantLike,
  LiveKitParticipantLike,
  LiveKitRemoteAudioTrackLike,
  LiveKitRoomFactory,
  LiveKitRoomLike,
  LiveKitRoomOptions,
  LiveKitTextStreamReaderLike,
  LiveKitTrackLike,
  LiveKitWebVoiceTransportOptions,
  LocalSpeakingStateInput,
  PostVADAGCConfig,
  PostVADAGCFrameInput,
  PostVADAGCFrameResult,
  PostVADAGCState,
  RTCStatsReportLike,
  ValidatedE2EEMetadata,
  WebAudioContextLike,
  WebAudioGainNodeLike,
  WebAudioMixSettings,
  WebAudioNodeLike,
  WebAudioPannerNodeLike,
} from "./livekit-transport.ts";

export {
  DualRoomServerLoopbackEngine,
  INITIAL_LOOPBACK_STATE,
  LOOPBACK_DEFAULT_GAIN,
  LOOPBACK_MAX_GAIN,
  LOOPBACK_MIN_GAIN,
  WebAudioLocalLoopbackEngine,
  clampLoopbackGain,
  getServerLoopbackDisabledReason,
  redactLoopbackSession,
} from "./loopback.ts";
export type {
  CreateLoopbackSessionRequest,
  LocalLoopbackAudioContextLike,
  LocalLoopbackDeps,
  LocalLoopbackGainNodeLike,
  LocalLoopbackSourceNodeLike,
  LocalLoopbackStreamLike,
  LocalLoopbackTrackLike,
  LoopbackMode,
  LoopbackSessionResponse,
  LoopbackStateSnapshot,
  LoopbackTelemetry,
} from "./loopback.ts";

/**
 * Lazily mounts the Vite + Preact web client UI into `container` without
 * introducing runtime Preact or LiveKit imports into zero-dependency Node entrypoints.
 */
export async function mountMumboWebApp(container: HTMLElement): Promise<() => void> {
  const mod = await import("./app/mount.tsx");
  return mod.mountMumboWebApp(container);
}
