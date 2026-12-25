import { hasRole } from "../../api/client.ts";
import type { AdminAttachmentStatsResponse, AdminRole } from "../../api/types.ts";

export const ATTACHMENT_ID_PATTERN = /^att_[0-9a-f]{32}$/;

export function isValidAttachmentId(raw: string): boolean {
  return ATTACHMENT_ID_PATTERN.test(raw.trim());
}

export function canDeleteAttachments(role: AdminRole): boolean {
  return hasRole(role, "moderator");
}

export function formatByteSize(bytes: number): string {
  if (!Number.isFinite(bytes) || bytes <= 0) {
    return "0 B";
  }
  const units = ["B", "KiB", "MiB", "GiB", "TiB"];
  let value = bytes;
  let idx = 0;
  while (value >= 1024 && idx < units.length - 1) {
    value /= 1024;
    idx += 1;
  }
  if (idx === 0) {
    return `${Math.round(value)} B`;
  }
  return `${value.toFixed(value >= 10 ? 1 : 2)} ${units[idx]}`;
}

export function computeQuotaPercent(used: number, max: number): number | null {
  if (!Number.isFinite(max) || max <= 0) {
    return null;
  }
  if (!Number.isFinite(used) || used <= 0) {
    return 0;
  }
  return Math.min(100, Math.round((used / max) * 1000) / 10);
}

export interface MimeBreakdownRow {
  mimeType: string;
  count: number;
  bytes: number;
}

export function buildMimeBreakdown(stats: AdminAttachmentStatsResponse): MimeBreakdownRow[] {
  const keys = new Set<string>([
    ...Object.keys(stats.by_mime_type ?? {}),
    ...Object.keys(stats.bytes_by_mime_type ?? {}),
  ]);
  return Array.from(keys)
    .map((mimeType) => ({
      mimeType,
      count: stats.by_mime_type?.[mimeType] ?? 0,
      bytes: stats.bytes_by_mime_type?.[mimeType] ?? 0,
    }))
    .sort((a, b) => b.bytes - a.bytes || a.mimeType.localeCompare(b.mimeType));
}

export interface ScopeBreakdownRow {
  scope: string;
  count: number;
}

const CANONICAL_SCOPES = ["channel", "tree", "direct", "unbound"] as const;

export function buildScopeBreakdown(stats: AdminAttachmentStatsResponse): ScopeBreakdownRow[] {
  const byScope = stats.by_scope ?? {};
  const rows: ScopeBreakdownRow[] = CANONICAL_SCOPES.map((scope) => ({
    scope,
    count: byScope[scope] ?? 0,
  }));
  const extraKeys = Object.keys(byScope)
    .filter((k) => !(CANONICAL_SCOPES as readonly string[]).includes(k))
    .sort();
  for (const key of extraKeys) {
    rows.push({ scope: key, count: byScope[key] ?? 0 });
  }
  return rows;
}
