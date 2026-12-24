import type { AdminOverviewResponse, AdminConfigResponse, WebhookDiagnosticsResponse, DashboardSparklines, HealthStatus } from "../../api/types.ts";
import { t } from "../../i18n/messages.ts";
import type { Locale } from "../../i18n/messages.ts";
import { Sparkline } from "./Sparkline.tsx";
import { deriveSecurityWarnings } from "./warnings.ts";

interface DashboardViewProps {
  locale: Locale;
  overview: AdminOverviewResponse;
  config: AdminConfigResponse;
  webhooks: WebhookDiagnosticsResponse | null;
  sparklines: DashboardSparklines;
  referenceNowMs?: number;
}

function statusBadgeClass(status: HealthStatus): string {
  switch (status) {
    case "ok":
      return "badge badge-ok";
    case "degraded":
      return "badge badge-warn";
    case "not_ready":
      return "badge badge-danger";
    case "not_configured":
      return "badge badge-neutral";
  }
}

function formatUptime(seconds: number): string {
  const s = Math.max(0, Math.floor(seconds));
  const days = Math.floor(s / 86400);
  const hours = Math.floor((s % 86400) / 3600);
  const mins = Math.floor((s % 3600) / 60);
  if (days > 0) return `${days}d ${hours}h`;
  if (hours > 0) return `${hours}h ${mins}m`;
  return `${mins}m`;
}

function formatBytesMB(bytes: number): string {
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
}

export function DashboardView({
  locale,
  overview,
  config,
  webhooks,
  sparklines,
  referenceNowMs,
}: DashboardViewProps) {
  const warnings = deriveSecurityWarnings({
    overview,
    config,
    webhooks,
    nowMs: referenceNowMs,
  });

  const livekit = overview.health.components.livekit ?? {
    status: "not_configured" as HealthStatus,
    ready: true,
    latency_ms: 0,
  };
  const persistence = overview.health.components.persistence ?? {
    status: "not_configured" as HealthStatus,
    ready: true,
    latency_ms: 0,
  };
  const redis = overview.health.components.redis ?? {
    status: "not_configured" as HealthStatus,
    ready: true,
    latency_ms: 0,
  };

  return (
    <>
      {warnings.length > 0 ? (
        <section aria-label={t(locale, "dashboard.warnings.title")}>
          <div class="section-header">
            <h2 class="section-title">{t(locale, "dashboard.warnings.title")}</h2>
            <span class="badge badge-warn">
              {t(locale, "dashboard.warnings.count", { count: warnings.length })}
            </span>
          </div>
          <div class="warning-stack">
            {warnings.map((w) => (
              <div key={w.id} class={`warning-banner warning-${w.severity}`} role="alert">
                <div>
                  <div class="warning-title">{t(locale, w.titleKey)}</div>
                  <div class="warning-detail">{t(locale, w.detailKey, w.params)}</div>
                </div>
                <span class="badge badge-neutral">{w.severity}</span>
              </div>
            ))}
          </div>
        </section>
      ) : null}

      <section aria-label={t(locale, "dashboard.health.title")}>
        <div class="section-header">
          <h2 class="section-title">{t(locale, "dashboard.health.title")}</h2>
          <span class="mono" style={{ fontSize: "12px", color: "var(--text-subtle)" }}>
            {t(locale, "app.lastChecked", { time: overview.health.checked_at })}
          </span>
        </div>
        <div class="health-grid">
          <article class="card">
            <div class="card-top">
              <span class="card-label">{t(locale, "dashboard.health.server")}</span>
              <span class={statusBadgeClass(overview.health.status)}>
                <span class="dot" />
                {t(locale, `status.${overview.health.status}`)}
              </span>
            </div>
            <div class="health-value mono">v{overview.server.version}</div>
            <div class="health-meta tabular">
              {t(locale, "dashboard.health.uptime", {
                uptime: formatUptime(overview.uptime_seconds),
              })}
            </div>
          </article>

          <article class="card">
            <div class="card-top">
              <span class="card-label">{t(locale, "dashboard.health.livekit")}</span>
              <span class={statusBadgeClass(livekit.status)}>
                <span class="dot" />
                {t(locale, `status.${livekit.status}`)}
              </span>
            </div>
            <div class="health-value tabular">
              {t(locale, "dashboard.health.latency", { ms: livekit.latency_ms })}
            </div>
            <div class="health-meta">
              {livekit.ready
                ? t(locale, "dashboard.health.ready")
                : t(locale, "dashboard.health.notReady")}
            </div>
          </article>

          <article class="card">
            <div class="card-top">
              <span class="card-label">{t(locale, "dashboard.health.persistence")}</span>
              <span class={statusBadgeClass(persistence.status)}>
                <span class="dot" />
                {t(locale, `status.${persistence.status}`)}
              </span>
            </div>
            <div class="health-value tabular">
              {t(locale, "dashboard.health.latency", { ms: persistence.latency_ms })}
            </div>
            <div class="health-meta">
              {persistence.ready
                ? t(locale, "dashboard.health.ready")
                : t(locale, "dashboard.health.notReady")}
            </div>
          </article>

          <article class="card">
            <div class="card-top">
              <span class="card-label">{t(locale, "dashboard.health.redis")}</span>
              <span class={statusBadgeClass(redis.status)}>
                <span class="dot" />
                {t(locale, `status.${redis.status}`)}
              </span>
            </div>
            <div class="health-value tabular">
              {redis.status === "not_configured"
                ? "—"
                : t(locale, "dashboard.health.latency", { ms: redis.latency_ms })}
            </div>
            <div class="health-meta">
              {redis.status === "not_configured"
                ? t(locale, "dashboard.health.optional")
                : redis.ready
                  ? t(locale, "dashboard.health.ready")
                  : t(locale, "dashboard.health.notReady")}
            </div>
          </article>
        </div>
      </section>

      <section aria-label="KPIs">
        <div class="kpi-grid">
          <article class="card">
            <div class="card-top">
              <span class="card-label">{t(locale, "dashboard.kpi.participants")}</span>
            </div>
            <div class="kpi-value-row">
              <span class="kpi-value tabular">{overview.counts.active_participants}</span>
              <Sparkline
                values={sparklines.participants}
                label={t(locale, "dashboard.kpi.participants")}
                tone={livekit.ready ? "ok" : "danger"}
              />
            </div>
          </article>

          <article class="card">
            <div class="card-top">
              <span class="card-label">{t(locale, "dashboard.kpi.rooms")}</span>
            </div>
            <div class="kpi-value-row">
              <span class="kpi-value tabular">{overview.counts.active_rooms}</span>
              <Sparkline
                values={sparklines.rooms}
                label={t(locale, "dashboard.kpi.rooms")}
                tone="accent"
              />
            </div>
            <div class="kpi-sub tabular">
              {t(locale, "dashboard.kpi.channels")}: {overview.counts.channels}
            </div>
          </article>

          <article class="card">
            <div class="card-top">
              <span class="card-label">{t(locale, "dashboard.kpi.events")}</span>
            </div>
            <div class="kpi-value-row">
              <span class="kpi-value tabular">{overview.counts.events_recorded}</span>
              <Sparkline
                values={sparklines.events}
                label={t(locale, "dashboard.kpi.events")}
                tone="accent"
              />
            </div>
            <div class="kpi-sub tabular">
              {t(locale, "dashboard.kpi.eventsSub", { buffered: overview.counts.events_buffered })}
            </div>
          </article>

          <article class="card">
            <div class="card-top">
              <span class="card-label">{t(locale, "dashboard.kpi.mcpCalls")}</span>
            </div>
            <div class="kpi-value-row">
              <span class="kpi-value tabular">{overview.mcp.tool_calls}</span>
              <Sparkline
                values={sparklines.mcpCalls}
                label={t(locale, "dashboard.kpi.mcpCalls")}
                tone={overview.mcp.tool_errors > 5 ? "warn" : "ok"}
              />
            </div>
            <div class="kpi-sub tabular">
              {t(locale, "dashboard.kpi.mcpErrorsSub", { errors: overview.mcp.tool_errors })}
            </div>
          </article>

          <article class="card">
            <div class="card-top">
              <span class="card-label">{t(locale, "dashboard.kpi.runtime")}</span>
            </div>
            <div class="kpi-value-row">
              <span class="kpi-value tabular">{overview.runtime.goroutines}</span>
              <Sparkline
                values={sparklines.goroutines}
                label={t(locale, "dashboard.kpi.runtime")}
                tone={overview.runtime.goroutines > 75 ? "warn" : "accent"}
              />
            </div>
            <div class="kpi-sub tabular">
              {t(locale, "dashboard.kpi.memorySub", {
                alloc: formatBytesMB(overview.runtime.mem_alloc_bytes),
                sys: formatBytesMB(overview.runtime.mem_sys_bytes),
              })}
            </div>
          </article>
        </div>
      </section>

      <section class="card" aria-label={t(locale, "dashboard.posture.title")}>
        <div class="section-header">
          <h2 class="section-title">{t(locale, "dashboard.posture.title")}</h2>
        </div>
        <div class="posture-grid">
          <div>
            <div class="posture-item-label">{t(locale, "dashboard.posture.goVersion")}</div>
            <div class="posture-item-value mono">{overview.runtime.go_version}</div>
          </div>
          <div>
            <div class="posture-item-label">{t(locale, "dashboard.posture.gcCount")}</div>
            <div class="posture-item-value tabular">{overview.runtime.gc_count}</div>
          </div>
          <div>
            <div class="posture-item-label">{t(locale, "dashboard.posture.protocol")}</div>
            <div class="posture-item-value mono">v{overview.server.protocol_version}</div>
          </div>
          <div>
            <div class="posture-item-label">{t(locale, "dashboard.posture.mcpEndpoint")}</div>
            <div class="posture-item-value mono">
              {overview.mcp.enabled ? overview.mcp.endpoint || "/mcp" : t(locale, "dashboard.posture.disabled")}
            </div>
          </div>
          <div>
            <div class="posture-item-label">{t(locale, "dashboard.posture.mcpAuth")}</div>
            <div class="posture-item-value">
              <span class={overview.mcp.auth_required ? "badge badge-ok" : "badge badge-warn"}>
                {overview.mcp.auth_required
                  ? t(locale, "dashboard.posture.required")
                  : t(locale, "dashboard.posture.missing")}
              </span>
            </div>
          </div>
          <div>
            <div class="posture-item-label">{t(locale, "dashboard.posture.mcpDebug")}</div>
            <div class="posture-item-value">
              <span class={overview.mcp.debug_tools ? "badge badge-warn" : "badge badge-ok"}>
                {overview.mcp.debug_tools
                  ? t(locale, "dashboard.posture.on")
                  : t(locale, "dashboard.posture.off")}
              </span>
            </div>
          </div>
          {webhooks ? (
            <div>
              <div class="posture-item-label">{t(locale, "dashboard.posture.webhooks")}</div>
              <div class="posture-item-value tabular">
                {webhooks.verified} / {webhooks.received}
              </div>
            </div>
          ) : null}
        </div>
      </section>
    </>
  );
}
