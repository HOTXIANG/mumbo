import { useCallback, useEffect, useState } from "preact/hooks";
import { OpsAPIError } from "../../api/client.ts";
import type { OpsAPIClient } from "../../api/client.ts";
import type { MCPDiagnosticsResponse } from "../../api/types.ts";
import type { Locale } from "../../i18n/messages.ts";
import { t } from "../../i18n/messages.ts";

interface MCPDiagnosticsViewProps {
  client: OpsAPIClient;
  locale: Locale;
}

function formatTs(iso?: string): string {
  if (!iso) return "—";
  const d = new Date(iso);
  return Number.isNaN(d.getTime()) ? iso : d.toISOString().replace("T", " ").slice(0, 19) + "Z";
}

export function MCPDiagnosticsView({ client, locale }: MCPDiagnosticsViewProps) {
  const [diag, setDiag] = useState<MCPDiagnosticsResponse | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);

  const load = useCallback(async () => {
    setLoading(true);
    setError(null);
    try {
      setDiag(await client.getMCPDiagnostics());
    } catch (err) {
      setError(err instanceof OpsAPIError ? err.message : t(locale, "app.offlineBanner"));
    } finally {
      setLoading(false);
    }
  }, [client, locale]);

  useEffect(() => {
    void load();
  }, [load]);

  if (loading && !diag) {
    return (
      <div class="card">
        <span class="muted-note">{t(locale, "app.loading")}</span>
      </div>
    );
  }

  if (error && !diag) {
    return (
      <div class="callout callout-danger" role="alert">
        <span>{error}</span>
      </div>
    );
  }

  if (!diag) return null;

  return (
    <div class="ops-stack">
      <div class="callout callout-info" role="note">
        <span>{t(locale, "mcp.readOnlyNote")}</span>
        <button type="button" class="btn btn-compact" onClick={() => void load()} disabled={loading}>
          {t(locale, "app.refresh")}
        </button>
      </div>

      {diag.debug_tools ? (
        <div class="callout callout-warn" role="alert">
          <span>{t(locale, "mcp.debugWarning")}</span>
        </div>
      ) : null}

      {diag.enabled && !diag.auth_required ? (
        <div class="callout callout-danger" role="alert">
          <span>{t(locale, "mcp.authWarning")}</span>
        </div>
      ) : null}

      <section class="kpi-grid">
        <article class="card">
          <div class="card-label">{t(locale, "mcp.kpi.enabled")}</div>
          <div class="kpi-value">
            <span class={diag.enabled ? "badge badge-ok" : "badge badge-neutral"}>
              {diag.enabled ? t(locale, "dashboard.posture.enabled") : t(locale, "dashboard.posture.disabled")}
            </span>
          </div>
          <div class="kpi-sub mono">{diag.endpoint}</div>
        </article>
        <article class="card">
          <div class="card-label">{t(locale, "mcp.kpi.authRequired")}</div>
          <div class="kpi-value">
            <span class={diag.auth_required ? "badge badge-ok" : "badge badge-danger"}>
              {diag.auth_required
                ? t(locale, "dashboard.posture.required")
                : t(locale, "dashboard.posture.missing")}
            </span>
          </div>
          <div class="kpi-sub">{t(locale, "mcp.kpi.noSecret")}</div>
        </article>
        <article class="card">
          <div class="card-label">{t(locale, "mcp.kpi.debugTools")}</div>
          <div class="kpi-value">
            <span class={diag.debug_tools ? "badge badge-warn" : "badge badge-ok"}>
              {diag.debug_tools ? t(locale, "dashboard.posture.on") : t(locale, "dashboard.posture.off")}
            </span>
          </div>
          <div class="kpi-sub">{t(locale, "mcp.kpi.productionOff")}</div>
        </article>
        <article class="card">
          <div class="card-label">{t(locale, "mcp.kpi.calls")}</div>
          <div class="kpi-value tabular">{diag.total_calls.toLocaleString()}</div>
          <div class="kpi-sub">
            {t(locale, "dashboard.kpi.mcpErrorsSub", { errors: diag.total_errors })} ·{" "}
            <span class="mono">{formatTs(diag.last_call_at)}</span>
          </div>
        </article>
      </section>

      <section class="health-grid">
        <article class="card">
          <div class="section-header">
            <h2 class="section-title">{t(locale, "mcp.catalog.tools")}</h2>
            <span class="badge badge-neutral">{diag.registered_tools.length}</span>
          </div>
          <div class="pill-list">
            {diag.registered_tools.map((name) => (
              <span key={name} class="badge badge-info mono">
                {name}
              </span>
            ))}
          </div>
        </article>
        <article class="card">
          <div class="section-header">
            <h2 class="section-title">{t(locale, "mcp.catalog.resources")}</h2>
            <span class="badge badge-neutral">{diag.registered_resources.length}</span>
          </div>
          <div class="pill-list">
            {diag.registered_resources.map((name) => (
              <span key={name} class="badge badge-neutral mono">
                {name}
              </span>
            ))}
          </div>
        </article>
        <article class="card">
          <div class="section-header">
            <h2 class="section-title">{t(locale, "mcp.catalog.prompts")}</h2>
            <span class="badge badge-neutral">{diag.registered_prompts.length}</span>
          </div>
          <div class="pill-list">
            {diag.registered_prompts.map((name) => (
              <span key={name} class="badge badge-neutral mono">
                {name}
              </span>
            ))}
          </div>
        </article>
      </section>

      <section class="card">
        <div class="section-header">
          <h2 class="section-title">{t(locale, "mcp.stats.title")}</h2>
        </div>
        <div class="table-wrap">
          <table class="data-table">
            <thead>
              <tr>
                <th>{t(locale, "mcp.col.tool")}</th>
                <th>{t(locale, "mcp.col.calls")}</th>
                <th>{t(locale, "mcp.col.errors")}</th>
                <th>{t(locale, "mcp.col.errorRate")}</th>
                <th>{t(locale, "mcp.col.lastCall")}</th>
              </tr>
            </thead>
            <tbody>
              {diag.tool_stats.length === 0 ? (
                <tr>
                  <td colSpan={5} class="empty-cell">
                    {t(locale, "mcp.stats.empty")}
                  </td>
                </tr>
              ) : (
                diag.tool_stats.map((row) => {
                  const rate = row.calls > 0 ? ((row.errors / row.calls) * 100).toFixed(1) : "0.0";
                  return (
                    <tr key={row.name}>
                      <td class="mono">{row.name}</td>
                      <td class="mono tabular">{row.calls.toLocaleString()}</td>
                      <td
                        class="mono tabular"
                        style={{ color: row.errors > 0 ? "var(--danger)" : "inherit" }}
                      >
                        {row.errors.toLocaleString()}
                      </td>
                      <td class="mono tabular">{rate}%</td>
                      <td class="mono">{formatTs(row.last_call_at)}</td>
                    </tr>
                  );
                })
              )}
            </tbody>
          </table>
        </div>
      </section>
    </div>
  );
}
