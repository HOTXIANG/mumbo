import { useEffect, useState } from "preact/hooks";
import { OpsAPIError } from "../../api/client.ts";
import type { OpsAPIClient } from "../../api/client.ts";
import type { ParticipantStatsSnapshot } from "../../api/types.ts";
import type { Locale } from "../../i18n/messages.ts";
import { t } from "../../i18n/messages.ts";

interface RoomMetadataPanelProps {
  client: OpsAPIClient;
  roomName: string;
  locale: Locale;
}

export function RoomMetadataPanel({ client, roomName, locale }: RoomMetadataPanelProps) {
  const [metadata, setMetadata] = useState("");
  const [reason, setReason] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [notice, setNotice] = useState<string | null>(null);

  useEffect(() => {
    setError(null);
    setNotice(null);
    setReason("");
  }, [roomName]);

  const byteCount = new TextEncoder().encode(metadata).length;

  const handleSave = async (event: Event) => {
    event.preventDefault();
    setBusy(true);
    setError(null);
    setNotice(null);
    try {
      const res = await client.updateRoomMetadata(roomName, {
        metadata,
        reason: reason.trim() || undefined,
      });
      setNotice(t(locale, "rooms.metadata.saved", { room: res.room_name, bytes: new TextEncoder().encode(res.metadata).length }));
      setReason("");
    } catch (err) {
      setError(
        err instanceof OpsAPIError
          ? `${err.status} (${err.code}): ${err.message}`
          : t(locale, "rooms.metadata.error"),
      );
    } finally {
      setBusy(false);
    }
  };

  return (
    <form class="subpanel ops-stack" onSubmit={(ev) => void handleSave(ev)}>
      <div class="section-header">
        <div>
          <h4 class="section-title">{t(locale, "rooms.metadata.title")}</h4>
          <p class="muted-note">{t(locale, "rooms.metadata.subtitle")}</p>
        </div>
        <span class="badge badge-neutral tabular">{byteCount} B</span>
      </div>
      {error ? (
        <div class="callout callout-danger" role="alert">
          <span>{error}</span>
        </div>
      ) : null}
      {notice ? (
        <div class="callout callout-ok" role="status">
          <span>{notice}</span>
        </div>
      ) : null}
      <textarea
        class="input textarea mono"
        rows={2}
        disabled={busy}
        placeholder='{"topic":"..."}'
        value={metadata}
        onInput={(ev) => setMetadata((ev.currentTarget as HTMLTextAreaElement).value)}
      />
      <div class="inline-actions">
        <input
          class="input input-compact"
          type="text"
          disabled={busy}
          placeholder={t(locale, "rooms.metadata.reasonPlaceholder")}
          value={reason}
          onInput={(ev) => setReason((ev.currentTarget as HTMLInputElement).value)}
        />
        <button type="submit" class="btn btn-primary btn-compact" disabled={busy}>
          {busy ? t(locale, "channels.saving") : t(locale, "rooms.metadata.save")}
        </button>
      </div>
    </form>
  );
}

interface ParticipantStatsPanelProps {
  client: OpsAPIClient;
  roomName: string;
  identity: string;
  locale: Locale;
  onClose: () => void;
}

export function ParticipantStatsPanel({
  client,
  roomName,
  identity,
  locale,
  onClose,
}: ParticipantStatsPanelProps) {
  const [stats, setStats] = useState<ParticipantStatsSnapshot | null>(null);
  const [loading, setLoading] = useState(true);
  const [busySid, setBusySid] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [notice, setNotice] = useState<string | null>(null);

  useEffect(() => {
    let active = true;
    setLoading(true);
    setError(null);
    setNotice(null);
    void client
      .getParticipantStats(roomName, identity)
      .then((res) => {
        if (active) setStats(res);
      })
      .catch((err) => {
        if (!active) return;
        setError(
          err instanceof OpsAPIError
            ? `${err.status} (${err.code}): ${err.message}`
            : t(locale, "rooms.stats.error"),
        );
      })
      .finally(() => {
        if (active) setLoading(false);
      });
    return () => {
      active = false;
    };
  }, [client, roomName, identity, locale]);

  const handleToggleSub = async (trackSid: string, subscribe: boolean) => {
    setBusySid(trackSid);
    setError(null);
    setNotice(null);
    try {
      await client.updateParticipantSubscriptions(roomName, identity, {
        track_sids: [trackSid],
        subscribe,
      });
      setNotice(
        t(locale, subscribe ? "rooms.stats.subscribed" : "rooms.stats.unsubscribed", {
          sid: trackSid,
        }),
      );
    } catch (err) {
      setError(
        err instanceof OpsAPIError
          ? `${err.status} (${err.code}): ${err.message}`
          : t(locale, "rooms.stats.subError"),
      );
    } finally {
      setBusySid(null);
    }
  };

  return (
    <div class="subpanel ops-stack">
      <div class="section-header">
        <div>
          <h4 class="section-title">{t(locale, "rooms.stats.title", { identity })}</h4>
          <p class="muted-note mono">{roomName}</p>
        </div>
        <button type="button" class="btn btn-compact" onClick={onClose}>
          {t(locale, "rooms.stats.close")}
        </button>
      </div>

      {error ? (
        <div class="callout callout-danger" role="alert">
          <span>{error}</span>
        </div>
      ) : null}
      {notice ? (
        <div class="callout callout-ok" role="status">
          <span>{notice}</span>
        </div>
      ) : null}

      {loading ? (
        <p class="muted-note">{t(locale, "app.loading")}</p>
      ) : stats ? (
        <>
          <div class="meta-grid">
            <div>
              <div class="posture-item-label">SID</div>
              <div class="mono">{stats.sid}</div>
            </div>
            <div>
              <div class="posture-item-label">{t(locale, "rooms.stats.state")}</div>
              <div class="badge badge-neutral mono">{stats.state}</div>
            </div>
            <div>
              <div class="posture-item-label">{t(locale, "rooms.stats.publisher")}</div>
              <div>{stats.is_publisher ? "yes" : "no"}</div>
            </div>
            {stats.region ? (
              <div>
                <div class="posture-item-label">{t(locale, "rooms.stats.region")}</div>
                <div class="mono">{stats.region}</div>
              </div>
            ) : null}
          </div>

          <div class="badge-group">
            <span class={stats.permission.can_publish ? "badge badge-ok mono" : "badge badge-neutral mono"}>
              can_publish: {String(stats.permission.can_publish)}
            </span>
            <span class={stats.permission.can_subscribe ? "badge badge-ok mono" : "badge badge-neutral mono"}>
              can_subscribe: {String(stats.permission.can_subscribe)}
            </span>
            <span class={stats.permission.can_publish_data ? "badge badge-ok mono" : "badge badge-neutral mono"}>
              can_publish_data: {String(stats.permission.can_publish_data)}
            </span>
          </div>

          {stats.tracks.length === 0 ? (
            <p class="muted-note">{t(locale, "rooms.stats.noTracks")}</p>
          ) : (
            <div class="table-wrap">
              <table class="data-table">
                <thead>
                  <tr>
                    <th>SID</th>
                    <th>{t(locale, "rooms.stats.trackType")}</th>
                    <th>{t(locale, "rooms.stats.codec")}</th>
                    <th>{t(locale, "rooms.stats.resolution")}</th>
                    <th>{t(locale, "rooms.stats.flags")}</th>
                    <th>{t(locale, "rooms.stats.subscriptions")}</th>
                  </tr>
                </thead>
                <tbody>
                  {stats.tracks.map((tr) => (
                    <tr key={tr.sid}>
                      <td class="mono">{tr.sid}</td>
                      <td class="mono">
                        {tr.type} / {tr.source}
                      </td>
                      <td class="mono">{(tr.codecs ?? []).join(", ") || tr.mime_type || "—"}</td>
                      <td class="tabular">{tr.width && tr.height ? `${tr.width}×${tr.height}` : "—"}</td>
                      <td>
                        <div class="badge-group">
                          {tr.muted ? <span class="badge badge-warn">muted</span> : <span class="badge badge-ok">live</span>}
                          {tr.simulcast ? <span class="badge badge-neutral">simulcast</span> : null}
                        </div>
                      </td>
                      <td>
                        <div class="action-buttons">
                          <button
                            type="button"
                            class="btn btn-compact"
                            disabled={busySid === tr.sid}
                            onClick={() => void handleToggleSub(tr.sid, true)}
                          >
                            {t(locale, "rooms.stats.subscribe")}
                          </button>
                          <button
                            type="button"
                            class="btn btn-compact"
                            disabled={busySid === tr.sid}
                            onClick={() => void handleToggleSub(tr.sid, false)}
                          >
                            {t(locale, "rooms.stats.unsubscribe")}
                          </button>
                        </div>
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )}
        </>
      ) : null}
    </div>
  );
}
