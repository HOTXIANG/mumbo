import { OpsAPIError } from "../../api/client.ts";
import type {
  AgentDispatchSnapshot,
  Channel,
  IngressSnapshot,
} from "../../api/types.ts";

export const MAX_AGENT_NAME_LENGTH = 128;
export const MAX_METADATA_BYTES = 2048;
export const MAX_ATTRIBUTES_BYTES = 2048;
export const MAX_ATTRIBUTE_KEY_BYTES = 128;
export const MAX_ATTRIBUTE_COUNT = 64;

export const EGRESS_FILE_TYPES = ["DEFAULT", "MP4", "OGG", "MP3"] as const;
export const INGRESS_INPUT_TYPES = ["RTMP_INPUT", "WHIP_INPUT", "URL_INPUT"] as const;

export type IngressInputType = (typeof INGRESS_INPUT_TYPES)[number];
export type StatusTone = "ok" | "info" | "warn" | "danger" | "neutral";

const ACTIVE_EGRESS_STATUSES = new Set(["EGRESS_STARTING", "EGRESS_ACTIVE", "EGRESS_ENDING"]);
const UNAVAILABLE_CODES = new Set([
  "egress_unavailable",
  "ingress_unavailable",
  "livekit_unavailable",
]);
const E2EE_BLOCKED_CODES = new Set([
  "e2ee_recording_forbidden",
  "e2ee_agent_forbidden",
  "e2ee_ingress_forbidden",
]);

const encoder = new TextEncoder();

function utf8ByteLength(value: string): number {
  return encoder.encode(value).byteLength;
}

export function isEgressActive(status: string): boolean {
  return ACTIVE_EGRESS_STATUSES.has(status.trim().toUpperCase());
}

export function isChannelE2EEBlocked(channel?: Channel | null): boolean {
  return Boolean(channel?.e2ee_enabled);
}

export function findChannelByRoomName(
  channels: ReadonlyArray<Channel>,
  roomName: string,
): Channel | undefined {
  const target = roomName.trim();
  if (!target) return undefined;
  return channels.find((ch) => ch.room_name === target);
}

export function normalizeIngressInputType(raw?: string): IngressInputType | null {
  const upper = (raw ?? "").trim().toUpperCase();
  if (upper === "" || upper === "RTMP" || upper === "RTMP_INPUT") return "RTMP_INPUT";
  if (upper === "WHIP" || upper === "WHIP_INPUT") return "WHIP_INPUT";
  if (upper === "URL" || upper === "URL_INPUT") return "URL_INPUT";
  return null;
}

export function validateStartEgressInput(input: {
  roomName: string;
  fileType?: string;
  channel?: Channel | null;
}):
  | { ok: true; roomName: string; fileType?: string }
  | { ok: false; code: "room_required" | "invalid_file_type" | "e2ee_blocked" } {
  const roomName = input.roomName.trim();
  if (!roomName) return { ok: false, code: "room_required" };
  if (isChannelE2EEBlocked(input.channel)) return { ok: false, code: "e2ee_blocked" };
  const rawType = (input.fileType ?? "").trim().toUpperCase();
  if (
    rawType !== "" &&
    rawType !== "DEFAULT" &&
    rawType !== "DEFAULT_FILETYPE" &&
    rawType !== "MP4" &&
    rawType !== "OGG" &&
    rawType !== "MP3"
  ) {
    return { ok: false, code: "invalid_file_type" };
  }
  return {
    ok: true,
    roomName,
    fileType: rawType === "" || rawType === "DEFAULT" || rawType === "DEFAULT_FILETYPE"
      ? undefined
      : rawType,
  };
}

export function validateCreateIngressInput(input: {
  inputType?: string;
  roomName: string;
  participantIdentity: string;
  url?: string;
  channel?: Channel | null;
}):
  | {
      ok: true;
      inputType: IngressInputType;
      roomName: string;
      participantIdentity: string;
      url?: string;
    }
  | {
      ok: false;
      code:
        | "room_required"
        | "identity_required"
        | "invalid_input_type"
        | "url_required"
        | "e2ee_blocked";
    } {
  const inputType = normalizeIngressInputType(input.inputType);
  if (!inputType) return { ok: false, code: "invalid_input_type" };
  const roomName = input.roomName.trim();
  if (!roomName) return { ok: false, code: "room_required" };
  if (isChannelE2EEBlocked(input.channel)) return { ok: false, code: "e2ee_blocked" };
  const participantIdentity = input.participantIdentity.trim();
  if (!participantIdentity) return { ok: false, code: "identity_required" };
  const url = (input.url ?? "").trim();
  if (inputType === "URL_INPUT" && !url) return { ok: false, code: "url_required" };
  return {
    ok: true,
    inputType,
    roomName,
    participantIdentity,
    url: url || undefined,
  };
}

export function parseAttributesText(
  raw: string,
):
  | { ok: true; attributes?: Record<string, string> }
  | { ok: false; code: "invalid_attributes" } {
  const trimmed = raw.trim();
  if (!trimmed) return { ok: true, attributes: undefined };
  const attrs: Record<string, string> = {};
  let totalBytes = 0;
  let count = 0;
  for (const line of trimmed.split(/\r?\n/)) {
    const entry = line.trim();
    if (!entry) continue;
    const eqIdx = entry.indexOf("=");
    if (eqIdx <= 0) return { ok: false, code: "invalid_attributes" };
    const key = entry.slice(0, eqIdx).trim();
    const value = entry.slice(eqIdx + 1).trim();
    if (!key || utf8ByteLength(key) > MAX_ATTRIBUTE_KEY_BYTES) {
      return { ok: false, code: "invalid_attributes" };
    }
    if (!Object.prototype.hasOwnProperty.call(attrs, key)) {
      count += 1;
      if (count > MAX_ATTRIBUTE_COUNT) return { ok: false, code: "invalid_attributes" };
    } else {
      totalBytes -= utf8ByteLength(key) + utf8ByteLength(attrs[key]);
    }
    totalBytes += utf8ByteLength(key) + utf8ByteLength(value);
    if (totalBytes > MAX_ATTRIBUTES_BYTES) {
      return { ok: false, code: "invalid_attributes" };
    }
    attrs[key] = value;
  }
  return { ok: true, attributes: Object.keys(attrs).length > 0 ? attrs : undefined };
}

export function validateCreateAgentDispatchInput(input: {
  channel?: Channel | null;
  agentName: string;
  metadata?: string;
  attributesText?: string;
}):
  | {
      ok: true;
      agentName: string;
      metadata?: string;
      attributes?: Record<string, string>;
    }
  | {
      ok: false;
      code:
        | "channel_required"
        | "e2ee_blocked"
        | "agent_name_required"
        | "agent_name_too_long"
        | "metadata_too_long"
        | "invalid_attributes";
    } {
  if (!input.channel) return { ok: false, code: "channel_required" };
  if (isChannelE2EEBlocked(input.channel)) return { ok: false, code: "e2ee_blocked" };
  const agentName = input.agentName.trim();
  if (!agentName) return { ok: false, code: "agent_name_required" };
  if ([...agentName].length > MAX_AGENT_NAME_LENGTH) {
    return { ok: false, code: "agent_name_too_long" };
  }
  const metadata = input.metadata ?? "";
  if (utf8ByteLength(metadata) > MAX_METADATA_BYTES) {
    return { ok: false, code: "metadata_too_long" };
  }
  const parsedAttrs = parseAttributesText(input.attributesText ?? "");
  if (!parsedAttrs.ok) return { ok: false, code: "invalid_attributes" };
  return {
    ok: true,
    agentName,
    metadata: metadata.length > 0 ? metadata : undefined,
    attributes: parsedAttrs.attributes,
  };
}

export interface ClassifiedMediaError {
  kind:
    | "unavailable"
    | "e2ee_blocked"
    | "forbidden"
    | "not_found"
    | "conflict"
    | "validation"
    | "generic";
  status?: number;
  code?: string;
  message: string;
}

export function classifyMediaError(err: unknown): ClassifiedMediaError {
  if (err instanceof OpsAPIError) {
    if (err.status === 503 || UNAVAILABLE_CODES.has(err.code)) {
      return { kind: "unavailable", status: err.status, code: err.code, message: err.message };
    }
    if (err.status === 409 && E2EE_BLOCKED_CODES.has(err.code)) {
      return { kind: "e2ee_blocked", status: err.status, code: err.code, message: err.message };
    }
    if (err.status === 403) {
      return { kind: "forbidden", status: err.status, code: err.code, message: err.message };
    }
    if (err.status === 404) {
      return { kind: "not_found", status: err.status, code: err.code, message: err.message };
    }
    if (err.status === 409) {
      return { kind: "conflict", status: err.status, code: err.code, message: err.message };
    }
    if (err.status === 400) {
      return { kind: "validation", status: err.status, code: err.code, message: err.message };
    }
    return { kind: "generic", status: err.status, code: err.code, message: err.message };
  }
  return {
    kind: "generic",
    message: err instanceof Error ? err.message : String(err),
  };
}

export function formatIngressSummary(item: IngressSnapshot): string {
  const keyState = item.has_stream_key ? "stream_key:configured" : "stream_key:none";
  return `${item.input_type} · ${item.room_name} · ${item.participant_identity} · ${keyState}`;
}

export function formatAgentDispatchSummary(item: AgentDispatchSnapshot): string {
  const attrKeys = item.attributes ? Object.keys(item.attributes).sort() : [];
  const metaLen = item.metadata ? utf8ByteLength(item.metadata) : 0;
  const parts: string[] = [];
  if (metaLen > 0) parts.push(`meta:${metaLen}B`);
  if (attrKeys.length > 0) parts.push(`attrs:${attrKeys.join(",")}`);
  return parts.length > 0 ? parts.join(" · ") : "—";
}

export function getEgressStatusTone(status: string): StatusTone {
  const upper = status.trim().toUpperCase();
  if (upper === "EGRESS_ACTIVE") return "ok";
  if (upper === "EGRESS_STARTING" || upper === "EGRESS_ENDING") return "info";
  if (upper === "EGRESS_FAILED" || upper === "EGRESS_ABORTED") return "danger";
  if (upper === "EGRESS_LIMIT_REACHED") return "warn";
  return "neutral";
}

export function getIngressStatusTone(status?: string): StatusTone {
  const upper = (status ?? "").trim().toUpperCase();
  if (upper === "ENDPOINT_PUBLISHING") return "ok";
  if (upper === "ENDPOINT_BUFFERING") return "info";
  if (upper === "ENDPOINT_ERROR") return "danger";
  return "neutral";
}

export function getLiveStreamStatusTone(status?: string): StatusTone {
  const lower = (status ?? "").trim().toLowerCase();
  if (lower === "live") return "ok";
  if (lower === "buffering" || lower === "pending") return "info";
  if (lower === "error") return "danger";
  return "neutral";
}
