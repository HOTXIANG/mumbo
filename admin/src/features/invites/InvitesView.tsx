import { useCallback, useEffect, useState } from "preact/hooks";
import { OpsAPIError, hasRole } from "../../api/client.ts";
import type { OpsAPIClient } from "../../api/client.ts";
import type { AdminInvite, AdminRole } from "../../api/types.ts";
import { ConfirmDialog } from "../../components/ConfirmDialog.tsx";
import type { Locale } from "../../i18n/messages.ts";
import { t } from "../../i18n/messages.ts";
import {
  createInviteDraft,
  deriveInviteStatus,
  formatInviteUsage,
  parseInviteDraft,
} from "./inviteModel.ts";
import type { InviteFormDraft } from "./inviteModel.ts";

export interface InvitesViewProps {
  client: OpsAPIClient;
  role: AdminRole;
  locale: Locale;
  referenceNowMs?: number;
}

function formatDate(iso?: string | null): string {
  if (!iso) return "—";
  const parsed = Date.parse(iso);
  if (!Number.isFinite(parsed)) return iso;
  return new Date(parsed).toISOString().replace("T", " ").slice(0, 19) + "Z";
}

function statusBadgeClass(status: ReturnType<typeof deriveInviteStatus>): string {
  switch (status) {
    case "active":
      return "badge badge-ok";
    case "revoked":
      return "badge badge-danger";
    case "expired":
    case "exhausted":
      return "badge badge-warn";
  }
}

export function InvitesView({ client, role, locale, referenceNowMs }: InvitesViewProps) {
  const isAdmin = hasRole(role, "admin");
  const [invites, setInvites] = useState<AdminInvite[]>([]);
  const [includeRevoked, setIncludeRevoked] = useState(true);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [notice, setNotice] = useState<string | null>(null);

  const [createDraft, setCreateDraft] = useState<InviteFormDraft>(() => createInviteDraft());
  const [editing, setEditing] = useState<AdminInvite | null>(null);
  const [editDraft, setEditDraft] = useState<InviteFormDraft>(() => createInviteDraft());
  const [busy, setBusy] = useState(false);

  // Plaintext invite code exists strictly in component memory and clears on dismiss/unmount.
  const [createdCode, setCreatedCode] = useState<{ id: string; code: string } | null>(null);
  const [copiedCode, setCopiedCode] = useState(false);

  const [confirmAction, setConfirmAction] = useState<
    | { kind: "revoke"; invite: AdminInvite }
    | { kind: "delete"; invite: AdminInvite }
    | null
  >(null);

  useEffect(() => {
    return () => {
      setCreatedCode(null);
    };
  }, []);

  const loadInvites = useCallback(async () => {
    setLoading(true);
    try {
      const res = await client.listInvites(includeRevoked);
      setInvites(res.invites);
      setError(null);
    } catch (err) {
      if (err instanceof OpsAPIError && err.status === 401) return;
      setError(err instanceof OpsAPIError ? `${err.status} (${err.code}): ${err.message}` : t(locale, "invites.error.load"));
    } finally {
      setLoading(false);
    }
  }, [client, includeRevoked, locale]);

  useEffect(() => {
    void loadInvites();
  }, [loadInvites]);

  const handleCreate = async (event: Event) => {
    event.preventDefault();
    if (!isAdmin) return;
    const parsed = parseInviteDraft(createDraft);
    if (!parsed.ok) {
      setError(t(locale, parsed.error === "invalid_max_uses" ? "invites.error.maxUses" : "invites.error.expiresAt"));
      return;
    }
    setBusy(true);
    setError(null);
    setNotice(null);
    try {
      const res = await client.createInvite(parsed.create);
      setCreatedCode({ id: res.invite.id, code: res.code });
      setCopiedCode(false);
      setCreateDraft(createInviteDraft());
      setNotice(t(locale, "invites.notice.created", { id: res.invite.id }));
      await loadInvites();
    } catch (err) {
      setError(err instanceof OpsAPIError ? `${err.status} (${err.code}): ${err.message}` : t(locale, "invites.error.create"));
    } finally {
      setBusy(false);
    }
  };

  const handleSaveEdit = async (event: Event) => {
    event.preventDefault();
    if (!isAdmin || !editing) return;
    const parsed = parseInviteDraft(editDraft);
    if (!parsed.ok) {
      setError(t(locale, parsed.error === "invalid_max_uses" ? "invites.error.maxUses" : "invites.error.expiresAt"));
      return;
    }
    setBusy(true);
    setError(null);
    setNotice(null);
    try {
      await client.updateInvite(editing.id, parsed.update, editing.version);
      setNotice(t(locale, "invites.notice.updated", { id: editing.id }));
      setEditing(null);
      await loadInvites();
    } catch (err) {
      if (err instanceof OpsAPIError && err.status === 409) {
        setError(t(locale, "invites.error.conflict"));
      } else {
        setError(err instanceof OpsAPIError ? `${err.status} (${err.code}): ${err.message}` : t(locale, "invites.error.update"));
      }
    } finally {
      setBusy(false);
    }
  };

  const handleConfirmAction = async () => {
    if (!confirmAction || !isAdmin) return;
    setBusy(true);
    setError(null);
    setNotice(null);
    try {
      if (confirmAction.kind === "revoke") {
        await client.revokeInvite(confirmAction.invite.id, confirmAction.invite.version);
        setNotice(t(locale, "invites.notice.revoked", { id: confirmAction.invite.id }));
      } else {
        await client.deleteInvite(confirmAction.invite.id, confirmAction.invite.version);
        setNotice(t(locale, "invites.notice.deleted", { id: confirmAction.invite.id }));
      }
      setConfirmAction(null);
      await loadInvites();
    } catch (err) {
      if (err instanceof OpsAPIError && err.status === 409) {
        setError(t(locale, "invites.error.conflict"));
      } else {
        setError(err instanceof OpsAPIError ? `${err.status} (${err.code}): ${err.message}` : t(locale, "invites.error.update"));
      }
      setConfirmAction(null);
    } finally {
      setBusy(false);
    }
  };

  const handleCopyCode = async () => {
    if (!createdCode) return;
    try {
      await navigator.clipboard.writeText(createdCode.code);
      setCopiedCode(true);
    } catch {
      // Clipboard API may be unavailable in non-HTTPS contexts.
    }
  };

  return (
    <div class="ops-stack">
      <section class="card">
        <div class="section-header">
          <div>
            <h2 class="section-title">{t(locale, "invites.title")}</h2>
            <p class="muted-note">{t(locale, "invites.subtitle")}</p>
          </div>
          <div class="inline-actions">
            <label class="checkbox-inline">
              <input
                type="checkbox"
                checked={includeRevoked}
                onChange={(ev) => setIncludeRevoked((ev.currentTarget as HTMLInputElement).checked)}
              />
              <span>{t(locale, "invites.filter.includeRevoked")}</span>
            </label>
            <button type="button" class="btn btn-compact" disabled={loading} onClick={() => void loadInvites()}>
              {t(locale, "app.refresh")}
            </button>
          </div>
        </div>

        {createdCode ? (
          <div class="callout callout-warn" role="alert">
            <div class="ops-stack" style={{ width: "100%" }}>
              <strong>{t(locale, "invites.reveal.title", { id: createdCode.id })}</strong>
              <span>{t(locale, "invites.reveal.warning")}</span>
              <div class="inline-actions">
                <code class="mono code-reveal">{createdCode.code}</code>
                <button type="button" class="btn btn-compact" onClick={() => void handleCopyCode()}>
                  {copiedCode ? t(locale, "ops.copied") : t(locale, "ops.copy")}
                </button>
                <button type="button" class="btn btn-compact" onClick={() => setCreatedCode(null)}>
                  {t(locale, "invites.reveal.dismiss")}
                </button>
              </div>
            </div>
          </div>
        ) : null}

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
        ) : invites.length === 0 ? (
          <p class="muted-note">{t(locale, "invites.empty")}</p>
        ) : (
          <div class="table-wrap">
            <table class="data-table">
              <thead>
                <tr>
                  <th>{t(locale, "invites.col.id")}</th>
                  <th>{t(locale, "invites.col.label")}</th>
                  <th>{t(locale, "invites.col.usage")}</th>
                  <th>{t(locale, "invites.col.expires")}</th>
                  <th>{t(locale, "invites.col.status")}</th>
                  <th>{t(locale, "invites.col.version")}</th>
                  {isAdmin ? <th>{t(locale, "invites.col.actions")}</th> : null}
                </tr>
              </thead>
              <tbody>
                {invites.map((inv) => {
                  const status = deriveInviteStatus(inv, referenceNowMs);
                  return (
                    <tr key={inv.id}>
                      <td class="mono">{inv.id}</td>
                      <td>
                        <div>{inv.label || "—"}</div>
                        {inv.note ? <div class="muted-note">{inv.note}</div> : null}
                        {inv.channel_id ? (
                          <div class="muted-note mono">
                            {t(locale, "invites.memberCreated", {
                              channel: inv.channel_id,
                              creator: inv.created_by ?? "—",
                            })}
                          </div>
                        ) : null}
                      </td>
                      <td class="tabular">{formatInviteUsage(inv)}</td>
                      <td class="mono">{formatDate(inv.expires_at)}</td>
                      <td>
                        <span class={statusBadgeClass(status)}>
                          {t(locale, `invites.status.${status}`)}
                        </span>
                      </td>
                      <td class="tabular">v{inv.version}</td>
                      {isAdmin ? (
                        <td>
                          <div class="action-buttons">
                            <button
                              type="button"
                              class="btn btn-compact"
                              onClick={() => {
                                setEditing(inv);
                                setEditDraft(createInviteDraft(inv));
                                setError(null);
                              }}
                            >
                              {t(locale, "invites.action.edit")}
                            </button>
                            {!inv.revoked_at ? (
                              <button
                                type="button"
                                class="btn btn-compact"
                                onClick={() => setConfirmAction({ kind: "revoke", invite: inv })}
                              >
                                {t(locale, "invites.action.revoke")}
                              </button>
                            ) : null}
                            <button
                              type="button"
                              class="btn btn-compact btn-danger-outline"
                              onClick={() => setConfirmAction({ kind: "delete", invite: inv })}
                            >
                              {t(locale, "invites.action.delete")}
                            </button>
                          </div>
                        </td>
                      ) : null}
                    </tr>
                  );
                })}
              </tbody>
            </table>
          </div>
        )}
      </section>

      {isAdmin && editing ? (
        <form class="card ops-stack" onSubmit={(ev) => void handleSaveEdit(ev)}>
          <h3 class="section-title">{t(locale, "invites.edit.title", { id: editing.id })}</h3>
          <div class="form-row">
            <label class="field">
              <span class="field-label">{t(locale, "invites.field.label")}</span>
              <input
                class="input"
                type="text"
                value={editDraft.label}
                disabled={busy}
                onInput={(ev) => setEditDraft({ ...editDraft, label: (ev.currentTarget as HTMLInputElement).value })}
              />
            </label>
            <label class="field">
              <span class="field-label">{t(locale, "invites.field.maxUses")}</span>
              <input
                class="input tabular"
                type="number"
                min={0}
                step={1}
                value={editDraft.maxUses}
                disabled={busy}
                onInput={(ev) => setEditDraft({ ...editDraft, maxUses: (ev.currentTarget as HTMLInputElement).value })}
              />
            </label>
          </div>
          <div class="form-row">
            <label class="field">
              <span class="field-label">{t(locale, "invites.field.note")}</span>
              <input
                class="input"
                type="text"
                value={editDraft.note}
                disabled={busy}
                onInput={(ev) => setEditDraft({ ...editDraft, note: (ev.currentTarget as HTMLInputElement).value })}
              />
            </label>
            <label class="field">
              <span class="field-label">{t(locale, "invites.field.expiresAt")}</span>
              <input
                class="input mono"
                type="text"
                placeholder="2027-01-31T23:59:59Z"
                value={editDraft.expiresAt}
                disabled={busy}
                onInput={(ev) => setEditDraft({ ...editDraft, expiresAt: (ev.currentTarget as HTMLInputElement).value })}
              />
            </label>
          </div>
          <div class="form-actions">
            <button type="button" class="btn" disabled={busy} onClick={() => setEditing(null)}>
              {t(locale, "users.action.cancel")}
            </button>
            <button type="submit" class="btn btn-primary btn-inline" disabled={busy}>
              {t(locale, "channels.save")}
            </button>
          </div>
        </form>
      ) : null}

      {isAdmin ? (
        <form class="card ops-stack" onSubmit={(ev) => void handleCreate(ev)}>
          <h3 class="section-title">{t(locale, "invites.create.title")}</h3>
          <div class="form-row">
            <label class="field">
              <span class="field-label">{t(locale, "invites.field.label")}</span>
              <input
                class="input"
                type="text"
                value={createDraft.label}
                disabled={busy}
                placeholder={t(locale, "invites.field.labelPlaceholder")}
                onInput={(ev) => setCreateDraft({ ...createDraft, label: (ev.currentTarget as HTMLInputElement).value })}
              />
            </label>
            <label class="field">
              <span class="field-label">{t(locale, "invites.field.maxUses")}</span>
              <input
                class="input tabular"
                type="number"
                min={0}
                step={1}
                value={createDraft.maxUses}
                disabled={busy}
                onInput={(ev) => setCreateDraft({ ...createDraft, maxUses: (ev.currentTarget as HTMLInputElement).value })}
              />
            </label>
          </div>
          <div class="form-row">
            <label class="field">
              <span class="field-label">{t(locale, "invites.field.note")}</span>
              <input
                class="input"
                type="text"
                value={createDraft.note}
                disabled={busy}
                onInput={(ev) => setCreateDraft({ ...createDraft, note: (ev.currentTarget as HTMLInputElement).value })}
              />
            </label>
            <label class="field">
              <span class="field-label">{t(locale, "invites.field.expiresAt")}</span>
              <input
                class="input mono"
                type="text"
                placeholder="2027-01-31T23:59:59Z"
                value={createDraft.expiresAt}
                disabled={busy}
                onInput={(ev) => setCreateDraft({ ...createDraft, expiresAt: (ev.currentTarget as HTMLInputElement).value })}
              />
            </label>
          </div>
          <div class="form-actions">
            <button type="submit" class="btn btn-primary btn-inline" disabled={busy}>
              {t(locale, "invites.create.submit")}
            </button>
          </div>
        </form>
      ) : null}

      {confirmAction ? (
        <ConfirmDialog
          open={true}
          locale={locale}
          title={
            confirmAction.kind === "revoke"
              ? t(locale, "invites.dialog.revokeTitle", { id: confirmAction.invite.id })
              : t(locale, "invites.dialog.deleteTitle", { id: confirmAction.invite.id })
          }
          description={
            confirmAction.kind === "revoke"
              ? t(locale, "invites.dialog.revokeDesc")
              : t(locale, "invites.dialog.deleteDesc")
          }
          confirmLabel={
            confirmAction.kind === "revoke"
              ? t(locale, "invites.action.revoke")
              : t(locale, "invites.action.delete")
          }
          tone="danger"
          busy={busy}
          onConfirm={() => void handleConfirmAction()}
          onCancel={() => setConfirmAction(null)}
        />
      ) : null}
    </div>
  );
}
