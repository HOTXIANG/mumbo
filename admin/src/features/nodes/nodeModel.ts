import { hasRole } from "../../api/client.ts";
import type {
  AdminRole,
  CreateMediaNodeRequest,
  DeleteMediaNodeOptions,
  MediaNode,
  MediaNodeCapability,
  UpdateMediaNodeRequest,
} from "../../api/types.ts";

export const NODE_ID_PATTERN = /^[a-z0-9][a-z0-9_-]{0,62}$/;
export const MAX_NODE_NAME_LENGTH = 128;
export const MAX_NODE_REGION_LENGTH = 64;

export interface NodeFormDraft {
  id: string;
  name: string;
  region: string;
  wsUrl: string;
  apiUrl: string;
  publicWhipUrl: string;
  apiKey: string;
  apiSecret: string;
  capVoice: boolean;
  capStream: boolean;
  enabled: boolean;
  priority: string;
  maxRooms: string;
}

export type NodeValidationError =
  | "invalid_id"
  | "invalid_name"
  | "invalid_region"
  | "invalid_ws_url"
  | "invalid_api_url"
  | "invalid_public_whip_url"
  | "missing_api_key"
  | "missing_api_secret"
  | "missing_capability"
  | "invalid_priority"
  | "invalid_max_rooms"
  | "no_changes";

export type NodePayloadResult<T> =
  | { ok: true; payload: T; changedFields?: string[]; secretRotated?: boolean }
  | { ok: false; error: NodeValidationError };

export function canManageNodes(role: AdminRole): boolean {
  return hasRole(role, "admin");
}

function hasEmbeddedUserInfo(rawUrl: URL): boolean {
  return rawUrl.username.length > 0 || rawUrl.password.length > 0;
}

export function validateNodeWSUrl(raw: string): boolean {
  const trimmed = raw.trim();
  if (!trimmed) return false;
  let parsed: URL;
  try {
    parsed = new URL(trimmed);
  } catch {
    return false;
  }
  if (hasEmbeddedUserInfo(parsed)) return false;
  const scheme = parsed.protocol.toLowerCase();
  if (scheme !== "ws:" && scheme !== "wss:") return false;
  return parsed.hostname.length > 0;
}

export function validateNodeHttpUrl(raw: string): boolean {
  const trimmed = raw.trim();
  if (!trimmed) return true;
  let parsed: URL;
  try {
    parsed = new URL(trimmed);
  } catch {
    return false;
  }
  if (hasEmbeddedUserInfo(parsed)) return false;
  const scheme = parsed.protocol.toLowerCase();
  if (scheme !== "http:" && scheme !== "https:") return false;
  return parsed.hostname.length > 0;
}

function normalizeUrlTrimTrailingSlash(raw: string): string {
  const trimmed = raw.trim();
  if (!trimmed) return "";
  const parsed = new URL(trimmed);
  parsed.search = "";
  parsed.hash = "";
  return parsed.toString().replace(/\/+$/, "");
}

export function normalizeCapabilitiesFromDraft(draft: NodeFormDraft): MediaNodeCapability[] {
  const caps: MediaNodeCapability[] = [];
  if (draft.capVoice) caps.push("voice");
  if (draft.capStream) caps.push("stream");
  return caps;
}

function arraysEqual(a: ReadonlyArray<string>, b: ReadonlyArray<string>): boolean {
  if (a.length !== b.length) return false;
  return a.every((v, idx) => v === b[idx]);
}

/**
 * Builds a fresh form draft. Credentials (`apiKey`, `apiSecret`) are ALWAYS
 * initialized empty so existing secrets/keys are never pre-populated in state.
 */
export function createNodeDraft(node?: MediaNode): NodeFormDraft {
  if (!node) {
    return {
      id: "",
      name: "",
      region: "",
      wsUrl: "",
      apiUrl: "",
      publicWhipUrl: "",
      apiKey: "",
      apiSecret: "",
      capVoice: true,
      capStream: true,
      enabled: true,
      priority: "0",
      maxRooms: "0",
    };
  }
  return {
    id: node.id,
    name: node.name,
    region: node.region ?? "",
    wsUrl: node.ws_url,
    apiUrl: node.api_url ?? "",
    publicWhipUrl: node.public_whip_url ?? "",
    apiKey: "",
    apiSecret: "",
    capVoice: node.capabilities.includes("voice"),
    capStream: node.capabilities.includes("stream"),
    enabled: node.enabled,
    priority: String(node.priority),
    maxRooms: String(node.max_rooms),
  };
}

/** Returns a copy of the draft with write-only credentials scrubbed. */
export function clearNodeDraftSecrets(draft: NodeFormDraft): NodeFormDraft {
  return {
    ...draft,
    apiKey: "",
    apiSecret: "",
  };
}

export function validateNodeDraft(
  draft: NodeFormDraft,
  isEdit: boolean,
): NodeValidationError | null {
  if (!isEdit && !NODE_ID_PATTERN.test(draft.id.trim())) {
    return "invalid_id";
  }
  const name = draft.name.trim();
  if (name.length === 0 || name.length > MAX_NODE_NAME_LENGTH) {
    return "invalid_name";
  }
  if (draft.region.trim().length > MAX_NODE_REGION_LENGTH) {
    return "invalid_region";
  }
  if (!validateNodeWSUrl(draft.wsUrl)) {
    return "invalid_ws_url";
  }
  if (!validateNodeHttpUrl(draft.apiUrl)) {
    return "invalid_api_url";
  }
  if (!validateNodeHttpUrl(draft.publicWhipUrl)) {
    return "invalid_public_whip_url";
  }
  if (!isEdit) {
    if (!draft.apiKey.trim()) return "missing_api_key";
    if (!draft.apiSecret.trim()) return "missing_api_secret";
  }
  if (normalizeCapabilitiesFromDraft(draft).length === 0) {
    return "missing_capability";
  }
  if (!/^-?\d+$/.test(draft.priority.trim())) {
    return "invalid_priority";
  }
  const priority = Number.parseInt(draft.priority.trim(), 10);
  if (!Number.isSafeInteger(priority)) {
    return "invalid_priority";
  }
  if (!/^\d+$/.test(draft.maxRooms.trim())) {
    return "invalid_max_rooms";
  }
  const maxRooms = Number.parseInt(draft.maxRooms.trim(), 10);
  if (!Number.isSafeInteger(maxRooms) || maxRooms < 0) {
    return "invalid_max_rooms";
  }
  return null;
}

export function buildCreateNodePayload(
  draft: NodeFormDraft,
): NodePayloadResult<CreateMediaNodeRequest> {
  const err = validateNodeDraft(draft, false);
  if (err) {
    return { ok: false, error: err };
  }
  const apiUrl = normalizeUrlTrimTrailingSlash(draft.apiUrl);
  const publicWhipUrl = normalizeUrlTrimTrailingSlash(draft.publicWhipUrl);
  const region = draft.region.trim();

  const payload: CreateMediaNodeRequest = {
    id: draft.id.trim(),
    name: draft.name.trim(),
    ws_url: normalizeUrlTrimTrailingSlash(draft.wsUrl),
    api_key: draft.apiKey.trim(),
    api_secret: draft.apiSecret,
    capabilities: normalizeCapabilitiesFromDraft(draft),
    enabled: draft.enabled,
    priority: Number.parseInt(draft.priority.trim(), 10),
    max_rooms: Number.parseInt(draft.maxRooms.trim(), 10),
  };
  if (region) payload.region = region;
  if (apiUrl) payload.api_url = apiUrl;
  if (publicWhipUrl) payload.public_whip_url = publicWhipUrl;

  return { ok: true, payload };
}

/**
 * Produces a minimal PATCH payload for updating an existing media node.
 * Blank `apiSecret` / `apiKey` inputs are strictly omitted so existing
 * server-side credentials remain untouched.
 */
export function buildUpdateNodePayload(
  node: MediaNode,
  draft: NodeFormDraft,
): {
  ok: true;
  payload: UpdateMediaNodeRequest;
  changedFields: string[];
  secretRotated: boolean;
} | { ok: false; error: NodeValidationError } {
  const err = validateNodeDraft(draft, true);
  if (err) {
    return { ok: false, error: err };
  }

  const payload: UpdateMediaNodeRequest = {};
  const changedFields: string[] = [];
  let secretRotated = false;

  const name = draft.name.trim();
  if (name !== node.name) {
    payload.name = name;
    changedFields.push("name");
  }

  const region = draft.region.trim();
  if (region !== (node.region ?? "")) {
    payload.region = region;
    changedFields.push("region");
  }

  const wsUrl = normalizeUrlTrimTrailingSlash(draft.wsUrl);
  if (wsUrl !== node.ws_url) {
    payload.ws_url = wsUrl;
    changedFields.push("ws_url");
  }

  const apiUrl = normalizeUrlTrimTrailingSlash(draft.apiUrl);
  if (apiUrl !== (node.api_url ?? "")) {
    payload.api_url = apiUrl;
    changedFields.push("api_url");
  }

  const publicWhipUrl = normalizeUrlTrimTrailingSlash(draft.publicWhipUrl);
  if (publicWhipUrl !== (node.public_whip_url ?? "")) {
    payload.public_whip_url = publicWhipUrl;
    changedFields.push("public_whip_url");
  }

  const apiKey = draft.apiKey.trim();
  if (apiKey.length > 0) {
    payload.api_key = apiKey;
    changedFields.push("api_key");
  }

  // Strictly write-only: omit api_secret completely when blank.
  if (draft.apiSecret.length > 0) {
    payload.api_secret = draft.apiSecret;
    changedFields.push("api_secret");
    secretRotated = true;
  }

  const caps = normalizeCapabilitiesFromDraft(draft);
  const currentCaps = normalizeCapabilitiesFromDraft({
    ...draft,
    capVoice: node.capabilities.includes("voice"),
    capStream: node.capabilities.includes("stream"),
  });
  if (!arraysEqual(caps, currentCaps)) {
    payload.capabilities = caps;
    changedFields.push("capabilities");
  }

  if (draft.enabled !== node.enabled) {
    payload.enabled = draft.enabled;
    changedFields.push("enabled");
  }

  const priority = Number.parseInt(draft.priority.trim(), 10);
  if (priority !== node.priority) {
    payload.priority = priority;
    changedFields.push("priority");
  }

  const maxRooms = Number.parseInt(draft.maxRooms.trim(), 10);
  if (maxRooms !== node.max_rooms) {
    payload.max_rooms = maxRooms;
    changedFields.push("max_rooms");
  }

  if (changedFields.length === 0) {
    return { ok: false, error: "no_changes" };
  }

  return { ok: true, payload, changedFields, secretRotated };
}

export function getBoundChannelCount(node: MediaNode): {
  voice: number;
  stream: number;
  total: number;
} {
  const voice = node.voice_channel_count ?? 0;
  const stream = node.stream_channel_count ?? 0;
  return { voice, stream, total: voice + stream };
}

/**
 * Returns enabled media nodes compatible with absorbing all channel bindings
 * from `targetNode` upon deletion.
 */
export function getReassignCandidates(
  targetNode: MediaNode,
  allNodes: ReadonlyArray<MediaNode>,
): MediaNode[] {
  const { voice, stream } = getBoundChannelCount(targetNode);
  return allNodes.filter((candidate) => {
    if (candidate.id === targetNode.id) return false;
    if (!candidate.enabled) return false;
    if (voice > 0 && !candidate.capabilities.includes("voice")) return false;
    if (stream > 0 && !candidate.capabilities.includes("stream")) return false;
    return true;
  });
}

export type DeleteGuardMode = "none" | "reassign" | "force";

export function buildDeleteNodeOptions(
  mode: DeleteGuardMode,
  reassignTo: string,
):
  | { ok: true; options: DeleteMediaNodeOptions | undefined }
  | { ok: false; error: "missing_reassign_target" } {
  if (mode === "none") {
    return { ok: true, options: undefined };
  }
  if (mode === "force") {
    return { ok: true, options: { force: true } };
  }
  const target = reassignTo.trim();
  if (!target) {
    return { ok: false, error: "missing_reassign_target" };
  }
  return { ok: true, options: { reassign_to: target } };
}
