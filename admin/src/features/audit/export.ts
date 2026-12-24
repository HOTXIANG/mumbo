import type { AuditEntry } from "../../api/types.ts";

const REDACTED_VALUE = "[REDACTED]";

const SENSITIVE_KEY_PATTERN =
  /(secret|token|password|passwd|cookie|set-cookie|authorization|api[-_]?key|private[-_]?key|jwt|session[-_]?id|csrf)/i;

const JWT_PATTERN = /\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{6,}\b/g;
const BEARER_PATTERN = /\bBearer\s+[A-Za-z0-9._~+/-]+=*/gi;
const KV_SECRET_PATTERN =
  /\b(LIVEKIT_API_SECRET|MUMBO_MCP_AUTH_TOKEN|MUMBO_ADMIN_BOOTSTRAP_TOKEN|mumbo_admin_session)\s*=\s*[^\s,;]+/gi;

export function redactStringValue(raw: string): string {
  return raw
    .replace(KV_SECRET_PATTERN, "$1=[REDACTED]")
    .replace(BEARER_PATTERN, "Bearer [REDACTED]")
    .replace(JWT_PATTERN, "[REDACTED_JWT]");
}

export function redactUnknown(value: unknown, depth = 0): unknown {
  if (depth > 8) return REDACTED_VALUE;
  if (typeof value === "string") return redactStringValue(value);
  if (value === null || typeof value === "number" || typeof value === "boolean") return value;
  if (Array.isArray(value)) {
    return value.map((item) => redactUnknown(item, depth + 1));
  }
  if (typeof value === "object") {
    const out: Record<string, unknown> = {};
    for (const [k, v] of Object.entries(value as Record<string, unknown>)) {
      if (SENSITIVE_KEY_PATTERN.test(k)) {
        out[k] = REDACTED_VALUE;
      } else {
        out[k] = redactUnknown(v, depth + 1);
      }
    }
    return out;
  }
  return String(value);
}

export function redactAuditEntryForExport(entry: AuditEntry): AuditEntry {
  return {
    id: redactStringValue(entry.id),
    timestamp: entry.timestamp,
    actor: redactStringValue(entry.actor),
    role: redactStringValue(entry.role),
    action: redactStringValue(entry.action),
    target: redactStringValue(entry.target),
    reason: entry.reason !== undefined ? redactStringValue(entry.reason) : undefined,
    client_ip: entry.client_ip !== undefined ? redactStringValue(entry.client_ip) : undefined,
    outcome: redactStringValue(entry.outcome),
    metadata: entry.metadata
      ? (redactUnknown(entry.metadata) as Record<string, unknown>)
      : undefined,
  };
}

export function formatAuditJSON(entries: ReadonlyArray<AuditEntry>): string {
  const safe = entries.map(redactAuditEntryForExport);
  return JSON.stringify(
    {
      exported_at: new Date().toISOString(),
      count: safe.length,
      redacted: true,
      entries: safe,
    },
    null,
    2,
  );
}

function escapeCSVCell(value: string): string {
  const sanitized = /^[=+\-@\t\r]/.test(value) ? `'${value}` : value;
  if (/[",\r\n]/.test(sanitized)) {
    return `"${sanitized.replace(/"/g, '""')}"`;
  }
  return sanitized;
}

const CSV_COLUMNS: ReadonlyArray<string> = [
  "id",
  "timestamp",
  "actor",
  "role",
  "action",
  "target",
  "outcome",
  "reason",
  "client_ip",
  "metadata",
];

export function formatAuditCSV(entries: ReadonlyArray<AuditEntry>): string {
  const lines: string[] = [CSV_COLUMNS.join(",")];
  for (const rawEntry of entries) {
    const entry = redactAuditEntryForExport(rawEntry);
    const cells = [
      entry.id,
      entry.timestamp,
      entry.actor,
      entry.role,
      entry.action,
      entry.target,
      entry.outcome,
      entry.reason ?? "",
      entry.client_ip ?? "",
      entry.metadata ? JSON.stringify(entry.metadata) : "",
    ];
    lines.push(cells.map(escapeCSVCell).join(","));
  }
  return lines.join("\n");
}
