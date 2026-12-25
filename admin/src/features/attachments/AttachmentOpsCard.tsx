import { useCallback, useEffect, useState } from "preact/hooks";
import { OpsAPIError } from "../../api/client.ts";
import type { OpsAPIClient } from "../../api/client.ts";
import type { AdminAttachmentStatsResponse, AdminRole } from "../../api/types.ts";
import type { Locale } from "../../i18n/messages.ts";
import { t } from "../../i18n/messages.ts";
import {
  buildMimeBreakdown,
  buildScopeBreakdown,
  canDeleteAttachments,
  computeQuotaPercent,
  formatByteSize,
  isValidAttachmentId,
} from "./attachmentModel.ts";

interface AttachmentOpsCardProps {
  client: OpsAPIClient;
  role: AdminRole;
  locale: Locale;
}

function scopeLabel(locale: Locale, scope: string): string {
  switch (scope) {
    case "channel":
      return t(locale, "attachments.scope.channel");
    case "tree":
      return t(locale, "attachments.scope.tree");
    case "direct":
      return t(locale, "attachments.scope.direct");
    case "unbound":
      return t(locale, "attachments.scope.unbound");
    default:
      return scope;
  }
}

export function AttachmentOpsCard({ client, role, locale }: AttachmentOpsCardProps) {
  const [stats, setStats] = useState<AdminAttachmentStatsResponse | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);

  const [attachmentId, setAttachmentId] = useState("");
  const [reason, setReason] = useState("");
  const [confirmed, setConfirmed] = useState(false);
  const [submitting, setSubmitting] = useState(false);
  const [takedownError, setTakedownError] = useState<string | null>(null);
  const [takedownSuccess, setTakedownSuccess] = useState<string | null>(null);

  const canDelete = canDeleteAttachments(role);

  const loadStats = useCallback(async () => {
    setLoading(true);
    setError(null);
    try {
      const next = await client.getAttachmentStats();
      setStats(next);
    } catch (err) {
      if (err instanceof OpsAPIError) {
        setError(`${err.status}: ${err.message}`);
      } else {
        setError(t(locale, "app.offlineBanner"));
      }
    } finally {
      setLoading(false);
    }
  }, [client, locale]);

  useEffect(() => {
    void loadStats();
  }, [loadStats]);

  const handleTakedownSubmit = async (ev: Event) => {
    ev.preventDefault();
    setTakedownError(null);
    setTakedownSuccess(null);

    const trimmedId = attachmentId.trim();
    if (!isValidAttachmentId(trimmedId)) {
      setTakedownError(t(locale, "attachments.takedown.invalidId"));
      return;
    }
    if (!confirmed) {
      setTakedownError(t(locale, "attachments.takedown.confirmRequired"));
      return;
    }

    setSubmitting(true);
    try {
      const res = await client.deleteAttachment(trimmedId, reason.trim() || undefined);
      setTakedownSuccess(t(locale, "attachments.takedown.success", { id: res.id }));
      setAttachmentId("");
      setReason("");
      setConfirmed(false);
      await loadStats();
    } catch (err) {
      if (err instanceof OpsAPIError) {
        setTakedownError(`${err.status} (${err.code}): ${err.message}`);
      } else {
        setTakedownError(t(locale, "app.offlineBanner"));
      }
    } finally {
      setSubmitting(false);
    }
  };

  const quotaPct = stats ? computeQuotaPercent(stats.total_bytes, stats.max_total_bytes) : null;
  const mimeRows = stats ? buildMimeBreakdown(stats) : [];
  const scopeRows = stats ? buildScopeBreakdown(stats) : [];

  return (
    <section class="card">
      <div class="section-header">
        <div>
          <h2 class="section-title">{t(locale, "attachments.title")}</h2>
          <p class="muted-note">{t(locale, "attachments.subtitle")}</p>
        </div>
        <button
          type="button"
          class="btn btn-compact"
          disabled={loading}
          onClick={() => void loadStats()}
        >
          {t(locale, "attachments.refresh")}
        </button>
      </div>

      {error ? (
        <div class="callout callout-danger" role="alert">
          <span>{error}</span>
        </div>
      ) : null}

      {loading && !stats ? (
        <p class="muted-note">{t(locale, "attachments.loading")}</p>
      ) : stats ? (
        <div class="ops-stack">
          <div class="kpi-grid">
            <div class="kpi-card">
              <span class="kpi-label">{t(locale, "attachments.backend")}</span>
              <span class="kpi-value mono">{stats.backend}</span>
            </div>
            <div class="kpi-card">
              <span class="kpi-label">{t(locale, "attachments.totalCount")}</span>
              <span class="kpi-value">{stats.total_count}</span>
              <span class="muted-note">
                {t(locale, "attachments.referencedCount")}: {stats.referenced_count} ·{" "}
                {t(locale, "attachments.orphanCount")}: {stats.orphan_count}
              </span>
            </div>
            <div class="kpi-card">
              <span class="kpi-label">{t(locale, "attachments.totalBytes")}</span>
              <span class="kpi-value">{formatByteSize(stats.total_bytes)}</span>
              <span class="muted-note">
                {t(locale, "attachments.originalBytes")}: {formatByteSize(stats.original_bytes)} ·{" "}
                {t(locale, "attachments.thumbBytes")}: {formatByteSize(stats.thumb_bytes)}
              </span>
            </div>
            <div class="kpi-card">
              <span class="kpi-label">{t(locale, "attachments.quotaUploader")}</span>
              <span class="kpi-value">
                {stats.max_uploader_bytes > 0
                  ? formatByteSize(stats.max_uploader_bytes)
                  : t(locale, "attachments.quotaUnlimited")}
              </span>
            </div>
          </div>

          {quotaPct !== null ? (
            <div>
              <div class="section-header">
                <span class="kpi-label">{t(locale, "attachments.quotaTotal")}</span>
                <span class="mono">
                  {formatByteSize(stats.total_bytes)} / {formatByteSize(stats.max_total_bytes)} ({quotaPct}%)
                </span>
              </div>
              <progress
                max={100}
                value={quotaPct}
                style={{ width: "100%", height: "0.75rem" }}
              />
            </div>
          ) : null}

          <div class="ops-stack">
            <div>
              <h3 class="section-title">{t(locale, "attachments.byMime")}</h3>
              {mimeRows.length === 0 ? (
                <p class="muted-note">{t(locale, "attachments.emptyBreakdown")}</p>
              ) : (
                <table class="data-table">
                  <thead>
                    <tr>
                      <th>{t(locale, "attachments.colMime")}</th>
                      <th>{t(locale, "attachments.colCount")}</th>
                      <th>{t(locale, "attachments.colBytes")}</th>
                    </tr>
                  </thead>
                  <tbody>
                    {mimeRows.map((row) => (
                      <tr key={row.mimeType}>
                        <td class="mono">{row.mimeType}</td>
                        <td>{row.count}</td>
                        <td class="mono">{formatByteSize(row.bytes)}</td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              )}
            </div>

            <div>
              <h3 class="section-title">{t(locale, "attachments.byScope")}</h3>
              <table class="data-table">
                <thead>
                  <tr>
                    <th>{t(locale, "attachments.colScope")}</th>
                    <th>{t(locale, "attachments.colCount")}</th>
                  </tr>
                </thead>
                <tbody>
                  {scopeRows.map((row) => (
                    <tr key={row.scope}>
                      <td>{scopeLabel(locale, row.scope)}</td>
                      <td>{row.count}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          </div>
        </div>
      ) : null}

      <hr style={{ border: "none", borderTop: "1px solid var(--border)", margin: "1rem 0" }} />

      <div>
        <h3 class="section-title">{t(locale, "attachments.takedown.title")}</h3>
        <p class="muted-note">{t(locale, "attachments.takedown.subtitle")}</p>

        {!canDelete ? (
          <div class="callout callout-info" role="note">
            <span>{t(locale, "attachments.takedown.readOnly")}</span>
          </div>
        ) : (
          <form class="ops-stack" onSubmit={(ev) => void handleTakedownSubmit(ev)}>
            {takedownError ? (
              <div class="callout callout-danger" role="alert">
                <span>{takedownError}</span>
              </div>
            ) : null}
            {takedownSuccess ? (
              <div class="callout callout-info" role="status">
                <span>{takedownSuccess}</span>
              </div>
            ) : null}

            <label class="form-field">
              <span>{t(locale, "attachments.takedown.idLabel")}</span>
              <input
                type="text"
                class="input mono"
                value={attachmentId}
                placeholder={t(locale, "attachments.takedown.idPlaceholder")}
                onInput={(ev) => setAttachmentId((ev.currentTarget as HTMLInputElement).value)}
                disabled={submitting}
                required
              />
            </label>

            <label class="form-field">
              <span>{t(locale, "attachments.takedown.reasonLabel")}</span>
              <input
                type="text"
                class="input"
                value={reason}
                maxLength={256}
                placeholder={t(locale, "attachments.takedown.reasonPlaceholder")}
                onInput={(ev) => setReason((ev.currentTarget as HTMLInputElement).value)}
                disabled={submitting}
              />
            </label>

            <label class="checkbox-row">
              <input
                type="checkbox"
                checked={confirmed}
                onChange={(ev) => setConfirmed((ev.currentTarget as HTMLInputElement).checked)}
                disabled={submitting}
              />
              <span>{t(locale, "attachments.takedown.confirmLabel")}</span>
            </label>

            <div>
              <button
                type="submit"
                class="btn btn-danger"
                disabled={submitting || !confirmed || !attachmentId.trim()}
              >
                {submitting
                  ? t(locale, "attachments.takedown.submitting")
                  : t(locale, "attachments.takedown.submit")}
              </button>
            </div>
          </form>
        )}
      </div>
    </section>
  );
}
