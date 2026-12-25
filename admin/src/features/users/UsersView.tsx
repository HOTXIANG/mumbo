import { useCallback, useEffect, useState } from "preact/hooks";
import { OpsAPIError, hasRole } from "../../api/client.ts";
import type { OpsAPIClient } from "../../api/client.ts";
import type {
  AdminRole,
  RBACRole,
  RegisteredUser,
  RegisteredUserStatus,
} from "../../api/types.ts";
import { ConfirmDialog } from "../../components/ConfirmDialog.tsx";
import type { Locale } from "../../i18n/messages.ts";
import { t } from "../../i18n/messages.ts";

interface UsersViewProps {
  client: OpsAPIClient;
  role: AdminRole;
  locale: Locale;
}

function formatDate(iso: string): string {
  const d = new Date(iso);
  return Number.isNaN(d.getTime()) ? iso : d.toISOString().replace("T", " ").slice(0, 19) + "Z";
}

export function UsersView({ client, role, locale }: UsersViewProps) {
  const isAdmin = hasRole(role, "admin");
  const canModerate = hasRole(role, "moderator");

  const [users, setUsers] = useState<RegisteredUser[]>([]);
  const [total, setTotal] = useState(0);
  const [roles, setRoles] = useState<RBACRole[]>([]);
  const [search, setSearch] = useState("");
  const [roleFilter, setRoleFilter] = useState("");
  const [statusFilter, setStatusFilter] = useState<RegisteredUserStatus | "">("");
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<{ message: string; isConflict?: boolean } | null>(null);
  const [notice, setNotice] = useState<string | null>(null);

  // Create form
  const [newIdentity, setNewIdentity] = useState("");
  const [newDisplayName, setNewDisplayName] = useState("");
  const [newRole, setNewRole] = useState("member");
  const [submitting, setSubmitting] = useState(false);

  // Edit state
  const [editingUser, setEditingUser] = useState<RegisteredUser | null>(null);
  const [editDisplayName, setEditDisplayName] = useState("");
  const [editRoles, setEditRoles] = useState<string[]>([]);

  // Confirm delete dialog
  const [deleteTarget, setDeleteTarget] = useState<RegisteredUser | null>(null);
  const [bioResetTarget, setBioResetTarget] = useState<RegisteredUser | null>(null);

  const loadData = useCallback(async () => {
    setLoading(true);
    try {
      const [userRes, roleRes] = await Promise.all([
        client.listUsers({
          q: search || undefined,
          role: roleFilter || undefined,
          status: statusFilter || undefined,
        }),
        client.listRoles(),
      ]);
      setUsers(userRes.users);
      setTotal(userRes.total);
      setRoles(roleRes.roles);
      setError(null);
    } catch (err) {
      if (err instanceof OpsAPIError) {
        setError({ message: err.message, isConflict: err.status === 409 });
      } else {
        setError({ message: t(locale, "app.offlineBanner") });
      }
    } finally {
      setLoading(false);
    }
  }, [client, locale, roleFilter, search, statusFilter]);

  useEffect(() => {
    void loadData();
  }, [loadData]);

  const handleCreate = async (ev: Event) => {
    ev.preventDefault();
    if (!isAdmin || !newIdentity.trim()) return;
    setSubmitting(true);
    setError(null);
    try {
      const created = await client.createUser({
        identity: newIdentity.trim(),
        display_name: newDisplayName.trim() || undefined,
        roles: [newRole],
      });
      setNotice(t(locale, "users.notice.created", { identity: created.identity }));
      setNewIdentity("");
      setNewDisplayName("");
      setNewRole("member");
      await loadData();
    } catch (err) {
      if (err instanceof OpsAPIError) {
        setError({ message: err.message, isConflict: err.status === 409 });
      } else {
        setError({ message: t(locale, "app.offlineBanner") });
      }
    } finally {
      setSubmitting(false);
    }
  };

  const beginEdit = (u: RegisteredUser) => {
    setEditingUser(u);
    setEditDisplayName(u.display_name);
    setEditRoles([...u.roles]);
    setError(null);
  };

  const toggleEditRole = (roleId: string) => {
    setEditRoles((prev) =>
      prev.includes(roleId) ? prev.filter((r) => r !== roleId) : [...prev, roleId],
    );
  };

  const handleSaveEdit = async (ev: Event) => {
    ev.preventDefault();
    if (!isAdmin || !editingUser || editRoles.length === 0) return;
    setSubmitting(true);
    setError(null);
    try {
      const updated = await client.updateUser(
        editingUser.id,
        {
          display_name: editDisplayName.trim(),
          roles: editRoles,
        },
        editingUser.version,
      );
      setNotice(
        t(locale, "users.notice.updated", {
          identity: updated.identity,
          synced: updated.synced_rooms,
        }),
      );
      setEditingUser(null);
      await loadData();
    } catch (err) {
      if (err instanceof OpsAPIError) {
        setError({ message: err.message, isConflict: err.status === 409 });
      } else {
        setError({ message: t(locale, "app.offlineBanner") });
      }
    } finally {
      setSubmitting(false);
    }
  };

  const handleToggleStatus = async (u: RegisteredUser) => {
    if (!isAdmin) return;
    const nextStatus: RegisteredUserStatus = u.status === "active" ? "deactivated" : "active";
    setSubmitting(true);
    setError(null);
    try {
      const res = await client.updateUser(
        u.id,
        { status: nextStatus },
        u.version,
      );
      setNotice(
        nextStatus === "deactivated"
          ? t(locale, "users.notice.deactivated", {
              identity: res.identity,
              revoked: res.revoked_sessions,
              disconnected: res.disconnected_rooms.length,
            })
          : t(locale, "users.notice.reactivated", { identity: res.identity }),
      );
      await loadData();
    } catch (err) {
      if (err instanceof OpsAPIError) {
        setError({ message: err.message, isConflict: err.status === 409 });
      } else {
        setError({ message: t(locale, "app.offlineBanner") });
      }
    } finally {
      setSubmitting(false);
    }
  };

  const handleConfirmBioReset = async (reason?: string) => {
    if (!canModerate || !bioResetTarget) return;
    setSubmitting(true);
    setError(null);
    try {
      const res = await client.resetUserBio(bioResetTarget.id, reason ? { reason } : undefined);
      setNotice(
        t(locale, res.had_bio ? "users.notice.bioResetHadBio" : "users.notice.bioResetEmpty", {
          identity: bioResetTarget.identity,
        }),
      );
      setBioResetTarget(null);
    } catch (err) {
      if (err instanceof OpsAPIError) {
        setError({ message: err.message, isConflict: err.status === 409 });
      } else {
        setError({ message: t(locale, "app.offlineBanner") });
      }
      setBioResetTarget(null);
    } finally {
      setSubmitting(false);
    }
  };

  const handleConfirmDelete = async (reason: string) => {
    if (!deleteTarget) return;
    setSubmitting(true);
    setError(null);
    try {
      const res = await client.deleteUser(deleteTarget.id, deleteTarget.version, reason);
      setNotice(
        t(locale, "users.notice.deleted", {
          identity: res.identity,
          revoked: res.revoked_sessions,
          disconnected: res.disconnected_rooms.length,
        }),
      );
      setDeleteTarget(null);
      await loadData();
    } catch (err) {
      if (err instanceof OpsAPIError) {
        setError({ message: err.message, isConflict: err.status === 409 });
      } else {
        setError({ message: t(locale, "app.offlineBanner") });
      }
      setDeleteTarget(null);
    } finally {
      setSubmitting(false);
    }
  };

  return (
    <section class="stack">
      <div class="section-header">
        <div>
          <h2>{t(locale, "users.title")}</h2>
          <p class="muted">{t(locale, "users.subtitle", { total })}</p>
        </div>
        <button type="button" class="btn" onClick={() => void loadData()} disabled={loading}>
          {loading ? t(locale, "app.refreshing") : t(locale, "app.refresh")}
        </button>
      </div>

      {error && (
        <div class="callout callout-error" role="alert">
          <span>
            {error.isConflict ? t(locale, "users.error.conflict") : error.message}
          </span>
        </div>
      )}

      {notice && (
        <div class="callout callout-ok" role="status">
          <span>{notice}</span>
        </div>
      )}

      <div class="card">
        <div class="toolbar">
          <input
            type="search"
            class="input"
            placeholder={t(locale, "users.filter.searchPlaceholder")}
            value={search}
            onInput={(e) => setSearch((e.target as HTMLInputElement).value)}
          />
          <select
            class="input"
            value={roleFilter}
            onChange={(e) => setRoleFilter((e.target as HTMLSelectElement).value)}
          >
            <option value="">{t(locale, "users.filter.allRoles")}</option>
            {roles.map((r) => (
              <option key={r.id} value={r.id}>
                {r.name} ({r.id})
              </option>
            ))}
          </select>
          <select
            class="input"
            value={statusFilter}
            onChange={(e) =>
              setStatusFilter((e.target as HTMLSelectElement).value as RegisteredUserStatus | "")
            }
          >
            <option value="">{t(locale, "users.filter.allStatuses")}</option>
            <option value="active">{t(locale, "users.status.active")}</option>
            <option value="deactivated">{t(locale, "users.status.deactivated")}</option>
          </select>
        </div>

        <div class="table-wrap">
          <table class="table">
            <thead>
              <tr>
                <th>{t(locale, "users.col.identity")}</th>
                <th>{t(locale, "users.col.displayName")}</th>
                <th>{t(locale, "users.col.roles")}</th>
                <th>{t(locale, "users.col.status")}</th>
                <th>{t(locale, "users.col.updated")}</th>
                {canModerate && <th>{t(locale, "users.col.actions")}</th>}
              </tr>
            </thead>
            <tbody>
              {users.length === 0 ? (
                <tr>
                  <td colSpan={canModerate ? 6 : 5} class="muted">
                    {t(locale, "users.empty")}
                  </td>
                </tr>
              ) : (
                users.map((u) => (
                  <tr key={u.id}>
                    <td>
                      <code>{u.identity}</code>
                      <div class="muted" style={{ fontSize: "0.75rem" }}>
                        {u.id} · v{u.version}
                      </div>
                    </td>
                    <td>{u.display_name}</td>
                    <td>{u.roles.join(", ")}</td>
                    <td>
                      <span
                        class={`badge ${u.status === "active" ? "badge-ok" : "badge-warn"}`}
                      >
                        {t(locale, u.status === "active" ? "users.status.active" : "users.status.deactivated")}
                      </span>
                    </td>
                    <td>{formatDate(u.updated_at)}</td>
                    {canModerate && (
                      <td>
                        <div class="btn-group">
                          <button
                            type="button"
                            class="btn btn-sm"
                            onClick={() => setBioResetTarget(u)}
                            disabled={submitting}
                          >
                            {t(locale, "users.action.resetBio")}
                          </button>
                          {isAdmin && (
                            <>
                              <button
                                type="button"
                                class="btn btn-sm"
                                onClick={() => beginEdit(u)}
                                disabled={submitting}
                              >
                                {t(locale, "users.action.edit")}
                              </button>
                              <button
                                type="button"
                                class="btn btn-sm"
                                onClick={() => void handleToggleStatus(u)}
                                disabled={submitting}
                              >
                                {t(
                                  locale,
                                  u.status === "active"
                                    ? "users.action.deactivate"
                                    : "users.action.reactivate",
                                )}
                              </button>
                              <button
                                type="button"
                                class="btn btn-sm btn-danger"
                                onClick={() => setDeleteTarget(u)}
                                disabled={submitting}
                              >
                                {t(locale, "users.action.delete")}
                              </button>
                            </>
                          )}
                        </div>
                      </td>
                    )}
                  </tr>
                ))
              )}
            </tbody>
          </table>
        </div>
      </div>

      {isAdmin && editingUser && (
        <form class="card stack" onSubmit={(e) => void handleSaveEdit(e)}>
          <h3>{t(locale, "users.edit.title", { identity: editingUser.identity })}</h3>
          <label class="field">
            <span>{t(locale, "users.form.displayName")}</span>
            <input
              type="text"
              class="input"
              required
              value={editDisplayName}
              onInput={(e) => setEditDisplayName((e.target as HTMLInputElement).value)}
            />
          </label>
          <div class="field">
            <span>{t(locale, "users.form.roles")}</span>
            <div class="toolbar">
              {roles.map((r) => (
                <label key={r.id} style={{ display: "inline-flex", gap: "0.35rem", alignItems: "center" }}>
                  <input
                    type="checkbox"
                    checked={editRoles.includes(r.id)}
                    onChange={() => toggleEditRole(r.id)}
                  />
                  <span>
                    {r.name} ({r.rank})
                  </span>
                </label>
              ))}
            </div>
          </div>
          <div class="btn-group">
            <button type="submit" class="btn btn-primary" disabled={submitting || editRoles.length === 0}>
              {t(locale, "users.action.save")}
            </button>
            <button type="button" class="btn" onClick={() => setEditingUser(null)}>
              {t(locale, "users.action.cancel")}
            </button>
          </div>
        </form>
      )}

      {isAdmin && (
        <form class="card stack" onSubmit={(e) => void handleCreate(e)}>
          <h3>{t(locale, "users.create.title")}</h3>
          <div class="toolbar">
            <input
              type="text"
              class="input"
              required
              placeholder={t(locale, "users.form.identityPlaceholder")}
              value={newIdentity}
              onInput={(e) => setNewIdentity((e.target as HTMLInputElement).value)}
            />
            <input
              type="text"
              class="input"
              placeholder={t(locale, "users.form.displayNamePlaceholder")}
              value={newDisplayName}
              onInput={(e) => setNewDisplayName((e.target as HTMLInputElement).value)}
            />
            <select
              class="input"
              value={newRole}
              onChange={(e) => setNewRole((e.target as HTMLSelectElement).value)}
            >
              {roles.map((r) => (
                <option key={r.id} value={r.id}>
                  {r.name} ({r.id})
                </option>
              ))}
            </select>
            <button type="submit" class="btn btn-primary" disabled={submitting || !newIdentity.trim()}>
              {t(locale, "users.create.submit")}
            </button>
          </div>
        </form>
      )}

      {bioResetTarget && (
        <ConfirmDialog
          open={true}
          locale={locale}
          title={t(locale, "users.dialog.resetBioTitle", { identity: bioResetTarget.identity })}
          description={t(locale, "users.dialog.resetBioDesc", { identity: bioResetTarget.identity })}
          confirmLabel={t(locale, "users.action.resetBio")}
          cancelLabel={t(locale, "users.action.cancel")}
          tone="danger"
          showReason={true}
          reasonLabel={t(locale, "users.dialog.reasonLabel")}
          reasonPlaceholder={t(locale, "users.dialog.reasonPlaceholder")}
          busy={submitting}
          onConfirm={(reason) => void handleConfirmBioReset(reason)}
          onCancel={() => setBioResetTarget(null)}
        />
      )}

      {deleteTarget && (
        <ConfirmDialog
          open={true}
          locale={locale}
          title={t(locale, "users.dialog.deleteTitle", { identity: deleteTarget.identity })}
          description={t(locale, "users.dialog.deleteDesc", { identity: deleteTarget.identity })}
          confirmLabel={t(locale, "users.action.delete")}
          cancelLabel={t(locale, "users.action.cancel")}
          tone="danger"
          showReason={true}
          reasonLabel={t(locale, "users.dialog.reasonLabel")}
          reasonPlaceholder={t(locale, "users.dialog.reasonPlaceholder")}
          busy={submitting}
          onConfirm={(reason) => void handleConfirmDelete(reason)}
          onCancel={() => setDeleteTarget(null)}
        />
      )}
    </section>
  );
}
