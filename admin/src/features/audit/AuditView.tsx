import { Fragment } from "preact";
import { useCallback, useEffect, useState } from "preact/hooks";
import { OpsAPIError } from "../../api/client.ts";
import type { OpsAPIClient } from "../../api/client.ts";
import type { AuditEntry } from "../../api/types.ts";
import type { Locale } from "../../i18n/messages.ts";
import { t } from "../../i18n/messages.ts";
import { formatAuditCSV, formatAuditJSON } from "./export.ts";

interface AuditViewProps {
  client: OpsAPIClient;
  locale: Locale;
}

function downloadText(filename: string, content: string, mimeType: string): void {
  const blob = new Blob([content], { type: mimeType });
  const url = URL.createObjectURL(blob);
  const anchor = document.createElement("a");
  anchor.href = url;
  anchor.download = filename;
  anchor.click();
  setTimeout(() => URL.revokeObjectURL(url), 1000);
}

function toOptionalRFC3339(localValue: string): string | undefined {
  const trimmed = localValue.trim();
  if (!trimmed) return undefined;
  const parsed = new Date(trimmed);
  if (Number.isNaN(parsed.getTime())) return undefined;
  return parsed.toISOString();
}

export function AuditView({ client, locale }: AuditViewProps) {
  const [entries, setEntries] = useState<AuditEntry[]>([]);
  const [nextCursor, setNextCursor] = useState<string | undefined>(undefined);
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [expandedId, setExpandedId] = useState<string | null>(null);

  const [actor, setActor] = useState("");
  const [action, setAction] = useState("");
  const [target, setTarget] = useState("");
  const [sinceLocal, setSinceLocal] = useState("");
  const [untilLocal, setUntilLocal] = useState("");
  const [limit, setLimit] = useState(20);

  const fetchPage = useCallback(
    async (cursor?: string, append = false) => {
      setLoading(true);
      setError(null);
      try {
        const page = await client.listAudit({
          actor: actor.trim() || undefined,
          action: action.trim() || undefined,
          target: target.trim() || undefined,
          since: toOptionalRFC3339(sinceLocal),
          until: toOptionalRFC3339(untilLocal),
          cursor,
          limit,
        });
        setEntries((prev) => (append ? [...prev, ...page.entries] : page.entries));
        setNextCursor(page.next_cursor);
      } catch (err) {
        if (err instanceof OpsAPIError) {
          setError(`[${err.code}] ${err.message}`);
        } else {
          setError(t(locale, "app.offlineBanner"));
        }
      } finally {
        setLoading(false);
      }
    },
    [client, actor, action, target, sinceLocal, untilLocal, limit, locale],
  );

  useEffect(() => {
    void fetchPage(undefined, false);
  }, [client]);

  const handleApply = (event: Event) => {
    event.preventDefault();
    void fetchPage(undefined, false);
  };

  const handleReset = () => {
    setActor("");
    setAction("");
    setTarget("");
    setSinceLocal("");
    setUntilLocal("");
    setLimit(20);
    setExpandedId(null);
    void (async () => {
      setLoading(true);
      setError(null);
      try {
        const page = await client.listAudit({ limit: 20 });
        setEntries(page.entries);
        setNextCursor(page.next_cursor);
      } catch (err) {
        setError(err instanceof OpsAPIError ? err.message : t(locale, "app.offlineBanner"));
      } finally {
        setLoading(false);
      }
    })();
  };

  return (
    <div class="ops-stack">
      <section class="card">
        <div class="section-header">
          <div>
            <h2 class="section-title">{t(locale, "audit.title")}</h2>
            <p class="muted-note">{t(locale, "audit.subtitle")}</p>
          </div>
          <div class="inline-actions">
            <button
              type="button"
              class="btn btn-compact"
              disabled={entries.length === 0}
              onClick={() =>
                downloadText(
                  "mumbo-audit-redacted.csv",
                  formatAuditCSV(entries),
                  "text/csv;charset=utf-8",
                )
              }
            >
              {t(locale, "audit.exportCsv")}
            </button>
            <button
              type="button"
              class="btn btn-compact"
              disabled={entries.length === 0}
              onClick={() =>
                downloadText(
                  "mumbo-audit-redacted.json",
                  formatAuditJSON(entries),
                  "application/json;charset=utf-8",
                )
              }
            >
              {t(locale, "audit.exportJson")}
            </button>
          </div>
        </div>

        {error ? (
          <div class="callout callout-danger" role="alert">
            <span>{error}</span>
            <button type="button" class="btn btn-compact" onClick={() => setError(null)}>
              {t(locale, "app.dismiss")}
            </button>
          </div>
        ) : null}

        <form class="ops-form" onSubmit={handleApply}>
          <div class="form-grid">
            <label class="field">
              <span class="field-label">{t(locale, "audit.filter.actor")}</span>
              <input
                class="input"
                type="text"
                value={actor}
                onInput={(e) => setActor((e.currentTarget as HTMLInputElement).value)}
              />
            </label>
            <label class="field">
              <span class="field-label">{t(locale, "audit.filter.action")}</span>
              <input
                class="input mono"
                type="text"
                placeholder="ban.create"
                value={action}
                onInput={(e) => setAction((e.currentTarget as HTMLInputElement).value)}
              />
            </label>
            <label class="field">
              <span class="field-label">{t(locale, "audit.filter.target")}</span>
              <input
                class="input mono"
                type="text"
                value={target}
                onInput={(e) => setTarget((e.currentTarget as HTMLInputElement).value)}
              />
            </label>
            <label class="field">
              <span class="field-label">{t(locale, "audit.filter.since")}</span>
              <input
                class="input"
                type="datetime-local"
                value={sinceLocal}
                onInput={(e) => setSinceLocal((e.currentTarget as HTMLInputElement).value)}
              />
            </label>
            <label class="field">
              <span class="field-label">{t(locale, "audit.filter.until")}</span>
              <input
                class="input"
                type="datetime-local"
                value={untilLocal}
                onInput={(e) => setUntilLocal((e.currentTarget as HTMLInputElement).value)}
              />
            </label>
            <label class="field">
              <span class="field-label">{t(locale, "audit.filter.limit")}</span>
              <select
                class="select"
                value={String(limit)}
                onChange={(e) =>
                  setLimit(Number.parseInt((e.currentTarget as HTMLSelectElement).value, 10))
                }
              >
                <option value="5">5</option>
                <option value="20">20</option>
                <option value="50">50</option>
                <option value="100">100</option>
              </select>
            </label>
          </div>
          <div class="inline-actions">
            <button type="submit" class="btn btn-primary btn-auto" disabled={loading}>
              {t(locale, "audit.action.apply")}
            </button>
            <button type="button" class="btn btn-compact" onClick={handleReset} disabled={loading}>
              {t(locale, "audit.action.reset")}
            </button>
          </div>
        </form>

        <div class="table-wrap">
          <table class="data-table">
            <thead>
              <tr>
                <th>{t(locale, "audit.col.time")}</th>
                <th>{t(locale, "audit.col.actor")}</th>
                <th>{t(locale, "audit.col.action")}</th>
                <th>{t(locale, "audit.col.target")}</th>
                <th>{t(locale, "audit.col.outcome")}</th>
                <th>{t(locale, "audit.col.ip")}</th>
                <th>{t(locale, "audit.col.reason")}</th>
              </tr>
            </thead>
            <tbody>
              {entries.length === 0 ? (
                <tr>
                  <td colSpan={7} class="empty-cell">
                    {loading ? t(locale, "app.loading") : t(locale, "audit.empty")}
                  </td>
                </tr>
              ) : (
                entries.map((entry) => {
                  const isOpen = expandedId === entry.id;
                  return (
                    <Fragment key={entry.id}>
                      <tr
                        class="clickable-row"
                        onClick={() => setExpandedId(isOpen ? null : entry.id)}
                      >
                        <td class="mono">{entry.timestamp.replace("T", " ").slice(0, 19)}Z</td>
                        <td>
                          <span class="inline-actions">
                            <span class="mono">{entry.actor}</span>
                            <span class="badge badge-neutral">{entry.role}</span>
                          </span>
                        </td>
                        <td class="mono">{entry.action}</td>
                        <td class="mono">{entry.target}</td>
                        <td>
                          <span
                            class={entry.outcome === "ok" ? "badge badge-ok" : "badge badge-danger"}
                          >
                            {entry.outcome}
                          </span>
                        </td>
                        <td class="mono">{entry.client_ip ?? "—"}</td>
                        <td>{entry.reason ?? "—"}</td>
                      </tr>
                      {isOpen && entry.metadata ? (
                        <tr>
                          <td colSpan={7} class="metadata-cell">
                            <pre class="json-pre mono">
                              {JSON.stringify(entry.metadata, null, 2)}
                            </pre>
                          </td>
                        </tr>
                      ) : null}
                    </Fragment>
                  );
                })
              )}
            </tbody>
          </table>
        </div>

        <div class="pagination-bar">
          <span class="muted-note">
            {t(locale, "audit.loadedCount", { count: entries.length })}
          </span>
          {nextCursor ? (
            <button
              type="button"
              class="btn btn-compact"
              disabled={loading}
              onClick={() => void fetchPage(nextCursor, true)}
            >
              {loading ? t(locale, "app.refreshing") : t(locale, "audit.loadMore")}
            </button>
          ) : (
            <span class="muted-note">{t(locale, "audit.endOfLog")}</span>
          )}
        </div>
      </section>
    </div>
  );
}
