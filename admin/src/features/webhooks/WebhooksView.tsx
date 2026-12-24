import type { WebhookDiagnosticsResponse } from "../../api/types.ts";
import type { Locale } from "../../i18n/messages.ts";
import { t } from "../../i18n/messages.ts";

interface WebhooksViewProps {
  diagnostics: WebhookDiagnosticsResponse | null;
  locale: Locale;
}

function formatTs(iso?: string): string {
  if (!iso) return "—";
  const d = new Date(iso);
  return Number.isNaN(d.getTime()) ? iso : d.toISOString().replace("T", " ").slice(0, 19) + "Z";
}

export function WebhooksView({ diagnostics, locale }: WebhooksViewProps) {
  if (!diagnostics) {
    return (
      <div class="card">
        <span class="muted-note">{t(locale, "webhooks.unavailable")}</span>
      </div>
    );
  }

  const eventEntries = Object.entries(diagnostics.events_by_type).sort(
    (a, b) => b[1] - a[1] || a[0].localeCompare(b[0]),
  );
  const maxEventCount = Math.max(1, ...eventEntries.map(([, count]) => count));
  const totalRejected = diagnostics.rejected_signature + diagnostics.rejected_body;

  return (
    <div class="ops-stack">
      <div class="callout callout-info" role="note">
        <span>{t(locale, "webhooks.redactionNote")}</span>
      </div>

      <section class="kpi-grid">
        <article class="card">
          <div class="card-label">{t(locale, "webhooks.kpi.received")}</div>
          <div class="kpi-value tabular">{diagnostics.received.toLocaleString()}</div>
          <div class="kpi-sub mono">{formatTs(diagnostics.last_received_at)}</div>
        </article>
        <article class="card">
          <div class="card-label">{t(locale, "webhooks.kpi.verified")}</div>
          <div class="kpi-value tabular" style={{ color: "var(--ok)" }}>
            {diagnostics.verified.toLocaleString()}
          </div>
          <div class="kpi-sub mono">{formatTs(diagnostics.last_verified_at)}</div>
        </article>
        <article class="card">
          <div class="card-label">{t(locale, "webhooks.kpi.rejectedSig")}</div>
          <div
            class="kpi-value tabular"
            style={{ color: diagnostics.rejected_signature > 0 ? "var(--danger)" : "inherit" }}
          >
            {diagnostics.rejected_signature.toLocaleString()}
          </div>
          <div class="kpi-sub mono">{formatTs(diagnostics.last_rejected_at)}</div>
        </article>
        <article class="card">
          <div class="card-label">{t(locale, "webhooks.kpi.rejectedBody")}</div>
          <div
            class="kpi-value tabular"
            style={{ color: diagnostics.rejected_body > 0 ? "var(--warn)" : "inherit" }}
          >
            {diagnostics.rejected_body.toLocaleString()}
          </div>
          <div class="kpi-sub">
            {t(locale, "webhooks.kpi.totalRejected", { count: totalRejected })}
          </div>
        </article>
      </section>

      <section class="card">
        <div class="section-header">
          <h2 class="section-title">{t(locale, "webhooks.breakdown.title")}</h2>
        </div>
        <div class="table-wrap">
          <table class="data-table">
            <thead>
              <tr>
                <th>{t(locale, "webhooks.col.eventType")}</th>
                <th>{t(locale, "webhooks.col.count")}</th>
                <th>{t(locale, "webhooks.col.share")}</th>
              </tr>
            </thead>
            <tbody>
              {eventEntries.length === 0 ? (
                <tr>
                  <td colSpan={3} class="empty-cell">
                    {t(locale, "webhooks.breakdown.empty")}
                  </td>
                </tr>
              ) : (
                eventEntries.map(([name, count]) => (
                  <tr key={name}>
                    <td class="mono">{name}</td>
                    <td class="mono tabular">{count.toLocaleString()}</td>
                    <td style={{ width: "45%" }}>
                      <div class="bar-track">
                        <div
                          class="bar-fill"
                          style={{ width: `${Math.max(2, Math.round((count / maxEventCount) * 100))}%` }}
                        />
                      </div>
                    </td>
                  </tr>
                ))
              )}
            </tbody>
          </table>
        </div>
      </section>

      <section class="card">
        <div class="section-header">
          <h2 class="section-title">{t(locale, "webhooks.failures.title")}</h2>
          <span class={diagnostics.recent_failures.length > 0 ? "badge badge-warn" : "badge badge-ok"}>
            {diagnostics.recent_failures.length}
          </span>
        </div>
        <div class="table-wrap">
          <table class="data-table">
            <thead>
              <tr>
                <th>{t(locale, "webhooks.col.time")}</th>
                <th>{t(locale, "webhooks.col.reason")}</th>
                <th>{t(locale, "webhooks.col.summary")}</th>
              </tr>
            </thead>
            <tbody>
              {diagnostics.recent_failures.length === 0 ? (
                <tr>
                  <td colSpan={3} class="empty-cell">
                    {t(locale, "webhooks.failures.empty")}
                  </td>
                </tr>
              ) : (
                diagnostics.recent_failures.map((item, idx) => (
                  <tr key={`${item.timestamp}-${idx}`}>
                    <td class="mono">{formatTs(item.timestamp)}</td>
                    <td>
                      <span
                        class={
                          item.reason === "invalid_signature"
                            ? "badge badge-danger"
                            : "badge badge-warn"
                        }
                      >
                        {item.reason}
                      </span>
                    </td>
                    <td>{item.summary}</td>
                  </tr>
                ))
              )}
            </tbody>
          </table>
        </div>
      </section>
    </div>
  );
}
