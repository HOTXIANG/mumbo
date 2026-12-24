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
}

export interface Channel {
  id: string;
  parent_id: string | null;
  name: string;
  description: string;
  position: number;
  max_users: number;
  room_name: string;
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
  expires_at: string;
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

export function buildChannelTree(channels: Channel[]): ChannelNode[] {
  const byParent = new Map<string | null, Channel[]>();
  const knownIds = new Set(channels.map((ch) => ch.id));

  for (const ch of channels) {
    const parentKey = ch.parent_id !== null && knownIds.has(ch.parent_id) ? ch.parent_id : null;
    const bucket = byParent.get(parentKey) ?? [];
    bucket.push(ch);
    byParent.set(parentKey, bucket);
  }

  const compare = (a: Channel, b: Channel): number =>
    a.position !== b.position ? a.position - b.position : a.name.localeCompare(b.name);

  const build = (parentId: string | null): ChannelNode[] => {
    const children = (byParent.get(parentId) ?? []).slice().sort(compare);
    return children.map((channel) => ({
      channel,
      children: build(channel.id),
    }));
  };

  return build(null);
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
