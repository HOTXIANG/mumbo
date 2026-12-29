import { useCallback, useEffect, useState } from "preact/hooks";
import { OpsAPIError, hasRole } from "../../api/client.ts";
import type { OpsAPIClient } from "../../api/client.ts";
import type {
  ACLPermission,
  ACLRule,
  ACLSyncError,
  ACLTargetType,
  AdminRole,
  ChannelACLResponse,
} from "../../api/types.ts";
import type { Locale } from "../../i18n/messages.ts";
import { t } from "../../i18n/messages.ts";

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

interface ChannelACLPanelProps {
  client: OpsAPIClient;
  channelId: string;
  role: AdminRole;
  locale: Locale;
}

function togglePerm(list: ACLPermission[] | undefined, perm: ACLPermission): ACLPermission[] {
  const current = list ?? [];
  return current.includes(perm) ? current.filter((p) => p !== perm) : [...current, perm];
}

export function ChannelACLPanel({ client, channelId, role, locale }: ChannelACLPanelProps) {
  const isAdmin = hasRole(role, "admin");
  const [acl, setACL] = useState<ChannelACLResponse | null>(null);
  const [inheritParent, setInheritParent] = useState(true);
  const [rules, setRules] = useState<ACLRule[]>([]);
  const [previewIdentity, setPreviewIdentity] = useState("");
  const [previewRole, setPreviewRole] = useState("");
  const [loading, setLoading] = useState(false);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [notice, setNotice] = useState<string | null>(null);
  const [syncErrors, setSyncErrors] = useState<ACLSyncError[]>([]);

  const loadACL = useCallback(
    async (opts?: { identity?: string; role?: string }) => {
      setLoading(true);
      setError(null);
      try {
        const res = await client.getChannelACL(channelId, opts);
        setACL(res);
        setInheritParent(res.inherit_parent_acl);
        setRules(res.rules.map((r) => ({ ...r, allow: [...(r.allow ?? [])], deny: [...(r.deny ?? [])] })));
      } catch (err) {
        if (err instanceof OpsAPIError && err.status === 401) return;
        setError(err instanceof OpsAPIError ? `${err.status} (${err.code}): ${err.message}` : t(locale, "acl.error.load"));
      } finally {
        setLoading(false);
      }
    },
    [channelId, client, locale],
  );

  useEffect(() => {
    setNotice(null);
    setSyncErrors([]);
    void loadACL();
  }, [loadACL]);

  const handleAddRule = () => {
    const seq = rules.length + 1;
    setRules([
      ...rules,
      {
        id: `rule-${Date.now()}-${seq}`,
        target_type: "everyone",
        target: "",
        inherit_to_children: true,
        allow: ["enter", "speak"],
        deny: [],
      },
    ]);
  };

  const handleSave = async () => {
    if (!isAdmin || !acl) return;
    setSaving(true);
    setError(null);
    setNotice(null);
    setSyncErrors([]);
    try {
      const cleanedRules: ACLRule[] = rules.map((r) => ({
        id: r.id.trim() || `rule-${Date.now()}`,
        target_type: r.target_type,
        target: r.target_type === "everyone" ? undefined : r.target?.trim() || "",
        inherit_to_children: r.inherit_to_children,
        allow: r.allow && r.allow.length > 0 ? r.allow : undefined,
        deny: r.deny && r.deny.length > 0 ? r.deny : undefined,
      }));
      const res = await client.putChannelACL(
        channelId,
        {
          inherit_parent_acl: inheritParent,
          rules: cleanedRules,
          version: acl.version,
        },
        acl.version,
      );
      setACL(res);
      setInheritParent(res.inherit_parent_acl);
      setRules(res.rules.map((r) => ({ ...r, allow: [...(r.allow ?? [])], deny: [...(r.deny ?? [])] })));
      setSyncErrors(res.sync_errors ?? []);
      setNotice(
        t(locale, "acl.notice.saved", {
          version: res.version,
          synced: res.synced_participants,
        }),
      );
    } catch (err) {
      if (err instanceof OpsAPIError && err.status === 409) {
        setError(t(locale, "acl.error.conflict"));
      } else {
        setError(err instanceof OpsAPIError ? `${err.status} (${err.code}): ${err.message}` : t(locale, "acl.error.save"));
      }
    } finally {
      setSaving(false);
    }
  };

  return (
    <div class="subpanel ops-stack">
      <div class="section-header">
        <div>
          <h4 class="section-title">{t(locale, "acl.title")}</h4>
          <p class="muted-note">{t(locale, "acl.subtitle")}</p>
        </div>
        {acl ? <span class="badge badge-neutral mono">v{acl.version}</span> : null}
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
      {syncErrors.length > 0 ? (
        <div class="callout callout-warn" role="alert">
          <span>{t(locale, "acl.syncErrors", { count: syncErrors.length })}</span>
        </div>
      ) : null}

      <div class="inline-actions">
        <input
          class="input input-compact"
          type="text"
          placeholder={t(locale, "acl.preview.identity")}
          value={previewIdentity}
          onInput={(ev) => setPreviewIdentity((ev.currentTarget as HTMLInputElement).value)}
        />
        <input
          class="input input-compact"
          type="text"
          placeholder={t(locale, "acl.preview.role")}
          value={previewRole}
          onInput={(ev) => setPreviewRole((ev.currentTarget as HTMLInputElement).value)}
        />
        <button
          type="button"
          class="btn btn-compact"
          disabled={loading}
          onClick={() => void loadACL({ identity: previewIdentity, role: previewRole })}
        >
          {t(locale, "acl.preview.run")}
        </button>
      </div>

      {acl ? (
        <div class="badge-group">
          {ALL_PERMISSIONS.map((perm) => (
            <span
              key={perm}
              class={acl.effective_summary[perm] ? "badge badge-ok mono" : "badge badge-neutral mono"}
            >
              {perm}: {acl.effective_summary[perm] ? "allow" : "deny"}
            </span>
          ))}
        </div>
      ) : null}

      {acl && acl.inherited_rules.length > 0 ? (
        <div class="table-wrap">
          <div class="posture-item-label">{t(locale, "acl.inherited.title")}</div>
          <table class="data-table">
            <thead>
              <tr>
                <th>{t(locale, "acl.col.source")}</th>
                <th>{t(locale, "acl.col.target")}</th>
                <th>{t(locale, "acl.col.allow")}</th>
                <th>{t(locale, "acl.col.deny")}</th>
              </tr>
            </thead>
            <tbody>
              {acl.inherited_rules.map((item) => (
                <tr key={`${item.source_channel_id}-${item.rule.id}`}>
                  <td class="mono">{item.source_channel_id}</td>
                  <td class="mono">
                    {item.rule.target_type}
                    {item.rule.target ? `:${item.rule.target}` : ""}
                  </td>
                  <td class="mono">{(item.rule.allow ?? []).join(", ") || "—"}</td>
                  <td class="mono">{(item.rule.deny ?? []).join(", ") || "—"}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      ) : null}

      <label class="checkbox-inline">
        <input
          type="checkbox"
          checked={inheritParent}
          disabled={!isAdmin || saving}
          onChange={(ev) => setInheritParent((ev.currentTarget as HTMLInputElement).checked)}
        />
        <span>{t(locale, "acl.inheritParent")}</span>
      </label>

      {rules.length === 0 ? (
        <p class="muted-note">{t(locale, "acl.empty")}</p>
      ) : (
        <div class="ops-stack">
          {rules.map((rule, idx) => (
            <div key={rule.id} class="card acl-rule-card ops-stack">
              <div class="inline-actions">
                <select
                  class="select select-compact"
                  value={rule.target_type}
                  disabled={!isAdmin || saving}
                  onChange={(ev) => {
                    const nextType = (ev.currentTarget as HTMLSelectElement).value as ACLTargetType;
                    setRules(rules.map((r, i) => (i === idx ? { ...r, target_type: nextType } : r)));
                  }}
                >
                  <option value="everyone">everyone</option>
                  <option value="role">role</option>
                  <option value="identity">identity</option>
                </select>
                {rule.target_type !== "everyone" ? (
                  <input
                    class="input input-compact mono"
                    type="text"
                    placeholder={rule.target_type === "role" ? "moderator" : "alice"}
                    value={rule.target ?? ""}
                    disabled={!isAdmin || saving}
                    onInput={(ev) => {
                      const nextTarget = (ev.currentTarget as HTMLInputElement).value;
                      setRules(rules.map((r, i) => (i === idx ? { ...r, target: nextTarget } : r)));
                    }}
                  />
                ) : null}
                <label class="checkbox-inline">
                  <input
                    type="checkbox"
                    checked={rule.inherit_to_children}
                    disabled={!isAdmin || saving}
                    onChange={(ev) => {
                      const nextInherit = (ev.currentTarget as HTMLInputElement).checked;
                      setRules(rules.map((r, i) => (i === idx ? { ...r, inherit_to_children: nextInherit } : r)));
                    }}
                  />
                  <span>{t(locale, "acl.rule.inherit")}</span>
                </label>
                {isAdmin ? (
                  <button
                    type="button"
                    class="btn btn-compact btn-danger-outline"
                    disabled={saving}
                    onClick={() => setRules(rules.filter((_, i) => i !== idx))}
                  >
                    {t(locale, "acl.rule.remove")}
                  </button>
                ) : null}
              </div>
              <div class="perm-matrix">
                <div class="muted-note">{t(locale, "acl.col.allow")}:</div>
                <div class="badge-group">
                  {ALL_PERMISSIONS.map((perm) => (
                    <label key={`a-${perm}`} class="checkbox-inline mono">
                      <input
                        type="checkbox"
                        checked={(rule.allow ?? []).includes(perm)}
                        disabled={!isAdmin || saving}
                        onChange={() =>
                          setRules(
                            rules.map((r, i) =>
                              i === idx ? { ...r, allow: togglePerm(r.allow, perm) } : r,
                            ),
                          )
                        }
                      />
                      <span>{perm}</span>
                    </label>
                  ))}
                </div>
                <div class="muted-note">{t(locale, "acl.col.deny")}:</div>
                <div class="badge-group">
                  {ALL_PERMISSIONS.map((perm) => (
                    <label key={`d-${perm}`} class="checkbox-inline mono">
                      <input
                        type="checkbox"
                        checked={(rule.deny ?? []).includes(perm)}
                        disabled={!isAdmin || saving}
                        onChange={() =>
                          setRules(
                            rules.map((r, i) =>
                              i === idx ? { ...r, deny: togglePerm(r.deny, perm) } : r,
                            ),
                          )
                        }
                      />
                      <span>{perm}</span>
                    </label>
                  ))}
                </div>
              </div>
            </div>
          ))}
        </div>
      )}

      {isAdmin ? (
        <div class="form-actions">
          <button type="button" class="btn btn-compact" disabled={saving} onClick={handleAddRule}>
            {t(locale, "acl.rule.add")}
          </button>
          <button type="button" class="btn btn-primary btn-compact" disabled={saving || !acl} onClick={() => void handleSave()}>
            {saving ? t(locale, "channels.saving") : t(locale, "acl.save")}
          </button>
        </div>
      ) : null}
    </div>
  );
}
