/**
 * Zero-dependency diagnostics redaction, bounded crash breadcrumbs,
 * local preference reset allowlist, and 1-click double-redacted JSON
 * diagnostic bundle export for Mumbo Web.
 *
 * Aligns with `clients/web/src/mcp.ts` redaction rules and the Apple-first
 * benchmark in `docs/ui-reference/reliability-and-ota-diagnostics/README.md`.
 *
 * Compatible with TypeScript `strict: true`, `verbatimModuleSyntax: true`,
 * and Node 22+ native type stripping.
 */

import { getRuntimeWebVersion } from "./update-checker.ts";
import type { UpdateChannel, WebUpdateCheckState } from "./update-checker.ts";

export const REDACTED_VALUE = "<redacted>";
export const REDACTED_IP = "<redacted-ip>";
export const DIAGNOSTIC_BUNDLE_SCHEMA_VERSION = 1;
export const DIAGNOSTIC_BUNDLE_FILENAME = "mumbo-diagnostics-redacted.json";
export const MAX_DIAGNOSTIC_BUNDLE_BYTES = 65_536;
export const MAX_CRASH_NAME_LENGTH = 128;
export const MAX_CRASH_MESSAGE_LENGTH = 512;
export const MAX_CRASH_STACK_LENGTH = 4_096;
export const MAX_CRASH_STACK_FRAMES = 16;
export const MAX_DIAGNOSTIC_ENTRIES = 64;
export const MAX_UPDATE_ERROR_SUMMARY_LENGTH = 180;

export const SESSION_AUTH_STORAGE_KEY_NAME = "mumbo.web.authSession.v1";

/**
 * Explicit allowlist for "Reset Local Preferences" on the recovery screen.
 * Session auth storage (`mumbo.web.authSession.v1`) is intentionally excluded.
 */
export const RESETTABLE_PREFERENCE_STORAGE_KEYS = [
  "mumbo.web.updatePrefs.v1",
  "mumbo.web.audioPrefs.v1",
  "mumbo.web.mention_prefs.v1",
] as const;

export interface DiagnosticsStorageLike {
  getItem?(key: string): string | null;
  setItem?(key: string, value: string): void;
  removeItem?(key: string): void;
}

export const SENSITIVE_DIAGNOSTICS_KEYS: ReadonlySet<string> = new Set<string>([
  "token",
  "jwt",
  "password",
  "passphrase",
  "channel_password",
  "server_password",
  "secret",
  "client_secret",
  "authorization",
  "bearer",
  "api_key",
  "apikey",
  "x_api_key",
  "access_token",
  "refresh_token",
  "session_token",
  "auth_token",
  "id_token",
  "cookie",
  "set_cookie",
  "livekit_api_secret",
  "mumbo_mcp_auth_token",
  "mumbo_admin_bootstrap_token",
  "stream_key",
  "streamkey",
  "whip_url",
  "whipurl",
  "ingest_url",
  "ingesturl",
  "message_text",
  "dm_text",
  "peer_id",
  "dm_body",
  "message_body",
  "body",
  "content",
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

const SENSITIVE_INLINE_KEY_PATTERN =
  "livekit[_-]api[_-]secret|mumbo[_-]mcp[_-]auth[_-]token|mumbo[_-]admin[_-]bootstrap[_-]token|channel[_-]password|server[_-]password|client[_-]secret|access[_-]token|refresh[_-]token|session[_-]token|auth[_-]token|id[_-]token|x[_-]api[_-]key|turn[_-]credential|audio[_-]samples|raw[_-]audio|message[_-]body|message[_-]text|dm[_-]body|dm[_-]text|peer[_-]id|set[_-]cookie|stream[_-]?key|whip[_-]?url|ingest[_-]?url|api[_-]?key|passphrase|authorization|password|cookie|secret|bearer|token|body|content|jwt|pcm";

const MAX_JSON_REDACTION_DEPTH = 8;
const MAX_JSON_STRUCT_DEPTH = 64;

const TRIPLE_ESCAPED_JSON_STRING_PATTERN = String.raw`\\\\\\"(?:[^"\\\r\n]|"(?![ \t]*(?:[,}\]\r\n]|$))|\\{4,}(?!\\)|\\{3}(?!\\)(?!["\\])|\\{1,2}(?!\\)"?)*(?:\\\\\\"|(?="[ \t]*(?:[,}\]\r\n]|$)|\r|\n|$))`;
const ESCAPED_JSON_STRING_PATTERN = String.raw`\\"(?:\\\\\\"|\\\\(?!\\")|\\[^"\\\r\n]|[^"\\\r\n]|"(?![ \t]*(?:[,}\]\r\n]|$)))*(?:\\"|(?="[ \t]*(?:[,}\]\r\n]|$)|\r|\n|$))`;
const DOUBLE_QUOTED_VALUE_PATTERN = String.raw`"(?:\\.|[^"\\\r\n])*(?:"|(?=\r|\n|$))`;
const SINGLE_QUOTED_VALUE_PATTERN = String.raw`'(?:\\.|[^'\\\r\n])*(?:'|(?=\r|\n|$))`;

const INLINE_VALUE_PATTERN = `(${TRIPLE_ESCAPED_JSON_STRING_PATTERN}|${ESCAPED_JSON_STRING_PATTERN}|${DOUBLE_QUOTED_VALUE_PATTERN}|${SINGLE_QUOTED_VALUE_PATTERN}|\\[[^\\]]*\\]|(?!\\\\")[^\\s&,;"'<>\\]\\)]+)`;

function buildQuotedKeyPattern(keysPattern: string): string {
  return String.raw`(\\\\\\"(?:${keysPattern})\\\\\\"|\\"(?:${keysPattern})\\"|"(?:${keysPattern})"|'(?:${keysPattern})')`;
}

function buildHeaderOrColonKeyPattern(keysPattern: string): string {
  return String.raw`(\\\\\\"(?:${keysPattern})\\\\\\"|\\"(?:${keysPattern})\\"|"(?:${keysPattern})"|'(?:${keysPattern})'|(?:${keysPattern}))`;
}

// Fixed-length lookbehind (O(1) in V8); even-backslash false positives like `\\ntoken=`
// are filtered out in O(1)/linear time via `isValidKeyBoundary` / `isValidWordBoundary`.
const KEY_BOUNDARY_LOOKBEHIND = String.raw`(?:(?<![A-Za-z0-9_-])|(?<=\\[nrt]))`;
const WORD_BOUNDARY_LOOKBEHIND = String.raw`(?:(?<![A-Za-z0-9_])|(?<=\\[nrt]))`;
const HEADER_KEYS_PATTERN = "authorization|set[_-]cookie|cookie";

export const BEARER_REGEX = new RegExp(
  `${WORD_BOUNDARY_LOOKBEHIND}(Bearer)\\s+([^\\s,;"'<>\\]\\)]+)`,
  "gi",
);
export const BASIC_AUTH_REGEX = new RegExp(
  `${WORD_BOUNDARY_LOOKBEHIND}(Basic)\\s+([A-Za-z0-9._~+/=-]{6,})(?=$|[\\s,;"'<>\\]\\)])`,
  "gi",
);
export const JWT_REGEX = new RegExp(
  `${KEY_BOUNDARY_LOOKBEHIND}eyJ[A-Za-z0-9_-]+={0,2}\\.[A-Za-z0-9_-]+={0,2}\\.[A-Za-z0-9_-]+={0,2}(?![A-Za-z0-9_=-])`,
  "g",
);
/**
 * Matches quoted/escaped-quoted `Authorization`, `Cookie`, and `Set-Cookie` keys.
 * Bare header lines (including JSON-embedded `Set-Cookie: ...` messages) are
 * handled by structured JSON parsing (Layers 1–2) and `redactBareHeaderSecrets` (Layer 3).
 */
export const HEADER_SECRET_REGEX = new RegExp(
  `${KEY_BOUNDARY_LOOKBEHIND}${buildQuotedKeyPattern(HEADER_KEYS_PATTERN)}([ \\t]*:[ \\t]*)(${TRIPLE_ESCAPED_JSON_STRING_PATTERN}|${ESCAPED_JSON_STRING_PATTERN}|${DOUBLE_QUOTED_VALUE_PATTERN}|${SINGLE_QUOTED_VALUE_PATTERN}|[^\\s\\r\\n,}"'\\\\][^\\r\\n,}"'\\\\]*)`,
  "gi",
);
export const KEY_VALUE_SECRET_REGEX = new RegExp(
  `${KEY_BOUNDARY_LOOKBEHIND}(${SENSITIVE_INLINE_KEY_PATTERN})([ \\t]*=[ \\t]*)${INLINE_VALUE_PATTERN}`,
  "gi",
);
export const COLON_SECRET_REGEX = new RegExp(
  `${KEY_BOUNDARY_LOOKBEHIND}${buildHeaderOrColonKeyPattern(SENSITIVE_INLINE_KEY_PATTERN)}([ \\t]*:[ \\t]*)${INLINE_VALUE_PATTERN}`,
  "gi",
);
export const IPV4_REGEX =
  /(?<![\d.])(?:(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\.){3}(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(?![\d.])/g;
export const IPV6_REGEX =
  /(?<![A-Za-z0-9:])(?:(?:(?:[0-9a-fA-F]{1,4}:){6}|::(?:[0-9a-fA-F]{1,4}:){0,5}|(?:[0-9a-fA-F]{1,4}:){1,4}:(?:[0-9a-fA-F]{1,4}:){0,4})(?:(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\.){3}(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(?!\d)|(?:[0-9a-fA-F]{1,4}:){7}[0-9a-fA-F]{1,4}|(?:[0-9a-fA-F]{1,4}:){1,7}:|:(?::[0-9a-fA-F]{1,4}){1,7}|(?:[0-9a-fA-F]{1,4}:){1,6}:[0-9a-fA-F]{1,4}|(?:[0-9a-fA-F]{1,4}:){1,5}(?::[0-9a-fA-F]{1,4}){1,2}|(?:[0-9a-fA-F]{1,4}:){1,4}(?::[0-9a-fA-F]{1,4}){1,3}|(?:[0-9a-fA-F]{1,4}:){1,3}(?::[0-9a-fA-F]{1,4}){1,4}|(?:[0-9a-fA-F]{1,4}:){1,2}(?::[0-9a-fA-F]{1,4}){1,5}|[0-9a-fA-F]{1,4}:(?:(?::[0-9a-fA-F]{1,4}){1,6}))(?:%[A-Za-z0-9_.-]+)?(?![A-Za-z0-9:])/g;

const URL_CREDENTIALS_REGEX = /((?:https?|wss?):\/\/)[^/\s@"'<>]+@/gi;
const URL_QUERY_FRAGMENT_REGEX = /((?:https?|wss?):\/\/[^\s?#"'<>]+)[?#][^\s"'<>]*/gi;
const RELATIVE_QUERY_FRAGMENT_REGEX =
  /(?<![A-Za-z0-9._~/%-])(\/[A-Za-z0-9._~/%-]*)[?#][^\s"'<>]*/g;
const BARE_HEADER_KEY_REGEX = new RegExp(
  `${KEY_BOUNDARY_LOOKBEHIND}(authorization|set[_-]cookie|cookie)([ \\t]*:[ \\t]*)`,
  "gi",
);
const IP_ONLY_SENSITIVE_KEYS = new Set(["ip", "client_ip", "remote_ip", "candidate_ip"]);

export type CrashSource = "error_boundary" | "window_error" | "unhandled_rejection";

export interface CrashBreadcrumb {
  schema_version: 1;
  timestamp: string;
  app_version: string;
  platform: "web";
  source: CrashSource;
  name: string;
  message: string;
  call_stack_symbols: string[];
  truncated: boolean;
}

export interface DiagnosticLogEntryInput {
  timestamp?: string;
  level?: string;
  category?: string;
  message: string;
  metadata?: Record<string, unknown>;
}

export interface RedactedDiagnosticLogEntry {
  timestamp: string;
  level: string;
  category: string;
  message: string;
  metadata: Record<string, string>;
}

export interface DiagnosticPreferencesInput {
  theme?: string;
  transmitMode?: string;
  notifyChatMention?: boolean;
  autoCheckEnabled?: boolean;
  updateChannel?: UpdateChannel;
  customManifestUrl?: string;
}

export interface DiagnosticBundleInput {
  appVersion?: string;
  userAgent?: string;
  exportedAt?: string;
  safeModeActive?: boolean;
  update?: Partial<
    Pick<
      WebUpdateCheckState,
      | "channel"
      | "autoCheckEnabled"
      | "lastCheckedAt"
      | "status"
      | "latestVersion"
      | "updateRequired"
      | "customManifestUrl"
      | "errorMessage"
    >
  > | null;
  preferences?: DiagnosticPreferencesInput | null;
  crashBreadcrumb?: CrashBreadcrumb | null;
  entries?: readonly DiagnosticLogEntryInput[];
}

export interface RedactedDiagnosticBundle {
  schema_version: 1;
  metadata: {
    platform: "web";
    app_version: string;
    exported_at: string;
    user_agent_family: string;
    coarse_platform: string;
    safe_mode_active: boolean;
    update_channel: string;
    auto_check_enabled: boolean;
    last_update_check_at: string | null;
    update_state_summary: string;
    has_crash_breadcrumb: boolean;
    entry_count: number;
  };
  preferences: {
    theme: string;
    transmit_mode: string;
    notify_chat_mention: boolean;
    auto_check_enabled: boolean;
    update_channel: string;
    has_custom_manifest_url: boolean;
  };
  crash_breadcrumb: CrashBreadcrumb | null;
  entries: RedactedDiagnosticLogEntry[];
}

export interface DiagnosticUiLabels {
  diagnosticsSectionTitle: string;
  diagnosticsBundleTitle: string;
  diagnosticsDescription: string;
  downloadDiagnosticsButton: string;
  downloadStartedStatus: string;
  downloadFailedStatus: string;
  recoveryTitle: string;
  recoveryBadge: string;
  recoveryHeading: string;
  recoveryBody: string;
  credentialsPreservedNote: string;
  crashSummaryTitle: string;
  reloadAppButton: string;
  resetPrefsButton: string;
  resetPrefsDoneStatus: string;
  mandatoryBadge: string;
  mandatoryBannerTitle: string;
  mandatoryCannotSkip: string;
  minSupportedVersionLabel: string;
  activeCallMandatoryNotice: string;
}

function normalizeKey(key: string): string {
  return key.trim().toLowerCase().replace(/-/g, "_");
}

function isAuthSessionStorageKey(key: string): boolean {
  const lower = key.trim().toLowerCase();
  return lower === SESSION_AUTH_STORAGE_KEY_NAME.toLowerCase() || lower.includes("authsession");
}

export function isSensitiveDiagnosticsKey(key: string): boolean {
  const normalized = normalizeKey(key);
  return SENSITIVE_DIAGNOSTICS_KEYS.has(normalized) || isAuthSessionStorageKey(key);
}

function isValidKeyBoundary(input: string, offset: number): boolean {
  if (offset <= 0) return true;
  const prev = input[offset - 1];
  if (!/[A-Za-z0-9_-]/.test(prev)) {
    return true;
  }
  if ((prev === "n" || prev === "r" || prev === "t") && offset >= 2 && input[offset - 2] === "\\") {
    let slashCount = 0;
    let idx = offset - 2;
    while (idx >= 0 && input[idx] === "\\") {
      slashCount += 1;
      idx -= 1;
    }
    return slashCount % 2 === 1;
  }
  return false;
}

function isValidWordBoundary(input: string, offset: number): boolean {
  if (offset <= 0) return true;
  const prev = input[offset - 1];
  if (!/[A-Za-z0-9_]/.test(prev)) {
    return true;
  }
  if ((prev === "n" || prev === "r" || prev === "t") && offset >= 2 && input[offset - 2] === "\\") {
    let slashCount = 0;
    let idx = offset - 2;
    while (idx >= 0 && input[idx] === "\\") {
      slashCount += 1;
      idx -= 1;
    }
    return slashCount % 2 === 1;
  }
  return false;
}

function replaceQuotedSecret(
  match: string,
  prefix: string,
  sep: string,
  rawValue: string,
  offset: number,
  fullInput: string,
): string {
  if (!isValidKeyBoundary(fullInput, offset)) {
    return match;
  }
  if (rawValue.startsWith('\\\\\\"')) {
    return `${prefix}${sep}\\\\\\"${REDACTED_VALUE}\\\\\\"`;
  }
  if (rawValue.startsWith('\\"')) {
    return `${prefix}${sep}\\"${REDACTED_VALUE}\\"`;
  }
  if (rawValue.startsWith('"')) {
    return `${prefix}${sep}"${REDACTED_VALUE}"`;
  }
  if (rawValue.startsWith("'")) {
    return `${prefix}${sep}'${REDACTED_VALUE}'`;
  }
  return `${prefix}${sep}${REDACTED_VALUE}`;
}

export function stripUrlQueryAndFragment(input: string): string {
  if (!input) return input;
  return input
    .replace(URL_CREDENTIALS_REGEX, `$1${REDACTED_VALUE}@`)
    .replace(URL_QUERY_FRAGMENT_REGEX, "$1")
    .replace(RELATIVE_QUERY_FRAGMENT_REGEX, "$1");
}

function skipWs(src: string, idx: number, len: number): number {
  let i = idx;
  while (i < len) {
    const ch = src[i];
    if (ch !== " " && ch !== "\t" && ch !== "\n" && ch !== "\r") break;
    i += 1;
  }
  return i;
}

function scanJsonStringEnd(src: string, startQuoteIdx: number): number {
  const len = src.length;
  let i = startQuoteIdx + 1;
  while (i < len) {
    const ch = src[i];
    if (ch === "\\") {
      i += 2;
      continue;
    }
    if (ch === '"') {
      return i + 1;
    }
    i += 1;
  }
  return len;
}

function exceedsJsonStructDepth(src: string, maxDepth: number): boolean {
  const len = src.length;
  let depth = 0;
  let inString = false;
  let i = 0;
  while (i < len) {
    const ch = src[i];
    if (inString) {
      if (ch === "\\") {
        i += 2;
        continue;
      }
      if (ch === '"') {
        inString = false;
      }
      i += 1;
      continue;
    }
    if (ch === '"') {
      inString = true;
    } else if (ch === "{" || ch === "[") {
      depth += 1;
      if (depth > maxDepth) return true;
    } else if (ch === "}" || ch === "]") {
      depth -= 1;
    }
    i += 1;
  }
  return false;
}

function skipJsonValueEnd(src: string, startIdx: number): number {
  const len = src.length;
  const ch = src[startIdx];
  if (ch === '"') {
    return scanJsonStringEnd(src, startIdx);
  }
  if (ch === "{" || ch === "[") {
    let depth = 0;
    let inString = false;
    let i = startIdx;
    while (i < len) {
      const c = src[i];
      if (inString) {
        if (c === "\\") {
          i += 2;
          continue;
        }
        if (c === '"') inString = false;
        i += 1;
        continue;
      }
      if (c === '"') {
        inString = true;
      } else if (c === "{" || c === "[") {
        depth += 1;
      } else if (c === "}" || c === "]") {
        depth -= 1;
        if (depth === 0) return i + 1;
      }
      i += 1;
    }
    return len;
  }
  let i = startIdx;
  while (i < len) {
    const c = src[i];
    if (c === "," || c === "}" || c === "]" || c === " " || c === "\t" || c === "\n" || c === "\r") {
      break;
    }
    i += 1;
  }
  return i;
}

const JSON_REDACTED_TOKEN = JSON.stringify(REDACTED_VALUE);
const JSON_REDACTED_IP_TOKEN = JSON.stringify(REDACTED_IP);

/**
 * Layer 1 linear in-place token redactor for validated RFC 8259 JSON strings.
 * Preserves all structural whitespace and indentation for byte-level idempotency.
 */
function redactValidatedJsonInPlace(
  src: string,
  depth: number,
  structDepth: number,
): string | null {
  if (structDepth > MAX_JSON_STRUCT_DEPTH) return null;
  const len = src.length;
  let changed = false;
  let out = "";

  const walkValue = (startIdx: number, curStructDepth: number): number | null => {
    if (curStructDepth > MAX_JSON_STRUCT_DEPTH) return null;
    const ch = src[startIdx];
    if (ch === '"') {
      const endIdx = scanJsonStringEnd(src, startIdx);
      const rawToken = src.slice(startIdx, endIdx);
      const decoded = JSON.parse(rawToken) as string;
      const redacted = redactDiagnosticsTextInternal(decoded, depth + 1);
      if (redacted === decoded) {
        out += rawToken;
      } else {
        out += JSON.stringify(redacted);
        changed = true;
      }
      return endIdx;
    }
    if (ch === "{") {
      if (curStructDepth + 1 > MAX_JSON_STRUCT_DEPTH) return null;
      out += "{";
      let i = startIdx + 1;
      while (i < len) {
        const wsEnd = skipWs(src, i, len);
        out += src.slice(i, wsEnd);
        i = wsEnd;
        if (i >= len) return null;
        if (src[i] === "}") {
          out += "}";
          return i + 1;
        }
        const keyEnd = scanJsonStringEnd(src, i);
        const rawKeyToken = src.slice(i, keyEnd);
        const decodedKey = JSON.parse(rawKeyToken) as string;
        out += rawKeyToken;
        i = keyEnd;

        const colonIdx = skipWs(src, i, len);
        out += src.slice(i, colonIdx);
        if (src[colonIdx] !== ":") return null;
        out += ":";
        i = skipWs(src, colonIdx + 1, len);
        out += src.slice(colonIdx + 1, i);

        if (isSensitiveDiagnosticsKey(decodedKey)) {
          const valEnd = skipJsonValueEnd(src, i);
          const rawVal = src.slice(i, valEnd);
          const normalizedKey = normalizeKey(decodedKey);
          if (
            rawVal === JSON_REDACTED_TOKEN ||
            (IP_ONLY_SENSITIVE_KEYS.has(normalizedKey) && rawVal === JSON_REDACTED_IP_TOKEN)
          ) {
            out += rawVal;
          } else {
            out += JSON_REDACTED_TOKEN;
            changed = true;
          }
          i = valEnd;
        } else {
          const nextIdx = walkValue(i, curStructDepth + 1);
          if (nextIdx === null) return null;
          i = nextIdx;
        }

        const postWsEnd = skipWs(src, i, len);
        out += src.slice(i, postWsEnd);
        i = postWsEnd;
        if (src[i] === ",") {
          out += ",";
          i += 1;
        } else if (src[i] === "}") {
          out += "}";
          return i + 1;
        } else {
          return null;
        }
      }
      return null;
    }
    if (ch === "[") {
      if (curStructDepth + 1 > MAX_JSON_STRUCT_DEPTH) return null;
      out += "[";
      let i = startIdx + 1;
      while (i < len) {
        const wsEnd = skipWs(src, i, len);
        out += src.slice(i, wsEnd);
        i = wsEnd;
        if (i >= len) return null;
        if (src[i] === "]") {
          out += "]";
          return i + 1;
        }
        const nextIdx = walkValue(i, curStructDepth + 1);
        if (nextIdx === null) return null;
        i = nextIdx;

        const postWsEnd = skipWs(src, i, len);
        out += src.slice(i, postWsEnd);
        i = postWsEnd;
        if (src[i] === ",") {
          out += ",";
          i += 1;
        } else if (src[i] === "]") {
          out += "]";
          return i + 1;
        } else {
          return null;
        }
      }
      return null;
    }
    const valEnd = skipJsonValueEnd(src, startIdx);
    out += src.slice(startIdx, valEnd);
    return valEnd;
  };

  const end = walkValue(0, structDepth);
  if (end === null || end !== len) return null;
  return changed ? out : src;
}

function getTrimOffsets(input: string): { start: number; end: number } {
  let start = 0;
  let end = input.length;
  while (start < end && /\s/.test(input[start])) start += 1;
  while (end > start && /\s/.test(input[end - 1])) end -= 1;
  return { start, end };
}

function tryRedactStructuredJson(input: string, depth: number): string | null {
  if (depth >= MAX_JSON_REDACTION_DEPTH) return null;
  const { start, end } = getTrimOffsets(input);
  if (end - start < 2) return null;
  const first = input[start];
  const last = input[end - 1];
  if (first === '"' && last === '"') {
    const trimmed = input.slice(start, end);
    let decoded: unknown;
    try {
      decoded = JSON.parse(trimmed);
    } catch {
      return null;
    }
    if (typeof decoded !== "string") return null;
    const redacted = redactDiagnosticsTextInternal(decoded, depth + 1);
    if (redacted === decoded) return input;
    return `${input.slice(0, start)}${JSON.stringify(redacted)}${input.slice(end)}`;
  }
  if (!((first === "{" && last === "}") || (first === "[" && last === "]"))) {
    return null;
  }
  const trimmed = input.slice(start, end);
  if (exceedsJsonStructDepth(trimmed, MAX_JSON_STRUCT_DEPTH)) {
    return null;
  }
  try {
    JSON.parse(trimmed);
  } catch {
    return null;
  }
  let redactedTrimmed: string | null = null;
  try {
    redactedTrimmed = redactValidatedJsonInPlace(trimmed, depth, 0);
  } catch {
    return null;
  }
  if (redactedTrimmed === null) return null;
  if (redactedTrimmed === trimmed) return input;
  return `${input.slice(0, start)}${redactedTrimmed}${input.slice(end)}`;
}

function tryUnwrapEscapedJson(input: string, depth: number): string | null {
  if (depth >= MAX_JSON_REDACTION_DEPTH) return null;
  const { start, end } = getTrimOffsets(input);
  if (end - start < 2) return null;
  const first = input[start];
  const last = input[end - 1];
  if (!((first === "{" && last === "}") || (first === "[" && last === "]"))) {
    return null;
  }
  const trimmed = input.slice(start, end);
  if (!trimmed.includes('\\"')) return null;
  let unescaped: unknown;
  try {
    unescaped = JSON.parse(`"${trimmed}"`);
  } catch {
    return null;
  }
  if (typeof unescaped !== "string") return null;
  const redactedUnescaped = tryRedactJsonOrEscapedJson(unescaped, depth + 1);
  if (redactedUnescaped === null) return null;
  if (redactedUnescaped === unescaped) return input;
  const reescaped = JSON.stringify(redactedUnescaped).slice(1, -1);
  return `${input.slice(0, start)}${reescaped}${input.slice(end)}`;
}

function tryRedactJsonOrEscapedJson(input: string, depth: number): string | null {
  const structured = tryRedactStructuredJson(input, depth);
  if (structured !== null) return structured;
  return tryUnwrapEscapedJson(input, depth);
}

interface LineScanContext {
  containerMode: "none" | "json_double" | "json_escaped_double";
  openBraces: number;
  lastNonWs: string;
}

function advanceLineContext(input: string, from: number, to: number, ctx: LineScanContext): void {
  let i = from;
  while (i < to) {
    const ch = input[i];
    if (ch === "\n" || ch === "\r") {
      ctx.containerMode = "none";
      ctx.openBraces = 0;
      ctx.lastNonWs = "";
      i += 1;
      continue;
    }
    if (ctx.containerMode === "none") {
      if (ch === "\\" && input[i + 1] === '"') {
        if (ctx.openBraces > 0 && ctx.lastNonWs === ":") {
          ctx.containerMode = "json_escaped_double";
        }
        ctx.lastNonWs = '"';
        i += 2;
        continue;
      }
      if (ch === '"') {
        if (ctx.openBraces > 0 && ctx.lastNonWs === ":") {
          ctx.containerMode = "json_double";
        }
        ctx.lastNonWs = '"';
        i += 1;
        continue;
      }
      if (ch === "{") {
        ctx.openBraces += 1;
        ctx.lastNonWs = "{";
        i += 1;
        continue;
      }
      if (ch === "}") {
        if (ctx.openBraces > 0) ctx.openBraces -= 1;
        ctx.lastNonWs = "}";
        i += 1;
        continue;
      }
      if (ch !== " " && ch !== "\t") {
        ctx.lastNonWs = ch;
      }
      i += 1;
      continue;
    }
    if (ctx.containerMode === "json_double") {
      if (ch === "\\") {
        i += i + 1 < to ? 2 : 1;
        continue;
      }
      if (ch === '"') {
        ctx.containerMode = "none";
        ctx.lastNonWs = '"';
      }
      i += 1;
      continue;
    }
    // containerMode === "json_escaped_double"
    if (ch === "\\" && input[i + 1] === "\\") {
      i += 2;
      continue;
    }
    if (ch === "\\" && input[i + 1] === '"') {
      ctx.containerMode = "none";
      ctx.lastNonWs = '"';
      i += 2;
      continue;
    }
    i += 1;
  }
}

function isJsonDoubleClose(input: string, quotePos: number): boolean {
  const len = input.length;
  let i = quotePos + 1;
  while (i < len && (input[i] === " " || input[i] === "\t")) i += 1;
  if (i >= len) return true;
  const ch = input[i];
  if (ch === "}" || ch === "]" || ch === "\r" || ch === "\n") return true;
  if (ch === ",") {
    i += 1;
    while (i < len && (input[i] === " " || input[i] === "\t")) i += 1;
    return input[i] === '"';
  }
  return false;
}

function isJsonEscapedDoubleClose(input: string, backslashPos: number): boolean {
  const len = input.length;
  let i = backslashPos + 2;
  while (i < len && (input[i] === " " || input[i] === "\t")) i += 1;
  if (i >= len) return true;
  const ch = input[i];
  if (ch === "}" || ch === "]" || ch === "\r" || ch === "\n") return true;
  if (ch === ",") {
    i += 1;
    while (i < len && (input[i] === " " || input[i] === "\t")) i += 1;
    return input[i] === "\\" && input[i + 1] === '"';
  }
  return false;
}

function findBareHeaderValueEnd(input: string, valueStart: number, ctx: LineScanContext): number {
  const len = input.length;
  let i = valueStart;
  let innerBraces = 0;

  while (i < len) {
    const ch = input[i];
    if (ch === "\n" || ch === "\r") break;

    if (ch === "\\") {
      // Count consecutive backslashes once so even pairs (`\\n`, `\\`) stay intact
      // while odd backslashes before `n`/`r` break cleanly at the escape boundary.
      let slashCount = 0;
      let j = i;
      while (j < len && input[j] === "\\") {
        slashCount += 1;
        j += 1;
      }
      const after = j < len ? input[j] : "";
      if (slashCount % 2 === 1 && (after === "n" || after === "r")) {
        return j - 1;
      }
      if (ctx.containerMode === "json_double") {
        i = slashCount % 2 === 1 && j < len ? j + 1 : j;
        continue;
      }
      if (ctx.containerMode === "json_escaped_double") {
        if (slashCount % 2 === 1 && after === '"') {
          if (isJsonEscapedDoubleClose(input, j - 1)) {
            return j - 1;
          }
          i = j + 1;
          continue;
        }
        i = j;
        continue;
      }
      i = j;
      continue;
    }

    if (ctx.containerMode === "none") {
      if (ch === "{") {
        innerBraces += 1;
      } else if (ch === "}") {
        if (innerBraces > 0) {
          innerBraces -= 1;
        } else if (ctx.openBraces > 0) {
          break;
        }
      }
      i += 1;
      continue;
    }

    if (ctx.containerMode === "json_double" && ch === '"' && isJsonDoubleClose(input, i)) {
      break;
    }

    i += 1;
  }
  return i;
}

/**
 * Single-pass O(N) redactor for unquoted `Authorization:`, `Cookie:`, and
 * `Set-Cookie:` headers in non-JSON / malformed fallback text.
 */
function redactBareHeaderSecrets(input: string): string {
  BARE_HEADER_KEY_REGEX.lastIndex = 0;
  let match = BARE_HEADER_KEY_REGEX.exec(input);
  if (!match) return input;

  const ctx: LineScanContext = {
    containerMode: "none",
    openBraces: 0,
    lastNonWs: "",
  };
  let cursor = 0;
  let out = "";

  while (match !== null) {
    const matchStart = match.index;
    if (matchStart < cursor || !isValidKeyBoundary(input, matchStart)) {
      match = BARE_HEADER_KEY_REGEX.exec(input);
      continue;
    }
    advanceLineContext(input, cursor, matchStart, ctx);
    const valueStart = matchStart + match[0].length;
    const valueEnd = findBareHeaderValueEnd(input, valueStart, ctx);
    out += input.slice(cursor, valueStart);
    out += valueEnd > valueStart ? REDACTED_VALUE : "";
    cursor = valueEnd;
    BARE_HEADER_KEY_REGEX.lastIndex = valueEnd;
    match = BARE_HEADER_KEY_REGEX.exec(input);
  }

  out += input.slice(cursor);
  return out;
}

function replaceIfValidBoundary(
  regex: RegExp,
  input: string,
  formatReplacement: (args: string[]) => string,
  validator: (input: string, offset: number) => boolean = isValidKeyBoundary,
): string {
  return input.replace(regex, (...rawArgs: unknown[]) => {
    const match = String(rawArgs[0]);
    const fullInput = String(rawArgs[rawArgs.length - 1]);
    const offset = Number(rawArgs[rawArgs.length - 2]);
    if (!validator(fullInput, offset)) {
      return match;
    }
    const captures = rawArgs.slice(1, rawArgs.length - 2).map((item) => String(item ?? ""));
    return formatReplacement(captures);
  });
}

function redactPlainDiagnosticsText(input: string): string {
  let out = stripUrlQueryAndFragment(input);
  out = out.replace(HEADER_SECRET_REGEX, replaceQuotedSecret);
  out = redactBareHeaderSecrets(out);
  out = replaceIfValidBoundary(BEARER_REGEX, out, (c) => `${c[0]} ${REDACTED_VALUE}`, isValidWordBoundary);
  out = replaceIfValidBoundary(BASIC_AUTH_REGEX, out, (c) => `${c[0]} ${REDACTED_VALUE}`, isValidWordBoundary);
  out = out.replace(KEY_VALUE_SECRET_REGEX, replaceQuotedSecret);
  out = out.replace(COLON_SECRET_REGEX, replaceQuotedSecret);
  out = replaceIfValidBoundary(JWT_REGEX, out, () => REDACTED_VALUE);
  out = out.replace(IPV6_REGEX, REDACTED_IP);
  out = out.replace(IPV4_REGEX, REDACTED_IP);
  return out;
}

function redactDiagnosticsTextInternal(input: string, depth: number): string {
  if (!input) return input;
  // Layer 1 & Layer 2: validated JSON (preserving whitespace) and escaped JSON wrappers.
  const structured = tryRedactJsonOrEscapedJson(input, depth);
  if (structured !== null) {
    return structured;
  }
  // Layer 3: hardened non-JSON / truncated / malformed fallback.
  return redactPlainDiagnosticsText(input);
}

export function redactDiagnosticsText(input: string): string {
  if (!input) return input;
  return redactDiagnosticsTextInternal(input, 0);
}

export function doubleRedactText(input: string): string {
  if (!input) return input;
  const first = stripUrlQueryAndFragment(redactDiagnosticsText(input));
  return stripUrlQueryAndFragment(redactDiagnosticsText(first));
}

export function redactDiagnosticsMetadata(
  metadata: Record<string, unknown>,
): Record<string, string> {
  const sanitized: Record<string, string> = {};
  for (const [key, value] of Object.entries(metadata)) {
    if (isAuthSessionStorageKey(key)) {
      continue;
    }
    if (isSensitiveDiagnosticsKey(key)) {
      sanitized[key] = REDACTED_VALUE;
    } else {
      sanitized[key] = doubleRedactText(String(value ?? ""));
    }
  }
  return sanitized;
}

export function truncateUtf16(input: string, maxLength: number): { text: string; truncated: boolean } {
  if (maxLength <= 0) return { text: "", truncated: input.length > 0 };
  if (input.length <= maxLength) return { text: input, truncated: false };
  return {
    text: `${input.slice(0, Math.max(0, maxLength - 1))}…`,
    truncated: true,
  };
}

export function coerceUserAgentFamily(rawUserAgent: string): string {
  const ua = rawUserAgent.toLowerCase();
  if (!ua) return "unknown";
  if (ua.includes("edg/") || ua.includes("chrome/") || ua.includes("chromium/") || ua.includes("crios/")) {
    return "chromium";
  }
  if (ua.includes("firefox/") || ua.includes("fxios/")) {
    return "firefox";
  }
  if (ua.includes("safari/")) {
    return "safari";
  }
  if (ua.includes("applewebkit/")) {
    return "webkit";
  }
  return "unknown";
}

export function coerceCoarsePlatform(rawUserAgent: string): string {
  const ua = rawUserAgent.toLowerCase();
  if (!ua) return "unknown";
  if (ua.includes("android")) return "android";
  if (ua.includes("iphone") || ua.includes("ipad") || ua.includes("ipod")) return "ios";
  if (ua.includes("cros")) return "chromeos";
  if (ua.includes("mac os") || ua.includes("macintosh")) return "macos";
  if (ua.includes("windows")) return "windows";
  if (ua.includes("linux")) return "linux";
  return "unknown";
}

function readNavigatorUserAgent(): string {
  try {
    const nav = (globalThis as { navigator?: { userAgent?: unknown } }).navigator;
    return typeof nav?.userAgent === "string" ? nav.userAgent : "";
  } catch {
    return "";
  }
}

export function resolveDefaultLocalStorage(): DiagnosticsStorageLike | null {
  try {
    const ls = (globalThis as { localStorage?: DiagnosticsStorageLike }).localStorage;
    if (ls && (typeof ls.removeItem === "function" || typeof ls.setItem === "function")) {
      return ls;
    }
  } catch {
    // Ignore storage access errors in restricted environments.
  }
  return null;
}

/**
 * Clears ONLY the explicit local preference keys (`updatePrefs`, `audioPrefs`,
 * `mention_prefs`). Never touches `mumbo.web.authSession.v1` or `storage.clear()`.
 */
export function resetLocalPreferences(
  storage: DiagnosticsStorageLike | null = resolveDefaultLocalStorage(),
): string[] {
  if (!storage || typeof storage.removeItem !== "function") {
    return [];
  }
  const removed: string[] = [];
  for (const key of RESETTABLE_PREFERENCE_STORAGE_KEYS) {
    try {
      storage.removeItem(key);
      removed.push(key);
    } catch {
      // Ignore individual key removal errors so recovery remains usable.
    }
  }
  return removed;
}

export function normalizeCrashBreadcrumb(input: {
  source: CrashSource;
  name?: string;
  message?: string;
  stack?: string | readonly string[];
  timestamp?: string;
  appVersion?: string;
  truncated?: boolean;
}): CrashBreadcrumb {
  const safeName = truncateUtf16(
    doubleRedactText((input.name ?? "Error").replace(/[\r\n\t]+/g, " ").trim() || "Error"),
    MAX_CRASH_NAME_LENGTH,
  );
  const safeMessage = truncateUtf16(
    doubleRedactText((input.message ?? "Unexpected error").replace(/[\r\n\t]+/g, " ").trim() || "Unexpected error"),
    MAX_CRASH_MESSAGE_LENGTH,
  );

  let rawFrames: string[] = [];
  if (typeof input.stack === "string") {
    rawFrames = input.stack
      .split(/\r?\n/)
      .map((line) => line.trim())
      .filter((line) => line.length > 0);
  } else if (Array.isArray(input.stack)) {
    rawFrames = input.stack
      .map((line) => String(line ?? "").trim())
      .filter((line) => line.length > 0);
  }

  let truncated = Boolean(input.truncated) || safeName.truncated || safeMessage.truncated;
  if (rawFrames.length > MAX_CRASH_STACK_FRAMES) {
    truncated = true;
    rawFrames = rawFrames.slice(0, MAX_CRASH_STACK_FRAMES);
  }

  const sanitizedFrames: string[] = [];
  let totalStackChars = 0;
  for (const frame of rawFrames) {
    const cleaned = doubleRedactText(frame);
    const frameCapped = truncateUtf16(cleaned, MAX_CRASH_MESSAGE_LENGTH);
    if (frameCapped.truncated) {
      truncated = true;
    }
    const remaining = MAX_CRASH_STACK_LENGTH - totalStackChars;
    if (remaining <= 0) {
      truncated = true;
      break;
    }
    if (frameCapped.text.length > remaining) {
      sanitizedFrames.push(truncateUtf16(frameCapped.text, remaining).text);
      totalStackChars = MAX_CRASH_STACK_LENGTH;
      truncated = true;
      break;
    }
    sanitizedFrames.push(frameCapped.text);
    totalStackChars += frameCapped.text.length;
  }

  const timestamp =
    typeof input.timestamp === "string" && Number.isFinite(Date.parse(input.timestamp))
      ? new Date(input.timestamp).toISOString()
      : new Date().toISOString();
  const appVersion =
    typeof input.appVersion === "string" && input.appVersion.trim().length > 0
      ? truncateUtf16(doubleRedactText(input.appVersion.trim()), 64).text
      : getRuntimeWebVersion();

  return {
    schema_version: 1,
    timestamp,
    app_version: appVersion,
    platform: "web",
    source: input.source,
    name: safeName.text,
    message: safeMessage.text,
    call_stack_symbols: sanitizedFrames,
    truncated,
  };
}

function summarizeUpdateState(
  update: DiagnosticBundleInput["update"],
): string {
  if (!update || !update.status) return "idle";
  switch (update.status) {
    case "available": {
      const version =
        typeof update.latestVersion === "string" && update.latestVersion.trim().length > 0
          ? truncateUtf16(doubleRedactText(update.latestVersion.trim()), 64).text
          : "unknown";
      return update.updateRequired
        ? `update_available_mandatory(${version})`
        : `update_available(${version})`;
    }
    case "checking":
      return "checking";
    case "up_to_date":
      return "up_to_date";
    case "error": {
      const safeErr = update.errorMessage
        ? truncateUtf16(
            doubleRedactText(update.errorMessage).replace(
              /(?:https?|wss?):\/\/[^\s"'<>]+/gi,
              "<redacted-url>",
            ),
            MAX_UPDATE_ERROR_SUMMARY_LENGTH,
          ).text
        : "unknown";
      return `error(${safeErr})`;
    }
    default:
      return "idle";
  }
}

export function buildRedactedDiagnosticBundle(
  input: DiagnosticBundleInput = {},
): RedactedDiagnosticBundle {
  const appVersion =
    typeof input.appVersion === "string" && input.appVersion.trim().length > 0
      ? truncateUtf16(doubleRedactText(input.appVersion.trim()), 64).text
      : getRuntimeWebVersion();
  const exportedAt =
    typeof input.exportedAt === "string" && Number.isFinite(Date.parse(input.exportedAt))
      ? new Date(input.exportedAt).toISOString()
      : new Date().toISOString();
  const rawUa = typeof input.userAgent === "string" ? input.userAgent : readNavigatorUserAgent();
  const update = input.update ?? null;
  const prefs = input.preferences ?? null;

  const updateChannel =
    update?.channel === "preview" || prefs?.updateChannel === "preview" ? "preview" : "stable";
  const autoCheckEnabled =
    typeof update?.autoCheckEnabled === "boolean"
      ? update.autoCheckEnabled
      : typeof prefs?.autoCheckEnabled === "boolean"
        ? prefs.autoCheckEnabled
        : true;
  const lastCheckedAt =
    typeof update?.lastCheckedAt === "string" && Number.isFinite(Date.parse(update.lastCheckedAt))
      ? new Date(update.lastCheckedAt).toISOString()
      : null;

  const crashBreadcrumb = input.crashBreadcrumb
    ? normalizeCrashBreadcrumb({
        source: input.crashBreadcrumb.source,
        name: input.crashBreadcrumb.name,
        message: input.crashBreadcrumb.message,
        stack: input.crashBreadcrumb.call_stack_symbols,
        timestamp: input.crashBreadcrumb.timestamp,
        appVersion: input.crashBreadcrumb.app_version || appVersion,
        truncated: input.crashBreadcrumb.truncated,
      })
    : null;

  const rawEntries = Array.isArray(input.entries) ? input.entries.slice(-MAX_DIAGNOSTIC_ENTRIES) : [];
  const entries: RedactedDiagnosticLogEntry[] = rawEntries.map((entry) => ({
    timestamp:
      typeof entry.timestamp === "string" && Number.isFinite(Date.parse(entry.timestamp))
        ? new Date(entry.timestamp).toISOString()
        : exportedAt,
    level: truncateUtf16(doubleRedactText(entry.level ?? "info"), 32).text,
    category: truncateUtf16(doubleRedactText(entry.category ?? "ui"), 32).text,
    message: truncateUtf16(doubleRedactText(String(entry.message ?? "")), MAX_CRASH_MESSAGE_LENGTH).text,
    metadata: entry.metadata ? redactDiagnosticsMetadata(entry.metadata) : {},
  }));

  const hasCustomManifestUrl =
    Boolean(update?.customManifestUrl?.trim()) || Boolean(prefs?.customManifestUrl?.trim());
  const theme =
    prefs?.theme === "light" || prefs?.theme === "dark" || prefs?.theme === "system"
      ? prefs.theme
      : "system";
  const transmitMode =
    prefs?.transmitMode === "ptt" || prefs?.transmitMode === "vad"
      ? prefs.transmitMode
      : "vad";

  return {
    schema_version: DIAGNOSTIC_BUNDLE_SCHEMA_VERSION,
    metadata: {
      platform: "web",
      app_version: appVersion,
      exported_at: exportedAt,
      user_agent_family: coerceUserAgentFamily(rawUa),
      coarse_platform: coerceCoarsePlatform(rawUa),
      safe_mode_active: Boolean(input.safeModeActive),
      update_channel: updateChannel,
      auto_check_enabled: autoCheckEnabled,
      last_update_check_at: lastCheckedAt,
      update_state_summary: doubleRedactText(summarizeUpdateState(update)),
      has_crash_breadcrumb: crashBreadcrumb !== null,
      entry_count: entries.length,
    },
    preferences: {
      theme,
      transmit_mode: transmitMode,
      notify_chat_mention:
        typeof prefs?.notifyChatMention === "boolean" ? prefs.notifyChatMention : true,
      auto_check_enabled: autoCheckEnabled,
      update_channel: updateChannel,
      has_custom_manifest_url: hasCustomManifestUrl,
    },
    crash_breadcrumb: crashBreadcrumb,
    entries,
  };
}

const UTF8_ENCODER = new TextEncoder();

function utf8ByteLength(value: string): number {
  return UTF8_ENCODER.encode(value).length;
}

/**
 * Serializes a double-redacted bundle as bounded UTF-8 JSON (<= 64 KiB).
 */
export function serializeRedactedDiagnosticBundle(
  bundle: RedactedDiagnosticBundle,
  maxBytes: number = MAX_DIAGNOSTIC_BUNDLE_BYTES,
): string {
  const safeMax = Number.isFinite(maxBytes) && maxBytes >= 1024 ? Math.floor(maxBytes) : MAX_DIAGNOSTIC_BUNDLE_BYTES;
  const working: RedactedDiagnosticBundle = {
    schema_version: 1,
    metadata: { ...bundle.metadata },
    preferences: { ...bundle.preferences },
    crash_breadcrumb: bundle.crash_breadcrumb
      ? {
          ...bundle.crash_breadcrumb,
          call_stack_symbols: [...bundle.crash_breadcrumb.call_stack_symbols],
        }
      : null,
    entries: bundle.entries.map((entry) => ({
      ...entry,
      metadata: { ...entry.metadata },
    })),
  };

  let serialized = JSON.stringify(working, null, 2);
  while (utf8ByteLength(serialized) > safeMax && working.entries.length > 0) {
    working.entries.shift();
    working.metadata.entry_count = working.entries.length;
    serialized = JSON.stringify(working, null, 2);
  }

  if (utf8ByteLength(serialized) > safeMax && working.crash_breadcrumb) {
    while (
      utf8ByteLength(serialized) > safeMax &&
      working.crash_breadcrumb.call_stack_symbols.length > 0
    ) {
      working.crash_breadcrumb.call_stack_symbols.pop();
      working.crash_breadcrumb.truncated = true;
      serialized = JSON.stringify(working, null, 2);
    }
    if (utf8ByteLength(serialized) > safeMax) {
      working.crash_breadcrumb.message = truncateUtf16(working.crash_breadcrumb.message, 128).text;
      working.crash_breadcrumb.truncated = true;
      serialized = JSON.stringify(working, null, 2);
    }
  }

  return serialized;
}

/**
 * Triggers a 1-click client-side JSON file download (`mumbo-diagnostics-redacted.json`).
 * Never throws if DOM or Blob APIs are unavailable.
 */
export function downloadRedactedDiagnosticBundle(
  bundleOrJson: RedactedDiagnosticBundle | string,
  filename: string = DIAGNOSTIC_BUNDLE_FILENAME,
): boolean {
  try {
    if (
      typeof document === "undefined" ||
      typeof Blob === "undefined" ||
      typeof URL === "undefined" ||
      typeof URL.createObjectURL !== "function"
    ) {
      return false;
    }
    const json =
      typeof bundleOrJson === "string"
        ? bundleOrJson
        : serializeRedactedDiagnosticBundle(bundleOrJson);
    const blob = new Blob([json], { type: "application/json;charset=utf-8" });
    const objectUrl = URL.createObjectURL(blob);
    const link = document.createElement("a");
    link.href = objectUrl;
    link.download = filename;
    link.rel = "noopener noreferrer";
    link.style.display = "none";
    const parent = document.body ?? document.documentElement;
    parent?.appendChild(link);
    link.click();
    link.remove();
    if (typeof URL.revokeObjectURL === "function") {
      if (typeof setTimeout === "function") {
        setTimeout(() => {
          try {
            URL.revokeObjectURL(objectUrl);
          } catch {
            // Ignore revoke failures.
          }
        }, 1_000);
      } else {
        URL.revokeObjectURL(objectUrl);
      }
    }
    return true;
  } catch {
    return false;
  }
}

export function getDiagnosticUiLabels(locale: string = "en"): DiagnosticUiLabels {
  const isZh = locale.trim().toLowerCase().startsWith("zh");
  if (isZh) {
    return {
      diagnosticsSectionTitle: "诊断",
      diagnosticsBundleTitle: "Mumbo 脱敏诊断包",
      diagnosticsDescription:
        "导出双重脱敏诊断包，包含版本、恢复状态、更新状态、可选崩溃摘要及非敏感偏好标志。会话令牌、JWT、密钥、Cookie、查询参数、私信正文与对端 ID 均已移除。",
      downloadDiagnosticsButton: "下载脱敏诊断包",
      downloadStartedStatus: "已下载脱敏诊断包。",
      downloadFailedStatus: "当前浏览器无法下载诊断包。",
      recoveryTitle: "安全模式恢复",
      recoveryBadge: "恢复",
      recoveryHeading: "Mumbo 检测到意外错误。",
      recoveryBody:
        "您的界面遇到未捕获的运行时错误。您可以重新加载应用、仅重置本地偏好设置，或下载脱敏诊断包。",
      credentialsPreservedNote: "您在当前标签页中的会话凭据会被完整保留，不会被清除。",
      crashSummaryTitle: "上次崩溃摘要（已脱敏）",
      reloadAppButton: "重新加载应用",
      resetPrefsButton: "重置本地偏好设置",
      resetPrefsDoneStatus: "已重置本地偏好设置，重新加载后生效。",
      mandatoryBadge: "必需",
      mandatoryBannerTitle: "必需的安全或兼容性更新",
      mandatoryCannotSkip: "此更新为必需更新，无法跳过。",
      minSupportedVersionLabel: "最低支持版本",
      activeCallMandatoryNotice: "语音通话进行中 — 未经您确认，通话不会被中断。",
    };
  }
  return {
    diagnosticsSectionTitle: "Diagnostics",
    diagnosticsBundleTitle: "Mumbo Redacted Diagnostics",
    diagnosticsDescription:
      "Export a double-redacted diagnostic bundle containing version, recovery state, update status, optional crash summary, and non-secret preference flags. Session tokens, JWTs, secrets, cookies, query strings, DM bodies, and peer IDs are removed.",
    downloadDiagnosticsButton: "Download Redacted Diagnostics",
    downloadStartedStatus: "Redacted diagnostics downloaded.",
    downloadFailedStatus: "Unable to download diagnostics in this browser.",
    recoveryTitle: "Safe Mode Recovery",
    recoveryBadge: "Recovery",
    recoveryHeading: "Mumbo detected an unexpected interruption.",
    recoveryBody:
      "An uncaught runtime error occurred. Reload the app, reset local preferences only, or download a redacted diagnostic bundle.",
    credentialsPreservedNote:
      "Your saved session credentials are preserved and will not be cleared.",
    crashSummaryTitle: "Last Crash Summary (Redacted)",
    reloadAppButton: "Reload App",
    resetPrefsButton: "Reset Local Preferences",
    resetPrefsDoneStatus: "Local preferences reset. Reload to apply defaults.",
    mandatoryBadge: "Required",
    mandatoryBannerTitle: "Required Security or Compatibility Update",
    mandatoryCannotSkip: "This update is required and cannot be skipped.",
    minSupportedVersionLabel: "Minimum supported version",
    activeCallMandatoryNotice:
      "Voice call in progress — your call will not be interrupted without your confirmation.",
  };
}
