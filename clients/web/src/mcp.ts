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
const DEFAULT_EVENT_LIMIT = 50;

const ERR_PARSE = -32700;
const ERR_INVALID_REQUEST = -32600;
const ERR_METHOD_NOT_FOUND = -32601;
const ERR_INVALID_PARAMS = -32602;

/**
 * In-browser canonical Mumbo Client MCP Debug Bridge.
 * Implements all 11 tools, 5 resources, and 2 prompts from `protocol/mcp.yaml`.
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
  private participants: WebParticipant[] = [];
  private chatMessages: Array<{
    id: number;
    channel_id: string;
    sender: string;
    text: string;
    transport_mode: string;
    timestamp: string;
  }> = [];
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
  private mediaQoS: MediaQoSSnapshot | null = null;
  private nextEventId = 1;
  private nextChatId = 1;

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

  getState(): WebClientDebugState {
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
          tree: buildChannelTree(this.channels),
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
        this.recordEvent("disconnected", "voice transport disconnected");
        return jsonToolResult(this.getState());

      case "client_set_audio_state": {
        if (typeof args.muted === "boolean") this.isMuted = args.muted;
        if (typeof args.deafened === "boolean") {
          this.isDeafened = args.deafened;
          if (args.deafened) this.isMuted = true;
        }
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
        for (const item of args.channels) {
          if (!item || typeof item !== "object") {
            return errorToolResult("each channel must be an object");
          }
          const rec = item as Record<string, unknown>;
          if (typeof rec.id !== "string" || typeof rec.name !== "string" || typeof rec.room_name !== "string") {
            return errorToolResult("each channel requires id, name, and room_name");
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
        }
        this.channels = normalized;
        this.recordEvent("channels_synced", `synced ${normalized.length} channels`, {
          channel_count: normalized.length,
        });
        return jsonToolResult({
          synced: true,
          channel_count: normalized.length,
          tree: buildChannelTree(this.channels),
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
        const channelId =
          typeof args.channel_id === "string" && args.channel_id.trim().length > 0
            ? args.channel_id.trim()
            : (this.selectedChannelId ?? "root");
        const sender =
          typeof args.sender === "string" && args.sender.trim().length > 0
            ? args.sender.trim()
            : (this.identity ?? "local-user");
        const msg = {
          id: this.nextChatId++,
          channel_id: channelId,
          sender,
          text,
          transport_mode: mode,
          timestamp: new Date().toISOString(),
        };
        if (this.chatMessages.length >= MAX_EVENT_LOG_CAPACITY) {
          this.chatMessages.shift();
        }
        this.chatMessages.push(msg);
        this.recordEvent("chat_sent", channelId, { channel_id: channelId, transport_mode: mode });
        return jsonToolResult(msg);
      }

      case "client_list_chat": {
        const filter = typeof args.channel_id === "string" ? args.channel_id.trim() : "";
        const rawLimit = typeof args.limit === "number" ? Math.floor(args.limit) : DEFAULT_EVENT_LIMIT;
        const limit = Math.max(1, Math.min(rawLimit, MAX_EVENT_LOG_CAPACITY));
        const filtered = filter
          ? this.chatMessages.filter((m) => m.channel_id === filter)
          : this.chatMessages;
        const items = filtered.slice(-limit);
        return jsonToolResult({ count: items.length, messages: items });
      }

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
          { channels: this.channels, tree: buildChannelTree(this.channels) },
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
      case "mumbo-client://chat":
        return JSON.stringify(
          { count: this.chatMessages.length, messages: this.chatMessages },
          null,
          2,
        );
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
      default:
        throw new RpcDispatchError(ERR_INVALID_PARAMS, `unknown resource: ${uri}`);
    }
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
  }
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
