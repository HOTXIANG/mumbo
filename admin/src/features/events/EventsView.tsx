import { useCallback, useEffect, useMemo, useRef, useState } from "preact/hooks";
import type { OpsAPIClient } from "../../api/client.ts";
import type { DiagnosticEvent, EventStreamStatus, SSELagPayload } from "../../api/types.ts";
import type { Locale } from "../../i18n/messages.ts";
import { t } from "../../i18n/messages.ts";
import type { EventSeverity, EventStreamSubscription } from "./sse.ts";
import {
  DEFAULT_SSE_BUFFER_LIMIT,
  appendBoundedEvents,
  classifyEventSeverity,
  matchesEventTypeFilter,
} from "./sse.ts";

interface EventsViewProps {
  client: OpsAPIClient;
  locale: Locale;
  bufferLimit?: number;
}

const STATUS_BADGE: Record<EventStreamStatus, string> = {
  idle: "badge badge-neutral",
  connecting: "badge badge-info",
  connected: "badge badge-ok",
  reconnecting: "badge badge-warn",
  paused: "badge badge-neutral",
  error: "badge badge-danger",
  stopped: "badge badge-neutral",
};

const SEVERITY_BADGE: Record<EventSeverity, string> = {
  info: "badge badge-info",
  warning: "badge badge-warn",
  error: "badge badge-danger",
};

export function EventsView({
  client,
  locale,
  bufferLimit = DEFAULT_SSE_BUFFER_LIMIT,
}: EventsViewProps) {
  const [events, setEvents] = useState<DiagnosticEvent[]>([]);
  const [droppedTotal, setDroppedTotal] = useState(0);
  const [lastEventId, setLastEventId] = useState<string>("");
  const [status, setStatus] = useState<EventStreamStatus>("idle");
  const [statusDetail, setStatusDetail] = useState<string | null>(null);
  const [lagNotice, setLagNotice] = useState<SSELagPayload | null>(null);
  const [paused, setPaused] = useState(false);
  const [typeFilter, setTypeFilter] = useState("");
  const [severityFilter, setSeverityFilter] = useState<"all" | EventSeverity>("all");
  const [selectedEvent, setSelectedEvent] = useState<DiagnosticEvent | null>(null);
  const [connectGeneration, setConnectGeneration] = useState(0);

  const subRef = useRef<EventStreamSubscription | null>(null);
  const lastIdRef = useRef<string>("");
  const pausedRef = useRef<boolean>(false);
  const pendingRef = useRef<DiagnosticEvent[]>([]);
  const localeRef = useRef<Locale>(locale);

  pausedRef.current = paused;
  localeRef.current = locale;

  const stopStream = useCallback(() => {
    subRef.current?.close();
    subRef.current = null;
  }, []);

  useEffect(() => {
    stopStream();
    const types = typeFilter
      .split(",")
      .map((s) => s.trim())
      .filter(Boolean);

    const sub = client.subscribeEvents({
      types: types.length > 0 ? types : undefined,
      lastEventId: lastIdRef.current || undefined,
      onStatus: (nextStatus, detail) => {
        setStatus(nextStatus);
        if (nextStatus === "reconnecting" && detail?.delayMs) {
          setStatusDetail(
            t(localeRef.current, "events.status.backoff", {
              attempt: detail.attempt ?? 1,
              seconds: (detail.delayMs / 1000).toFixed(1),
            }),
          );
        } else if (detail?.message) {
          setStatusDetail(detail.message);
        } else {
          setStatusDetail(null);
        }
      },
      onLag: (lag) => {
        setLagNotice(lag);
      },
      onEvent: (ev) => {
        const nextId = String(ev.id);
        lastIdRef.current = nextId;
        setLastEventId(nextId);

        if (pausedRef.current) {
          const buffered = appendBoundedEvents(pendingRef.current, [ev], bufferLimit, 0);
          pendingRef.current = buffered.items;
          if (buffered.droppedTotal > 0) {
            setDroppedTotal((prev) => prev + buffered.droppedTotal);
          }
          return;
        }

        setEvents((prev) => {
          const next = appendBoundedEvents(prev, [ev], bufferLimit, 0);
          if (next.droppedTotal > 0) {
            setDroppedTotal((d) => d + next.droppedTotal);
          }
          return next.items;
        });
      },
    });
    subRef.current = sub;

    return () => {
      sub.close();
      if (subRef.current === sub) subRef.current = null;
    };
  }, [client, connectGeneration, bufferLimit]);

  const handleTogglePause = () => {
    setPaused((prev) => {
      const next = !prev;
      if (!next && pendingRef.current.length > 0) {
        const queued = pendingRef.current;
        pendingRef.current = [];
        setEvents((cur) => {
          const merged = appendBoundedEvents(cur, queued, bufferLimit, 0);
          if (merged.droppedTotal > 0) {
            setDroppedTotal((d) => d + merged.droppedTotal);
          }
          return merged.items;
        });
      }
      return next;
    });
  };

  const handleClear = () => {
    pendingRef.current = [];
    setEvents([]);
    setDroppedTotal(0);
    setLagNotice(null);
    setSelectedEvent(null);
  };

  const handleReconnect = () => {
    setConnectGeneration((n) => n + 1);
  };

  const filteredEvents = useMemo(() => {
    return [...events]
      .reverse()
      .filter((ev) => {
        if (!matchesEventTypeFilter(ev.type, typeFilter)) return false;
        if (severityFilter !== "all" && classifyEventSeverity(ev) !== severityFilter) {
          return false;
        }
        return true;
      });
  }, [events, typeFilter, severityFilter]);

  const visibleStatus: EventStreamStatus = paused && status === "connected" ? "paused" : status;

  return (
    <div class="ops-stack">
      <div class="callout callout-info" role="note">
        <span>{t(locale, "events.securityNote")}</span>
        <span class="badge badge-neutral mono">
          {t(locale, "events.buffer", { count: events.length, limit: bufferLimit })}
        </span>
      </div>

      {lagNotice ? (
        <div class="callout callout-warn" role="status">
          <span>
            {lagNotice.reason === "replay_gap"
              ? t(locale, "events.lag.replayGap", { id: lagNotice.after_id ?? 0 })
              : t(locale, "events.lag.slowConsumer", { count: lagNotice.dropped ?? 0 })}
          </span>
          <button type="button" class="btn btn-compact" onClick={() => setLagNotice(null)}>
            {t(locale, "app.dismiss")}
          </button>
        </div>
      ) : null}

      <section class="card">
        <div class="section-header">
          <div class="inline-actions">
            <h2 class="section-title">{t(locale, "events.title")}</h2>
            <span class={STATUS_BADGE[visibleStatus]}>
              <span class="dot" />
              {t(locale, `events.status.${visibleStatus}`)}
            </span>
            {statusDetail ? <span class="muted-note">{statusDetail}</span> : null}
          </div>

          <div class="inline-actions">
            <span class="mono muted-note">
              {t(locale, "events.lastId", { id: lastEventId || "—" })}
            </span>
            {droppedTotal > 0 ? (
              <span class="badge badge-warn">
                {t(locale, "events.dropped", { count: droppedTotal })}
              </span>
            ) : null}
          </div>
        </div>

        <div class="filter-bar">
          <input
            class="input"
            type="text"
            aria-label={t(locale, "events.filter.type")}
            placeholder={t(locale, "events.filter.typePlaceholder")}
            value={typeFilter}
            onInput={(e) => setTypeFilter((e.currentTarget as HTMLInputElement).value)}
          />
          <select
            class="select select-compact"
            aria-label={t(locale, "events.filter.severity")}
            value={severityFilter}
            onChange={(e) =>
              setSeverityFilter((e.currentTarget as HTMLSelectElement).value as "all" | EventSeverity)
            }
          >
            <option value="all">{t(locale, "events.severity.all")}</option>
            <option value="info">{t(locale, "events.severity.info")}</option>
            <option value="warning">{t(locale, "events.severity.warning")}</option>
            <option value="error">{t(locale, "events.severity.error")}</option>
          </select>
          <button type="button" class="btn btn-compact" onClick={handleTogglePause}>
            {paused ? t(locale, "events.action.resume") : t(locale, "events.action.pause")}
          </button>
          <button type="button" class="btn btn-compact" onClick={handleReconnect}>
            {t(locale, "events.action.reconnect")}
          </button>
          <button type="button" class="btn btn-compact" onClick={handleClear}>
            {t(locale, "events.action.clear")}
          </button>
        </div>

        <div class={selectedEvent ? "events-split" : "events-single"}>
          <div class="table-wrap scroll-panel">
            <table class="data-table">
              <thead>
                <tr>
                  <th>{t(locale, "events.col.id")}</th>
                  <th>{t(locale, "events.col.time")}</th>
                  <th>{t(locale, "events.col.type")}</th>
                  <th>{t(locale, "events.col.severity")}</th>
                  <th>{t(locale, "events.col.summary")}</th>
                </tr>
              </thead>
              <tbody>
                {filteredEvents.length === 0 ? (
                  <tr>
                    <td colSpan={5} class="empty-cell">
                      {t(locale, "events.empty")}
                    </td>
                  </tr>
                ) : (
                  filteredEvents.map((ev) => {
                    const sev = classifyEventSeverity(ev);
                    const isSelected = selectedEvent?.id === ev.id;
                    return (
                      <tr
                        key={ev.id}
                        class={isSelected ? "row-selected clickable-row" : "clickable-row"}
                        onClick={() => setSelectedEvent(ev)}
                      >
                        <td class="mono">{ev.id}</td>
                        <td class="mono">{ev.timestamp.replace("T", " ").slice(0, 19)}Z</td>
                        <td class="mono">{ev.type}</td>
                        <td>
                          <span class={SEVERITY_BADGE[sev]}>{t(locale, `events.severity.${sev}`)}</span>
                        </td>
                        <td>{ev.summary}</td>
                      </tr>
                    );
                  })
                )}
              </tbody>
            </table>
          </div>

          {selectedEvent ? (
            <aside class="detail-drawer" aria-label={t(locale, "events.drawer.title")}>
              <div class="section-header">
                <h3 class="section-title">{t(locale, "events.drawer.title")}</h3>
                <button
                  type="button"
                  class="btn btn-compact"
                  onClick={() => setSelectedEvent(null)}
                >
                  {t(locale, "app.dismiss")}
                </button>
              </div>
              <pre class="json-pre mono">{JSON.stringify(selectedEvent, null, 2)}</pre>
            </aside>
          ) : null}
        </div>
      </section>
    </div>
  );
}
