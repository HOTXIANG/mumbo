import { useEffect, useState } from "preact/hooks";
import { OpsAPIError } from "../../api/client.ts";
import type { OpsAPIClient } from "../../api/client.ts";
import type { AdminJoinTokenResponse, Channel } from "../../api/types.ts";
import type { Locale } from "../../i18n/messages.ts";
import { t } from "../../i18n/messages.ts";

interface ChannelTokenPanelProps {
  client: OpsAPIClient;
  channel: Channel;
  locale: Locale;
}

export function ChannelTokenPanel({ client, channel, locale }: ChannelTokenPanelProps) {
  const [identity, setIdentity] = useState("");
  const [displayName, setDisplayName] = useState("");
  const [canPublish, setCanPublish] = useState(true);
  const [canSubscribe, setCanSubscribe] = useState(true);
  const [canPublishData, setCanPublishData] = useState(true);
  const [hidden, setHidden] = useState(false);
  const [agent, setAgent] = useState(false);
  const [recorder, setRecorder] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [copied, setCopied] = useState(false);

  // Minted JWT is kept strictly in component memory and cleared on channel change or unmount.
  const [minted, setMinted] = useState<AdminJoinTokenResponse | null>(null);

  useEffect(() => {
    setMinted(null);
    setError(null);
    setCopied(false);
    if (channel.e2ee_enabled) {
      setAgent(false);
      setRecorder(false);
    }
  }, [channel.id, channel.e2ee_enabled]);

  useEffect(() => {
    return () => {
      setMinted(null);
    };
  }, []);

  const handleMint = async (event: Event) => {
    event.preventDefault();
    const id = identity.trim();
    if (!id) {
      setError(t(locale, "token.error.identity"));
      return;
    }
    setBusy(true);
    setError(null);
    setCopied(false);
    try {
      const res = await client.mintAdminChannelToken(channel.id, {
        identity: id,
        display_name: displayName.trim() || undefined,
        can_publish: canPublish,
        can_subscribe: canSubscribe,
        can_publish_data: canPublishData,
        hidden,
        agent: channel.e2ee_enabled ? false : agent,
        recorder: channel.e2ee_enabled ? false : recorder,
      });
      setMinted(res);
    } catch (err) {
      setError(
        err instanceof OpsAPIError
          ? `${err.status} (${err.code}): ${err.message}`
          : t(locale, "token.error.mint"),
      );
    } finally {
      setBusy(false);
    }
  };

  const handleCopy = async () => {
    if (!minted) return;
    try {
      await navigator.clipboard.writeText(minted.token);
      setCopied(true);
    } catch {
      // Clipboard API may be unavailable in non-HTTPS contexts.
    }
  };

  return (
    <div class="subpanel ops-stack">
      <div>
        <h4 class="section-title">{t(locale, "token.title")}</h4>
        <p class="muted-note">{t(locale, "token.subtitle")}</p>
      </div>

      {channel.e2ee_enabled ? (
        <div class="callout callout-warn" role="note">
          <span>{t(locale, "token.e2eeGuard")}</span>
        </div>
      ) : null}

      {error ? (
        <div class="callout callout-danger" role="alert">
          <span>{error}</span>
        </div>
      ) : null}

      {minted ? (
        <div class="callout callout-warn" role="alert">
          <div class="ops-stack" style={{ width: "100%" }}>
            <strong>{t(locale, "token.reveal.title", { identity: minted.identity })}</strong>
            <span>{t(locale, "token.reveal.warning")}</span>
            <code class="mono code-reveal">{minted.token}</code>
            <div class="inline-actions">
              <button type="button" class="btn btn-compact" onClick={() => void handleCopy()}>
                {copied ? t(locale, "ops.copied") : t(locale, "ops.copy")}
              </button>
              <button type="button" class="btn btn-compact" onClick={() => setMinted(null)}>
                {t(locale, "invites.reveal.dismiss")}
              </button>
            </div>
          </div>
        </div>
      ) : null}

      <form class="ops-stack" onSubmit={(ev) => void handleMint(ev)}>
        <div class="form-row">
          <label class="field">
            <span class="field-label">{t(locale, "token.field.identity")}</span>
            <input
              class="input mono"
              type="text"
              required
              disabled={busy}
              value={identity}
              onInput={(ev) => setIdentity((ev.currentTarget as HTMLInputElement).value)}
            />
          </label>
          <label class="field">
            <span class="field-label">{t(locale, "token.field.displayName")}</span>
            <input
              class="input"
              type="text"
              disabled={busy}
              value={displayName}
              onInput={(ev) => setDisplayName((ev.currentTarget as HTMLInputElement).value)}
            />
          </label>
        </div>

        <div class="badge-group">
          <label class="checkbox-inline">
            <input type="checkbox" checked={canPublish} disabled={busy} onChange={(e) => setCanPublish((e.currentTarget as HTMLInputElement).checked)} />
            <span>can_publish</span>
          </label>
          <label class="checkbox-inline">
            <input type="checkbox" checked={canSubscribe} disabled={busy} onChange={(e) => setCanSubscribe((e.currentTarget as HTMLInputElement).checked)} />
            <span>can_subscribe</span>
          </label>
          <label class="checkbox-inline">
            <input type="checkbox" checked={canPublishData} disabled={busy} onChange={(e) => setCanPublishData((e.currentTarget as HTMLInputElement).checked)} />
            <span>can_publish_data</span>
          </label>
          <label class="checkbox-inline">
            <input type="checkbox" checked={hidden} disabled={busy} onChange={(e) => setHidden((e.currentTarget as HTMLInputElement).checked)} />
            <span>hidden</span>
          </label>
          <label class="checkbox-inline">
            <input
              type="checkbox"
              checked={agent}
              disabled={busy || Boolean(channel.e2ee_enabled)}
              onChange={(e) => setAgent((e.currentTarget as HTMLInputElement).checked)}
            />
            <span>agent</span>
          </label>
          <label class="checkbox-inline">
            <input
              type="checkbox"
              checked={recorder}
              disabled={busy || Boolean(channel.e2ee_enabled)}
              onChange={(e) => setRecorder((e.currentTarget as HTMLInputElement).checked)}
            />
            <span>recorder</span>
          </label>
        </div>

        <div class="form-actions">
          <button type="submit" class="btn btn-primary btn-compact" disabled={busy || !identity.trim()}>
            {busy ? t(locale, "channels.saving") : t(locale, "token.submit")}
          </button>
        </div>
      </form>
    </div>
  );
}
