import { useCallback, useEffect, useState } from "preact/hooks";
import { OpsAPIError, hasRole } from "../../api/client.ts";
import type { OpsAPIClient } from "../../api/client.ts";
import type {
  AdminAllowlistState,
  AdminBan,
  AdminRole,
} from "../../api/types.ts";
import type { Locale } from "../../i18n/messages.ts";
import { t } from "../../i18n/messages.ts";
import { isBanExpired, validateIPCIDR } from "./validation.ts";

interface BansViewProps {
  client: OpsAPIClient;
  role: AdminRole;
  locale: Locale;
  referenceNowMs?: number;
}

function toDatetimeLocalValue(iso: string | null): string {
  if (!iso) return "";
  const d = new Date(iso);
  if (Number.isNaN(d.getTime())) return "";
  const pad = (n: number) => String(n).padStart(2, "0");
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}T${pad(d.getHours())}:${pad(d.getMinutes())}`;
}

function fromDatetimeLocalValue(value: string): string | null {
  const trimmed = value.trim();
  if (!trimmed) return null;
  const parsed = new Date(trimmed);
  if (Number.isNaN(parsed.getTime())) return null;
  return parsed.toISOString();
}

function formatDate(iso: string | null): string {
  if (!iso) return "—";
  const d = new Date(iso);
  return Number.isNaN(d.getTime()) ? iso : d.toISOString().replace("T", " ").slice(0, 19) + "Z";
}

export function BansView({ client, role, locale, referenceNowMs }: BansViewProps) {
  const canManageIdentityBans = hasRole(role, "moderator");
  const isAdmin = hasRole(role, "admin");

  const [bans, setBans] = useState<AdminBan[]>([]);
  const [allowlist, setAllowlist] = useState<AdminAllowlistState | null>(null);
  const [includeExpired, setIncludeExpired] = useState(false);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<{ message: string; isConflict?: boolean; code?: string } | null>(null);
  const [notice, setNotice] = useState<string | null>(null);

  // Ban create/edit form state
  const [editingBan, setEditingBan] = useState<AdminBan | null>(null);
  const [identity, setIdentity] = useState("");
  const [ipCIDR, setIpCIDR] = useState("");
  const [reason, setReason] = useState("");
  const [expiresAtLocal, setExpiresAtLocal] = useState("");
  const [disconnectActive, setDisconnectActive] = useState(true);
  const [submittingBan, setSubmittingBan] = useState(false);

  // Allowlist form state
  const [allowIdentity, setAllowIdentity] = useState("");
  const [allowNote, setAllowNote] = useState("");
  const [submittingAllow, setSubmittingAllow] = useState(false);

  const loadAll = useCallback(async () => {
    setLoading(true);
    try {
      const [banRes, allowRes] = await Promise.all([
        client.listBans({ includeExpired }),
        client.getAllowlist(),
      ]);
      setBans(banRes.bans);
      setAllowlist(allowRes);
      setError(null);
    } catch (err) {
      if (err instanceof OpsAPIError) {
        setError({ message: err.message, code: err.code, isConflict: err.status === 409 });
      } else {
        setError({ message: t(locale, "app.offlineBanner") });
      }
    } finally {
      setLoading(false);
    }
  }, [client, includeExpired, locale]);

  useEffect(() => {
    void loadAll();
  }, [loadAll]);

  const resetBanForm = () => {
    setEditingBan(null);
    setIdentity("");
    setIpCIDR("");
    setReason("");
    setExpiresAtLocal("");
    setDisconnectActive(true);
  };

  const ipCheck = ipCIDR.trim() ? validateIPCIDR(ipCIDR) : null;

  const handleStartEdit = (ban: AdminBan) => {
    setEditingBan(ban);
    setIdentity(ban.identity ?? "");
    setIpCIDR(isAdmin ? (ban.ip_cidr ?? "") : "");
    setReason(ban.reason);
    setExpiresAtLocal(toDatetimeLocalValue(ban.expires_at));
    setError(null);
    setNotice(null);
  };

  const handleSubmitBan = async (event: Event) => {
    event.preventDefault();
    setError(null);
    setNotice(null);

    const trimmedIdentity = identity.trim();
    const trimmedIP = ipCIDR.trim();
    if (!trimmedIdentity && !trimmedIP && !(editingBan && !isAdmin && editingBan.ip_cidr)) {
      setError({ message: t(locale, "policy.error.identityOrIp"), code: "invalid_request" });
      return;
    }
    if (trimmedIP) {
      const check = validateIPCIDR(trimmedIP);
      if (!check.valid) {
        setError({
          message: check.error ?? t(locale, "policy.error.invalidIp"),
          code: "invalid_ip_cidr",
        });
        return;
      }
    }

    const expiresAtISO = expiresAtLocal.trim() ? fromDatetimeLocalValue(expiresAtLocal) : null;
    if (expiresAtLocal.trim() && !expiresAtISO) {
      setError({ message: t(locale, "policy.error.invalidExpiry"), code: "invalid_request" });
      return;
    }

    setSubmittingBan(true);
    try {
      if (editingBan) {
        await client.updateBan(
          editingBan.id,
          {
            identity: trimmedIdentity,
            ...(isAdmin ? { ip_cidr: trimmedIP } : {}),
            reason: reason.trim(),
            expires_at: expiresAtISO,
            version: editingBan.version,
          },
          editingBan.version,
        );
        setNotice(t(locale, "policy.notice.banUpdated", { id: editingBan.id }));
      } else {
        const created = await client.createBan({
          ...(trimmedIdentity ? { identity: trimmedIdentity } : {}),
          ...(trimmedIP ? { ip_cidr: trimmedIP } : {}),
          reason: reason.trim(),
          expires_at: expiresAtISO,
          disconnect_active: disconnectActive,
        });
        setNotice(
          created.disconnected_count !== undefined
            ? t(locale, "policy.notice.banCreatedDisconnected", {
                id: created.id,
                count: created.disconnected_count,
              })
            : t(locale, "policy.notice.banCreated", { id: created.id }),
        );
      }
      resetBanForm();
      await loadAll();
    } catch (err) {
      if (err instanceof OpsAPIError) {
        setError({
          message: err.message,
          code: err.code,
          isConflict: err.status === 409,
        });
      } else {
        setError({ message: t(locale, "app.offlineBanner") });
      }
    } finally {
      setSubmittingBan(false);
    }
  };

  const handleDeleteBan = async (ban: AdminBan) => {
    setError(null);
    setNotice(null);
    try {
      await client.deleteBan(ban.id, ban.version);
      if (editingBan?.id === ban.id) resetBanForm();
      setNotice(t(locale, "policy.notice.banDeleted", { id: ban.id }));
      await loadAll();
    } catch (err) {
      if (err instanceof OpsAPIError) {
        setError({
          message: err.message,
          code: err.code,
          isConflict: err.status === 409,
        });
      } else {
        setError({ message: t(locale, "app.offlineBanner") });
      }
    }
  };

  const handleToggleAllowlistMode = async () => {
    if (!allowlist || !isAdmin) return;
    setError(null);
    setNotice(null);
    const nextMode = allowlist.mode === "enforce" ? "off" : "enforce";
    setSubmittingAllow(true);
    try {
      const updated = await client.setAllowlistMode(
        { mode: nextMode, version: allowlist.version },
        allowlist.version,
      );
      setAllowlist(updated);
      setNotice(t(locale, "policy.notice.allowlistMode", { mode: updated.mode }));
    } catch (err) {
      if (err instanceof OpsAPIError) {
        setError({
          message: err.message,
          code: err.code,
          isConflict: err.status === 409,
        });
      } else {
        setError({ message: t(locale, "app.offlineBanner") });
      }
    } finally {
      setSubmittingAllow(false);
    }
  };

  const handleUpsertAllowlist = async (event: Event) => {
    event.preventDefault();
    if (!isAdmin) return;
    const trimmed = allowIdentity.trim();
    if (!trimmed) {
      setError({ message: t(locale, "policy.error.allowIdentityRequired"), code: "invalid_request" });
      return;
    }
    setError(null);
    setNotice(null);
    setSubmittingAllow(true);
    try {
      const existing = allowlist?.entries.find(
        (item) => item.identity.toLowerCase() === trimmed.toLowerCase(),
      );
      await client.upsertAllowlistEntry(
        trimmed,
        {
          note: allowNote.trim(),
          ...(existing ? { version: existing.version } : {}),
        },
        existing?.version,
      );
      setAllowIdentity("");
      setAllowNote("");
      setNotice(t(locale, "policy.notice.allowlistSaved", { identity: trimmed }));
      await loadAll();
    } catch (err) {
      if (err instanceof OpsAPIError) {
        setError({
          message: err.message,
          code: err.code,
          isConflict: err.status === 409,
        });
      } else {
        setError({ message: t(locale, "app.offlineBanner") });
      }
    } finally {
      setSubmittingAllow(false);
    }
  };

  const handleDeleteAllowlistEntry = async (entryIdentity: string, version: number) => {
    if (!isAdmin) return;
    setError(null);
    setNotice(null);
    setSubmittingAllow(true);
    try {
      await client.deleteAllowlistEntry(entryIdentity, version);
      setNotice(t(locale, "policy.notice.allowlistRemoved", { identity: entryIdentity }));
      await loadAll();
    } catch (err) {
      if (err instanceof OpsAPIError) {
        setError({
          message: err.message,
          code: err.code,
          isConflict: err.status === 409,
        });
      } else {
        setError({ message: t(locale, "app.offlineBanner") });
      }
    } finally {
      setSubmittingAllow(false);
    }
  };

  return (
    <div class="ops-stack">
      <div class="callout callout-info" role="note">
        <span>
          {isAdmin
            ? t(locale, "policy.rbac.admin")
            : canManageIdentityBans
              ? t(locale, "policy.rbac.moderator")
              : t(locale, "policy.rbac.viewer")}
        </span>
        {!isAdmin ? <span class="badge badge-warn">{t(locale, "policy.ipMasked")}</span> : null}
      </div>

      {error ? (
        <div
          class={error.isConflict ? "callout callout-warn" : "callout callout-danger"}
          role="alert"
        >
          <span>
            {error.isConflict ? t(locale, "policy.error.conflictPrefix") : ""}
            {error.code ? `[${error.code}] ` : ""}
            {error.message}
          </span>
          <div class="inline-actions">
            {error.isConflict ? (
              <button
                type="button"
                class="btn btn-compact"
                onClick={() => {
                  resetBanForm();
                  void loadAll();
                }}
              >
                {t(locale, "policy.reloadLatest")}
              </button>
            ) : null}
            <button type="button" class="btn btn-compact" onClick={() => setError(null)}>
              {t(locale, "app.dismiss")}
            </button>
          </div>
        </div>
      ) : null}

      {notice ? (
        <div class="callout callout-info" role="status">
          <span>{notice}</span>
          <button type="button" class="btn btn-compact" onClick={() => setNotice(null)}>
            {t(locale, "app.dismiss")}
          </button>
        </div>
      ) : null}

      {/* Ban Rules Section */}
      <section class="card">
        <div class="section-header">
          <div>
            <h2 class="section-title">{t(locale, "policy.bans.title")}</h2>
            <p class="muted-note">{t(locale, "policy.bans.subtitle")}</p>
          </div>
          <div class="inline-actions">
            <label class="checkbox-label">
              <input
                type="checkbox"
                checked={includeExpired}
                onChange={(e) => setIncludeExpired((e.currentTarget as HTMLInputElement).checked)}
              />
              <span>{t(locale, "policy.bans.includeExpired")}</span>
            </label>
            <button type="button" class="btn btn-compact" onClick={() => void loadAll()} disabled={loading}>
              {t(locale, "app.refresh")}
            </button>
          </div>
        </div>

        {canManageIdentityBans ? (
          <form class="ops-form" onSubmit={handleSubmitBan}>
            <div class="form-grid">
              <label class="field">
                <span class="field-label">{t(locale, "policy.form.identity")}</span>
                <input
                  class="input"
                  type="text"
                  maxLength={128}
                  value={identity}
                  placeholder="user-id"
                  onInput={(e) => setIdentity((e.currentTarget as HTMLInputElement).value)}
                />
              </label>

              <label class="field">
                <span class="field-label">
                  {t(locale, "policy.form.ipCidr")}
                  {!isAdmin ? ` (${t(locale, "policy.adminOnly")})` : ""}
                </span>
                <input
                  class="input mono"
                  type="text"
                  value={ipCIDR}
                  disabled={!isAdmin}
                  placeholder="203.0.113.0/24 or 2001:db8::/48"
                  onInput={(e) => setIpCIDR((e.currentTarget as HTMLInputElement).value)}
                />
                {ipCheck ? (
                  <span class={ipCheck.valid ? "field-hint hint-ok" : "field-hint hint-danger"}>
                    {ipCheck.valid
                      ? t(locale, "policy.form.ipCanonical", { cidr: ipCheck.canonical ?? "" })
                      : `[invalid_ip_cidr] ${ipCheck.error ?? ""}`}
                  </span>
                ) : null}
              </label>

              <label class="field">
                <span class="field-label">{t(locale, "policy.form.reason")}</span>
                <input
                  class="input"
                  type="text"
                  maxLength={512}
                  value={reason}
                  placeholder={t(locale, "policy.form.reasonPlaceholder")}
                  onInput={(e) => setReason((e.currentTarget as HTMLInputElement).value)}
                />
              </label>

              <label class="field">
                <span class="field-label">{t(locale, "policy.form.expiresAt")}</span>
                <input
                  class="input"
                  type="datetime-local"
                  value={expiresAtLocal}
                  onInput={(e) => setExpiresAtLocal((e.currentTarget as HTMLInputElement).value)}
                />
                <span class="field-hint">{t(locale, "policy.form.expiresHint")}</span>
              </label>
            </div>

            <div class="form-footer">
              {!editingBan ? (
                <label class="checkbox-label">
                  <input
                    type="checkbox"
                    checked={disconnectActive}
                    onChange={(e) => setDisconnectActive((e.currentTarget as HTMLInputElement).checked)}
                  />
                  <span>{t(locale, "policy.form.disconnectActive")}</span>
                </label>
              ) : (
                <span class="badge badge-info">
                  {t(locale, "policy.form.editing", { id: editingBan.id, version: editingBan.version })}
                </span>
              )}

              <div class="inline-actions">
                {editingBan ? (
                  <button type="button" class="btn btn-compact" onClick={resetBanForm}>
                    {t(locale, "policy.form.cancel")}
                  </button>
                ) : null}
                <button type="submit" class="btn btn-primary btn-auto" disabled={submittingBan}>
                  {editingBan ? t(locale, "policy.form.save") : t(locale, "policy.form.create")}
                </button>
              </div>
            </div>
          </form>
        ) : null}

        <div class="table-wrap">
          <table class="data-table">
            <thead>
              <tr>
                <th>{t(locale, "policy.col.id")}</th>
                <th>{t(locale, "policy.col.identity")}</th>
                <th>{t(locale, "policy.col.ipCidr")}</th>
                <th>{t(locale, "policy.col.reason")}</th>
                <th>{t(locale, "policy.col.expires")}</th>
                <th>{t(locale, "policy.col.version")}</th>
                {canManageIdentityBans ? <th>{t(locale, "policy.col.actions")}</th> : null}
              </tr>
            </thead>
            <tbody>
              {bans.length === 0 ? (
                <tr>
                  <td colSpan={canManageIdentityBans ? 7 : 6} class="empty-cell">
                    {loading ? t(locale, "app.loading") : t(locale, "policy.bans.empty")}
                  </td>
                </tr>
              ) : (
                bans.map((ban) => {
                  const expired = isBanExpired(ban.expires_at, referenceNowMs);
                  const canMutateRow = isAdmin || (canManageIdentityBans && !ban.ip_cidr);
                  return (
                    <tr key={ban.id}>
                      <td class="mono">{ban.id}</td>
                      <td class="mono">{ban.identity ?? "—"}</td>
                      <td class="mono">
                        {ban.ip_cidr ? (
                          <span class="inline-actions">
                            <span>{ban.ip_cidr}</span>
                            {!isAdmin ? (
                              <span class="badge badge-neutral">{t(locale, "policy.ipMaskedShort")}</span>
                            ) : null}
                          </span>
                        ) : (
                          "—"
                        )}
                      </td>
                      <td>{ban.reason}</td>
                      <td class="mono">
                        {ban.expires_at ? (
                          <span class="inline-actions">
                            <span>{formatDate(ban.expires_at)}</span>
                            {expired ? (
                              <span class="badge badge-neutral">{t(locale, "policy.expired")}</span>
                            ) : null}
                          </span>
                        ) : (
                          <span class="badge badge-warn">{t(locale, "policy.permanent")}</span>
                        )}
                      </td>
                      <td class="mono">v{ban.version}</td>
                      {canManageIdentityBans ? (
                        <td>
                          {canMutateRow ? (
                            <div class="inline-actions">
                              <button
                                type="button"
                                class="btn btn-compact"
                                onClick={() => handleStartEdit(ban)}
                              >
                                {t(locale, "policy.action.edit")}
                              </button>
                              <button
                                type="button"
                                class="btn btn-compact btn-danger-outline"
                                onClick={() => void handleDeleteBan(ban)}
                              >
                                {t(locale, "policy.action.delete")}
                              </button>
                            </div>
                          ) : (
                            <span class="badge badge-neutral">{t(locale, "policy.adminOnly")}</span>
                          )}
                        </td>
                      ) : null}
                    </tr>
                  );
                })
              )}
            </tbody>
          </table>
        </div>
      </section>

      {/* Allowlist Section */}
      <section class="card">
        <div class="section-header">
          <div>
            <h2 class="section-title">{t(locale, "policy.allowlist.title")}</h2>
            <p class="muted-note">{t(locale, "policy.allowlist.subtitle")}</p>
          </div>
          <div class="inline-actions">
            {allowlist ? (
              <>
                <span class={allowlist.mode === "enforce" ? "badge badge-ok" : "badge badge-neutral"}>
                  {t(locale, "policy.allowlist.mode", { mode: allowlist.mode })}
                </span>
                <span class="badge badge-neutral mono">v{allowlist.version}</span>
              </>
            ) : null}
            <button
              type="button"
              class="btn btn-compact"
              disabled={!isAdmin || !allowlist || submittingAllow}
              onClick={() => void handleToggleAllowlistMode()}
            >
              {allowlist?.mode === "enforce"
                ? t(locale, "policy.allowlist.setOff")
                : t(locale, "policy.allowlist.setEnforce")}
            </button>
          </div>
        </div>

        {isAdmin ? (
          <form class="ops-form inline-form" onSubmit={handleUpsertAllowlist}>
            <input
              class="input"
              type="text"
              maxLength={128}
              value={allowIdentity}
              placeholder={t(locale, "policy.allowlist.identityPlaceholder")}
              onInput={(e) => setAllowIdentity((e.currentTarget as HTMLInputElement).value)}
            />
            <input
              class="input"
              type="text"
              maxLength={512}
              value={allowNote}
              placeholder={t(locale, "policy.allowlist.notePlaceholder")}
              onInput={(e) => setAllowNote((e.currentTarget as HTMLInputElement).value)}
            />
            <button type="submit" class="btn btn-primary btn-auto" disabled={submittingAllow}>
              {t(locale, "policy.allowlist.add")}
            </button>
          </form>
        ) : (
          <p class="muted-note">{t(locale, "policy.allowlist.adminHint")}</p>
        )}

        <div class="table-wrap">
          <table class="data-table">
            <thead>
              <tr>
                <th>{t(locale, "policy.col.identity")}</th>
                <th>{t(locale, "policy.col.note")}</th>
                <th>{t(locale, "policy.col.version")}</th>
                <th>{t(locale, "policy.col.updated")}</th>
                {isAdmin ? <th>{t(locale, "policy.col.actions")}</th> : null}
              </tr>
            </thead>
            <tbody>
              {!allowlist || allowlist.entries.length === 0 ? (
                <tr>
                  <td colSpan={isAdmin ? 5 : 4} class="empty-cell">
                    {loading ? t(locale, "app.loading") : t(locale, "policy.allowlist.empty")}
                  </td>
                </tr>
              ) : (
                allowlist.entries.map((entry) => (
                  <tr key={entry.identity}>
                    <td class="mono">{entry.identity}</td>
                    <td>{entry.note ?? "—"}</td>
                    <td class="mono">v{entry.version}</td>
                    <td class="mono">{formatDate(entry.updated_at)}</td>
                    {isAdmin ? (
                      <td>
                        <button
                          type="button"
                          class="btn btn-compact btn-danger-outline"
                          disabled={submittingAllow}
                          onClick={() => void handleDeleteAllowlistEntry(entry.identity, entry.version)}
                        >
                          {t(locale, "policy.action.remove")}
                        </button>
                      </td>
                    ) : null}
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
