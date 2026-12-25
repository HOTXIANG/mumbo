import type {
  AdminConfigResponse,
  AdminOverviewResponse,
  WebhookDiagnosticsResponse,
} from "../../api/types.ts";
import type { MessageKey } from "../../i18n/messages.ts";

export type WarningSeverity = "critical" | "warning" | "info";

export interface SecurityWarning {
  id: string;
  severity: WarningSeverity;
  titleKey: MessageKey;
  detailKey: MessageKey;
  params?: Record<string, string | number>;
}

export const STALE_WEBHOOK_THRESHOLD_MS = 15 * 60 * 1000;

const SEVERITY_ORDER: Record<WarningSeverity, number> = {
  critical: 0,
  warning: 1,
  info: 2,
};

export interface WarningDerivationInput {
  overview: AdminOverviewResponse;
  config: AdminConfigResponse;
  webhooks?: WebhookDiagnosticsResponse | null;
  nowMs?: number;
}

export function deriveSecurityWarnings(input: WarningDerivationInput): SecurityWarning[] {
  const { overview, config, webhooks = null } = input;
  const nowMs = input.nowMs ?? Date.parse(overview.health.checked_at);
  const warnings: SecurityWarning[] = [];

  const livekit = overview.health.components.livekit;
  if (livekit && !livekit.ready) {
    warnings.push({
      id: "livekit_not_ready",
      severity: "critical",
      titleKey: "dashboard.warning.livekit_not_ready.title",
      detailKey: "dashboard.warning.livekit_not_ready.detail",
      params: { ms: livekit.latency_ms },
    });
  }

  const persistence = overview.health.components.persistence;
  if (persistence && !persistence.ready) {
    warnings.push({
      id: "persistence_not_ready",
      severity: "critical",
      titleKey: "dashboard.warning.persistence_not_ready.title",
      detailKey: "dashboard.warning.persistence_not_ready.detail",
    });
  }

  const redis = overview.health.components.redis;
  if (redis && redis.status === "degraded") {
    warnings.push({
      id: "redis_degraded",
      severity: "warning",
      titleKey: "dashboard.warning.redis_degraded.title",
      detailKey: "dashboard.warning.redis_degraded.detail",
      params: { ms: redis.latency_ms },
    });
  }

  if (config.mcp_allow_debug_tools.value || overview.mcp.debug_tools) {
    warnings.push({
      id: "mcp_debug_tools_enabled",
      severity: "warning",
      titleKey: "dashboard.warning.mcp_debug_tools_enabled.title",
      detailKey: "dashboard.warning.mcp_debug_tools_enabled.detail",
    });
  }

  if (config.mcp_allow_admin_tools?.value) {
    warnings.push({
      id: "mcp_admin_tools_enabled",
      severity: "warning",
      titleKey: "dashboard.warning.mcp_admin_tools_enabled.title",
      detailKey: "dashboard.warning.mcp_admin_tools_enabled.detail",
    });
  }

  if (config.auth_mode?.value === "passphrase" && !config.instance_passphrase_hash?.configured) {
    warnings.push({
      id: "passphrase_hash_missing",
      severity: "critical",
      titleKey: "dashboard.warning.passphrase_hash_missing.title",
      detailKey: "dashboard.warning.passphrase_hash_missing.detail",
    });
  }

  const maskedKey = config.livekit_api_key.masked ?? "";
  if (maskedKey.toLowerCase().startsWith("dev")) {
    warnings.push({
      id: "dev_livekit_key",
      severity: "warning",
      titleKey: "dashboard.warning.dev_livekit_key.title",
      detailKey: "dashboard.warning.dev_livekit_key.detail",
      params: { masked: maskedKey },
    });
  }

  if (config.mcp_enabled.value && !config.mcp_auth_token.configured) {
    warnings.push({
      id: "mcp_auth_disabled",
      severity: "warning",
      titleKey: "dashboard.warning.mcp_auth_disabled.title",
      detailKey: "dashboard.warning.mcp_auth_disabled.detail",
    });
  }

  if (!config.admin_cookie_secure.value) {
    warnings.push({
      id: "insecure_admin_cookie",
      severity: "info",
      titleKey: "dashboard.warning.insecure_admin_cookie.title",
      detailKey: "dashboard.warning.insecure_admin_cookie.detail",
    });
  }

  if (webhooks) {
    if (webhooks.last_verified_at && Number.isFinite(nowMs)) {
      const lastVerifiedMs = Date.parse(webhooks.last_verified_at);
      if (Number.isFinite(lastVerifiedMs) && nowMs - lastVerifiedMs > STALE_WEBHOOK_THRESHOLD_MS) {
        const minutes = Math.max(1, Math.floor((nowMs - lastVerifiedMs) / 60_000));
        warnings.push({
          id: "webhook_stale",
          severity: "warning",
          titleKey: "dashboard.warning.webhook_stale.title",
          detailKey: "dashboard.warning.webhook_stale.detail",
          params: { minutes },
        });
      }
    }

    if (webhooks.rejected_signature > 0 || webhooks.rejected_body > 0) {
      warnings.push({
        id: "webhook_rejections",
        severity: "warning",
        titleKey: "dashboard.warning.webhook_rejections.title",
        detailKey: "dashboard.warning.webhook_rejections.detail",
        params: {
          sig: webhooks.rejected_signature,
          body: webhooks.rejected_body,
        },
      });
    }
  }

  return warnings.sort(
    (a, b) => SEVERITY_ORDER[a.severity] - SEVERITY_ORDER[b.severity] || a.id.localeCompare(b.id),
  );
}
