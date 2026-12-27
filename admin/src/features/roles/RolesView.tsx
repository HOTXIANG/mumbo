import { useCallback, useEffect, useState } from "preact/hooks";
import { OpsAPIError, hasRole } from "../../api/client.ts";
import type { OpsAPIClient } from "../../api/client.ts";
import type {
  ACLPermission,
  AdminRole,
  Channel,
  ChannelRoleOverride,
  ChannelRoleOverridesResponse,
  RBACRole,
} from "../../api/types.ts";
import { ConfirmDialog } from "../../components/ConfirmDialog.tsx";
import type { Locale } from "../../i18n/messages.ts";
import { t } from "../../i18n/messages.ts";

interface RolesViewProps {
  client: OpsAPIClient;
  role: AdminRole;
  locale: Locale;
}

const ALL_PERMISSIONS: ReadonlyArray<ACLPermission> = [
  "traverse",
  "enter",
  "speak",
  "text_message",
  "screen_share",
  "screen_share_audio",
  "camera",
  "write_acl",
  "manage_messages",
  "create_invite",
];

export function RolesView({ client, role, locale }: RolesViewProps) {
  const isAdmin = hasRole(role, "admin");

  const [roles, setRoles] = useState<RBACRole[]>([]);
  const [channels, setChannels] = useState<Channel[]>([]);
  const [selectedChannelId, setSelectedChannelId] = useState("");
  const [channelOverrides, setChannelOverrides] = useState<ChannelRoleOverridesResponse | null>(null);
  const [loading, setLoading] = useState(true);
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState<{ message: string; isConflict?: boolean } | null>(null);
  const [notice, setNotice] = useState<string | null>(null);

  // Create custom role form
  const [newRoleId, setNewRoleId] = useState("");
  const [newRoleName, setNewRoleName] = useState("");
  const [newRoleDesc, setNewRoleDesc] = useState("");
  const [newRoleRank, setNewRoleRank] = useState(50);
  const [newRoleAllow, setNewRoleAllow] = useState<ACLPermission[]>(["traverse", "enter", "speak", "text_message"]);
  const [deleteTarget, setDeleteTarget] = useState<RBACRole | null>(null);

  // Add per-channel override form
  const [ovRoleId, setOvRoleId] = useState("member");
  const [ovInherit, setOvInherit] = useState(true);
  const [ovAllow, setOvAllow] = useState<ACLPermission[]>([]);
  const [ovDeny, setOvDeny] = useState<ACLPermission[]>([]);

  const loadBase = useCallback(async () => {
    setLoading(true);
    try {
      const [roleRes, chRes] = await Promise.all([
        client.listRoles(),
        client.listChannels(),
      ]);
      setRoles(roleRes.roles);
      setChannels(chRes.channels);
      const firstId = chRes.channels[0]?.id ?? "";
      setSelectedChannelId((prev) => prev || firstId);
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
  }, [client, locale]);

  useEffect(() => {
    void loadBase();
  }, [loadBase]);

  const loadOverrides = useCallback(
    async (channelId: string) => {
      if (!channelId) return;
      try {
        const res = await client.getChannelRoleOverrides(channelId);
        setChannelOverrides(res);
      } catch (err) {
        if (err instanceof OpsAPIError) {
          setError({ message: err.message, isConflict: err.status === 409 });
        }
      }
    },
    [client],
  );

  useEffect(() => {
    if (selectedChannelId) {
      void loadOverrides(selectedChannelId);
    }
  }, [loadOverrides, selectedChannelId]);

  const togglePerm = (list: ACLPermission[], perm: ACLPermission, setter: (next: ACLPermission[]) => void) => {
    setter(list.includes(perm) ? list.filter((p) => p !== perm) : [...list, perm]);
  };

  const handleCreateRole = async (ev: Event) => {
    ev.preventDefault();
    if (!isAdmin || !newRoleId.trim() || !newRoleName.trim()) return;
    setSubmitting(true);
    setError(null);
    try {
      const created = await client.createRole({
        id: newRoleId.trim().toLowerCase(),
        name: newRoleName.trim(),
        description: newRoleDesc.trim() || undefined,
        rank: newRoleRank,
        allow: newRoleAllow,
      });
      setNotice(t(locale, "roles.notice.created", { id: created.id }));
      setNewRoleId("");
      setNewRoleName("");
      setNewRoleDesc("");
      setNewRoleRank(50);
      await loadBase();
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

  const handleConfirmDeleteRole = async () => {
    if (!deleteTarget) return;
    setSubmitting(true);
    setError(null);
    try {
      const res = await client.deleteRole(deleteTarget.id, deleteTarget.version);
      setNotice(t(locale, "roles.notice.deleted", { id: res.role_id, synced: res.synced_participants }));
      setDeleteTarget(null);
      await loadBase();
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

  const handleSaveChannelOverride = async (ev: Event) => {
    ev.preventDefault();
    if (!isAdmin || !selectedChannelId || (ovAllow.length === 0 && ovDeny.length === 0)) return;
    setSubmitting(true);
    setError(null);
    try {
      const existing = channelOverrides?.overrides ?? [];
      const nextOverrides: ChannelRoleOverride[] = [
        ...existing.filter((o) => o.role_id !== ovRoleId),
        {
          role_id: ovRoleId,
          inherit_to_children: ovInherit,
          allow: ovAllow,
          deny: ovDeny,
        },
      ];
      const res = await client.putChannelRoleOverrides(
        selectedChannelId,
        {
          inherit_parent: channelOverrides?.inherit_parent ?? true,
          overrides: nextOverrides,
        },
        channelOverrides && channelOverrides.version > 0 ? channelOverrides.version : undefined,
      );
      setChannelOverrides(res);
      setOvAllow([]);
      setOvDeny([]);
      setNotice(
        t(locale, "roles.notice.overridesSaved", {
          channel: selectedChannelId,
          synced: res.synced_participants,
        }),
      );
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

  const handleRemoveChannelOverride = async (roleId: string) => {
    if (!isAdmin || !selectedChannelId || !channelOverrides) return;
    setSubmitting(true);
    setError(null);
    try {
      const nextOverrides = channelOverrides.overrides.filter((o) => o.role_id !== roleId);
      const res = await client.putChannelRoleOverrides(
        selectedChannelId,
        {
          inherit_parent: channelOverrides.inherit_parent,
          overrides: nextOverrides,
        },
        channelOverrides.version > 0 ? channelOverrides.version : undefined,
      );
      setChannelOverrides(res);
      setNotice(
        t(locale, "roles.notice.overridesSaved", {
          channel: selectedChannelId,
          synced: res.synced_participants,
        }),
      );
    } catch (err) {
      if (err instanceof OpsAPIError) {
        setError({ message: err.message, isConflict: err.status === 409 });
      }
    } finally {
      setSubmitting(false);
    }
  };

  return (
    <section class="stack">
      <div class="section-header">
        <div>
          <h2>{t(locale, "roles.title")}</h2>
          <p class="muted">{t(locale, "roles.subtitle")}</p>
        </div>
        <button type="button" class="btn" onClick={() => void loadBase()} disabled={loading}>
          {loading ? t(locale, "app.refreshing") : t(locale, "app.refresh")}
        </button>
      </div>

      {error && (
        <div class="callout callout-error" role="alert">
          <span>{error.isConflict ? t(locale, "roles.error.conflict") : error.message}</span>
        </div>
      )}

      {notice && (
        <div class="callout callout-ok" role="status">
          <span>{notice}</span>
        </div>
      )}

      <div class="card">
        <h3>{t(locale, "roles.hierarchy.title")}</h3>
        <div class="table-wrap">
          <table class="table">
            <thead>
              <tr>
                <th>{t(locale, "roles.col.role")}</th>
                <th>{t(locale, "roles.col.rank")}</th>
                <th>{t(locale, "roles.col.type")}</th>
                <th>{t(locale, "roles.col.allow")}</th>
                <th>{t(locale, "roles.col.deny")}</th>
                {isAdmin && <th>{t(locale, "roles.col.actions")}</th>}
              </tr>
            </thead>
            <tbody>
              {roles.map((r) => (
                <tr key={r.id}>
                  <td>
                    <strong>{r.name}</strong> <code>({r.id})</code>
                    {r.description && (
                      <div class="muted" style={{ fontSize: "0.75rem" }}>
                        {r.description}
                      </div>
                    )}
                  </td>
                  <td>{r.rank}</td>
                  <td>
                    <span class={`badge ${r.is_system ? "badge-ok" : ""}`}>
                      {t(locale, r.is_system ? "roles.type.system" : "roles.type.custom")}
                    </span>
                  </td>
                  <td>{(r.allow ?? []).join(", ") || "—"}</td>
                  <td>{(r.deny ?? []).join(", ") || "—"}</td>
                  {isAdmin && (
                    <td>
                      {!r.is_system ? (
                        <button
                          type="button"
                          class="btn btn-sm btn-danger"
                          onClick={() => setDeleteTarget(r)}
                          disabled={submitting}
                        >
                          {t(locale, "roles.action.delete")}
                        </button>
                      ) : (
                        <span class="muted">{t(locale, "roles.type.protected")}</span>
                      )}
                    </td>
                  )}
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      </div>

      {isAdmin && (
        <form class="card stack" onSubmit={(e) => void handleCreateRole(e)}>
          <h3>{t(locale, "roles.create.title")}</h3>
          <div class="toolbar">
            <input
              type="text"
              class="input"
              required
              placeholder={t(locale, "roles.form.idPlaceholder")}
              value={newRoleId}
              onInput={(e) => setNewRoleId((e.target as HTMLInputElement).value)}
            />
            <input
              type="text"
              class="input"
              required
              placeholder={t(locale, "roles.form.namePlaceholder")}
              value={newRoleName}
              onInput={(e) => setNewRoleName((e.target as HTMLInputElement).value)}
            />
            <input
              type="number"
              class="input"
              min={1}
              max={99}
              value={newRoleRank}
              onInput={(e) => setNewRoleRank(Number((e.target as HTMLInputElement).value) || 1)}
            />
            <input
              type="text"
              class="input"
              placeholder={t(locale, "roles.form.descPlaceholder")}
              value={newRoleDesc}
              onInput={(e) => setNewRoleDesc((e.target as HTMLInputElement).value)}
            />
          </div>
          <div class="toolbar">
            {ALL_PERMISSIONS.map((perm) => (
              <label key={perm} style={{ display: "inline-flex", gap: "0.35rem", alignItems: "center" }}>
                <input
                  type="checkbox"
                  checked={newRoleAllow.includes(perm)}
                  onChange={() => togglePerm(newRoleAllow, perm, setNewRoleAllow)}
                />
                <span>{perm}</span>
              </label>
            ))}
          </div>
          <div>
            <button type="submit" class="btn btn-primary" disabled={submitting || !newRoleId.trim() || !newRoleName.trim()}>
              {t(locale, "roles.create.submit")}
            </button>
          </div>
        </form>
      )}

      <div class="card stack">
        <div class="toolbar">
          <h3 style={{ margin: 0 }}>{t(locale, "roles.overrides.title")}</h3>
          <select
            class="input"
            value={selectedChannelId}
            onChange={(e) => setSelectedChannelId((e.target as HTMLSelectElement).value)}
          >
            {channels.map((ch) => (
              <option key={ch.id} value={ch.id}>
                {ch.name} ({ch.id})
              </option>
            ))}
          </select>
        </div>

        {channelOverrides && (
          <div class="table-wrap">
            <table class="table">
              <thead>
                <tr>
                  <th>{t(locale, "roles.col.role")}</th>
                  <th>{t(locale, "roles.overrides.inherit")}</th>
                  <th>{t(locale, "roles.col.allow")}</th>
                  <th>{t(locale, "roles.col.deny")}</th>
                  {isAdmin && <th>{t(locale, "roles.col.actions")}</th>}
                </tr>
              </thead>
              <tbody>
                {channelOverrides.overrides.length === 0 ? (
                  <tr>
                    <td colSpan={isAdmin ? 5 : 4} class="muted">
                      {t(locale, "roles.overrides.empty")}
                    </td>
                  </tr>
                ) : (
                  channelOverrides.overrides.map((ov) => (
                    <tr key={ov.role_id}>
                      <td><code>{ov.role_id}</code></td>
                      <td>{ov.inherit_to_children ? "yes" : "no"}</td>
                      <td>{(ov.allow ?? []).join(", ") || "—"}</td>
                      <td>{(ov.deny ?? []).join(", ") || "—"}</td>
                      {isAdmin && (
                        <td>
                          <button
                            type="button"
                            class="btn btn-sm btn-danger"
                            onClick={() => void handleRemoveChannelOverride(ov.role_id)}
                            disabled={submitting}
                          >
                            {t(locale, "roles.action.remove")}
                          </button>
                        </td>
                      )}
                    </tr>
                  ))
                )}
              </tbody>
            </table>
          </div>
        )}

        {isAdmin && selectedChannelId && (
          <form class="stack" onSubmit={(e) => void handleSaveChannelOverride(e)}>
            <div class="toolbar">
              <select
                class="input"
                value={ovRoleId}
                onChange={(e) => setOvRoleId((e.target as HTMLSelectElement).value)}
              >
                {roles.map((r) => (
                  <option key={r.id} value={r.id}>
                    {r.name} ({r.id})
                  </option>
                ))}
              </select>
              <label style={{ display: "inline-flex", gap: "0.35rem", alignItems: "center" }}>
                <input
                  type="checkbox"
                  checked={ovInherit}
                  onChange={(e) => setOvInherit((e.target as HTMLInputElement).checked)}
                />
                <span>{t(locale, "roles.overrides.inheritToChildren")}</span>
              </label>
            </div>
            <div>
              <strong style={{ fontSize: "0.85rem" }}>{t(locale, "roles.col.allow")}:</strong>
              <div class="toolbar">
                {ALL_PERMISSIONS.map((perm) => (
                  <label key={`allow-${perm}`} style={{ display: "inline-flex", gap: "0.35rem", alignItems: "center" }}>
                    <input
                      type="checkbox"
                      checked={ovAllow.includes(perm)}
                      onChange={() => togglePerm(ovAllow, perm, setOvAllow)}
                    />
                    <span>{perm}</span>
                  </label>
                ))}
              </div>
            </div>
            <div>
              <strong style={{ fontSize: "0.85rem" }}>{t(locale, "roles.col.deny")}:</strong>
              <div class="toolbar">
                {ALL_PERMISSIONS.map((perm) => (
                  <label key={`deny-${perm}`} style={{ display: "inline-flex", gap: "0.35rem", alignItems: "center" }}>
                    <input
                      type="checkbox"
                      checked={ovDeny.includes(perm)}
                      onChange={() => togglePerm(ovDeny, perm, setOvDeny)}
                    />
                    <span>{perm}</span>
                  </label>
                ))}
              </div>
            </div>
            <div>
              <button
                type="submit"
                class="btn btn-primary"
                disabled={submitting || (ovAllow.length === 0 && ovDeny.length === 0)}
              >
                {t(locale, "roles.overrides.submit")}
              </button>
            </div>
          </form>
        )}
      </div>

      {deleteTarget && (
        <ConfirmDialog
          open={true}
          locale={locale}
          title={t(locale, "roles.dialog.deleteTitle", { id: deleteTarget.id })}
          description={t(locale, "roles.dialog.deleteDesc", { id: deleteTarget.id })}
          confirmLabel={t(locale, "roles.action.delete")}
          cancelLabel={t(locale, "users.action.cancel")}
          tone="danger"
          showReason={false}
          busy={submitting}
          onConfirm={() => void handleConfirmDeleteRole()}
          onCancel={() => setDeleteTarget(null)}
        />
      )}
    </section>
  );
}
