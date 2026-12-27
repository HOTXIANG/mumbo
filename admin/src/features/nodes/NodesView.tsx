import { useCallback, useEffect, useMemo, useState } from "preact/hooks";
import { OpsAPIError } from "../../api/client.ts";
import type { OpsAPIClient } from "../../api/client.ts";
import type {
  AdminRole,
  MediaNode,
  MediaNodeHealthStatus,
  MediaNodeProbeResponse,
} from "../../api/types.ts";
import { ConfirmDialog } from "../../components/ConfirmDialog.tsx";
import type { Locale } from "../../i18n/messages.ts";
import { t } from "../../i18n/messages.ts";
import { formatAPIErrorMessage } from "../channels/channelModel.ts";
import {
  buildCreateNodePayload,
  buildDeleteNodeOptions,
  buildUpdateNodePayload,
  canManageNodes,
  clearNodeDraftSecrets,
  createNodeDraft,
  getBoundChannelCount,
  getReassignCandidates,
} from "./nodeModel.ts";
import type { DeleteGuardMode, NodeFormDraft } from "./nodeModel.ts";

export interface NodesViewProps {
  client: OpsAPIClient;
  role: AdminRole;
  locale: Locale;
}

const HEALTH_BADGE_CLASS: Record<MediaNodeHealthStatus, string> = {
  healthy: "badge badge-ok",
  degraded: "badge badge-warn",
  unhealthy: "badge badge-danger",
  unknown: "badge badge-neutral",
};

function formatTimestamp(raw?: string): string {
  if (!raw) return "—";
  const dt = new Date(raw);
  if (Number.isNaN(dt.getTime())) return raw;
  return dt.toLocaleString();
}

export function NodesView({ client, role, locale }: NodesViewProps) {
  const [nodes, setNodes] = useState<MediaNode[]>([]);
  const [loading, setLoading] = useState(true);
  const [loadError, setLoadError] = useState<string | null>(null);
  const [notice, setNotice] = useState<{ tone: "ok" | "warn" | "danger"; text: string } | null>(null);

  const [formOpen, setFormOpen] = useState(false);
  const [editingNode, setEditingNode] = useState<MediaNode | null>(null);
  const [draft, setDraft] = useState<NodeFormDraft>(() => createNodeDraft());
  const [formError, setFormError] = useState<string | null>(null);
  const [saving, setSaving] = useState(false);

  const [probingId, setProbingId] = useState<string | null>(null);
  const [probeResults, setProbeResults] = useState<Record<string, MediaNodeProbeResponse>>({});

  const [deleteTarget, setDeleteTarget] = useState<MediaNode | null>(null);
  const [deleteMode, setDeleteMode] = useState<DeleteGuardMode>("reassign");
  const [reassignTo, setReassignTo] = useState("");
  const [deleting, setDeleting] = useState(false);
  const [deleteError, setDeleteError] = useState<string | null>(null);

  const canManage = canManageNodes(role);

  // Scrub write-only credential fields if the view unmounts.
  useEffect(() => {
    return () => {
      setDraft((prev) => clearNodeDraftSecrets(prev));
    };
  }, []);

  const loadNodes = useCallback(async () => {
    setLoading(true);
    setLoadError(null);
    try {
      const res = await client.listMediaNodes();
      setNodes(res.items);
    } catch (err) {
      if (err instanceof OpsAPIError && err.status === 401) {
        return;
      }
      setLoadError(formatAPIErrorMessage(err, t(locale, "nodes.error.load")));
    } finally {
      setLoading(false);
    }
  }, [client, locale]);

  useEffect(() => {
    void loadNodes();
  }, [loadNodes]);

  const summary = useMemo(() => {
    let healthy = 0;
    let issues = 0;
    let boundTotal = 0;
    for (const node of nodes) {
      if (node.health_status === "healthy") healthy += 1;
      if (node.health_status === "degraded" || node.health_status === "unhealthy") issues += 1;
      boundTotal += getBoundChannelCount(node).total;
    }
    return { total: nodes.length, healthy, issues, boundTotal };
  }, [nodes]);

  const closeForm = useCallback(() => {
    setDraft((prev) => clearNodeDraftSecrets(prev));
    setFormOpen(false);
    setEditingNode(null);
    setFormError(null);
  }, []);

  const openCreateForm = () => {
    setEditingNode(null);
    setDraft(createNodeDraft());
    setFormError(null);
    setFormOpen(true);
  };

  const openEditForm = (node: MediaNode) => {
    setEditingNode(node);
    setDraft(createNodeDraft(node));
    setFormError(null);
    setFormOpen(true);
  };

  const handleSubmitForm = async (event: Event) => {
    event.preventDefault();
    if (!canManage) return;

    setFormError(null);
    setNotice(null);

    if (editingNode) {
      const built = buildUpdateNodePayload(editingNode, draft);
      if (!built.ok) {
        setDraft((prev) => clearNodeDraftSecrets(prev));
        setFormError(t(locale, `nodes.validation.${built.error}`));
        return;
      }
      setSaving(true);
      try {
        const updated = await client.updateMediaNode(editingNode.id, built.payload);
        setNodes((prev) => prev.map((n) => (n.id === updated.id ? updated : n)));
        setNotice({
          tone: "ok",
          text: built.secretRotated
            ? t(locale, "nodes.notice.updatedRotated", {
                id: updated.id,
                fields: built.changedFields.join(", "),
              })
            : t(locale, "nodes.notice.updated", {
                id: updated.id,
                fields: built.changedFields.join(", "),
              }),
        });
        closeForm();
      } catch (err) {
        setDraft((prev) => clearNodeDraftSecrets(prev));
        if (err instanceof OpsAPIError && err.status === 401) {
          return;
        }
        setFormError(
          err instanceof OpsAPIError && err.code === "node_in_use"
            ? t(locale, "nodes.error.inUseUpdate")
            : formatAPIErrorMessage(err, t(locale, "nodes.error.update")),
        );
      } finally {
        setDraft((prev) => clearNodeDraftSecrets(prev));
        setSaving(false);
      }
      return;
    }

    const built = buildCreateNodePayload(draft);
    if (!built.ok) {
      setDraft((prev) => clearNodeDraftSecrets(prev));
      setFormError(t(locale, `nodes.validation.${built.error}`));
      return;
    }

    setSaving(true);
    try {
      const created = await client.createMediaNode(built.payload);
      setNodes((prev) => [...prev, created]);
      setNotice({
        tone: "ok",
        text: t(locale, "nodes.notice.created", { id: created.id }),
      });
      closeForm();
    } catch (err) {
      setDraft((prev) => clearNodeDraftSecrets(prev));
      if (err instanceof OpsAPIError && err.status === 401) {
        return;
      }
      setFormError(formatAPIErrorMessage(err, t(locale, "nodes.error.create")));
    } finally {
      setDraft((prev) => clearNodeDraftSecrets(prev));
      setSaving(false);
    }
  };

  const handleProbe = async (node: MediaNode) => {
    if (!canManage || probingId) return;
    setProbingId(node.id);
    setNotice(null);
    try {
      const result = await client.probeMediaNode(node.id);
      setProbeResults((prev) => ({ ...prev, [node.id]: result }));
      setNodes((prev) =>
        prev.map((n) =>
          n.id === node.id
            ? {
                ...n,
                health_status: result.status,
                health_latency_ms: result.latency_ms,
                last_probe_at: result.probed_at,
              }
            : n,
        ),
      );
      setNotice({
        tone: result.status === "healthy" ? "ok" : result.status === "degraded" ? "warn" : "danger",
        text: result.error_message
          ? t(locale, "nodes.notice.probedError", {
              id: node.id,
              status: t(locale, `nodes.health.${result.status}`),
              ms: result.latency_ms,
              error: result.error_message,
            })
          : t(locale, "nodes.notice.probed", {
              id: node.id,
              status: t(locale, `nodes.health.${result.status}`),
              ms: result.latency_ms,
              rooms: result.room_count,
            }),
      });
    } catch (err) {
      if (err instanceof OpsAPIError && err.status === 401) {
        return;
      }
      setNotice({
        tone: "danger",
        text: formatAPIErrorMessage(err, t(locale, "nodes.error.probe")),
      });
    } finally {
      setProbingId(null);
    }
  };

  const openDeleteDialog = (node: MediaNode) => {
    if (node.is_default || !canManage) return;
    const candidates = getReassignCandidates(node, nodes);
    const bound = getBoundChannelCount(node);
    setDeleteTarget(node);
    setDeleteError(null);
    if (bound.total > 0) {
      if (candidates.length > 0) {
        setDeleteMode("reassign");
        setReassignTo(candidates[0].id);
      } else {
        setDeleteMode("force");
        setReassignTo("");
      }
    } else {
      setDeleteMode("none");
      setReassignTo("");
    }
  };

  const closeDeleteDialog = useCallback(() => {
    setDeleteTarget(null);
    setDeleteError(null);
    setReassignTo("");
    setDeleteMode("none");
  }, []);

  const deleteBound = deleteTarget ? getBoundChannelCount(deleteTarget) : { voice: 0, stream: 0, total: 0 };
  const reassignCandidates = useMemo(
    () => (deleteTarget ? getReassignCandidates(deleteTarget, nodes) : []),
    [deleteTarget, nodes],
  );
  const canConfirmDelete =
    deleteTarget !== null &&
    !deleteTarget.is_default &&
    (deleteBound.total === 0 ||
      deleteMode === "force" ||
      (deleteMode === "reassign" && reassignTo.trim().length > 0));

  const handleConfirmDelete = async () => {
    if (!deleteTarget || !canManage) return;
    setDeleteError(null);

    const built = buildDeleteNodeOptions(deleteBound.total > 0 ? deleteMode : "none", reassignTo);
    if (!built.ok) {
      setDeleteError(t(locale, "nodes.delete.selectReassign"));
      return;
    }

    setDeleting(true);
    try {
      const res = await client.deleteMediaNode(deleteTarget.id, built.options);
      if (editingNode?.id === deleteTarget.id) {
        closeForm();
      }
      await loadNodes();
      setNotice({
        tone: "ok",
        text:
          res.reassigned_channels > 0
            ? t(locale, "nodes.notice.deletedReassigned", {
                id: res.node_id,
                count: res.reassigned_channels,
                target: res.reassigned_to || "default",
              })
            : t(locale, "nodes.notice.deleted", { id: res.node_id }),
      });
      closeDeleteDialog();
    } catch (err) {
      if (err instanceof OpsAPIError && err.status === 401) {
        return;
      }
      setDeleteError(formatAPIErrorMessage(err, t(locale, "nodes.error.delete")));
    } finally {
      setDeleting(false);
    }
  };

  return (
    <section class="nodes-page">
      <div class="section-header">
        <div>
          <h2 class="section-title">{t(locale, "nodes.title")}</h2>
          <p class="page-subtitle">{t(locale, "nodes.subtitle")}</p>
        </div>
        <div class="header-actions">
          {!canManage ? (
            <span class="badge badge-neutral">{t(locale, "rbac.readOnlyBadge")}</span>
          ) : (
            <button
              type="button"
              class="btn btn-primary btn-inline"
              onClick={openCreateForm}
              disabled={loading}
            >
              {t(locale, "nodes.action.create")}
            </button>
          )}
          <button
            type="button"
            class="btn btn-compact"
            onClick={() => void loadNodes()}
            disabled={loading}
          >
            {loading ? t(locale, "app.refreshing") : t(locale, "app.refresh")}
          </button>
        </div>
      </div>

      {!canManage ? (
        <div class="callout callout-info" role="status">
          <span>{t(locale, "nodes.readOnlyNotice", { role })}</span>
        </div>
      ) : null}

      {loadError ? (
        <div class="callout callout-danger" role="alert">
          <span>{loadError}</span>
        </div>
      ) : null}

      {notice ? (
        <div class={`callout callout-${notice.tone}`} role="status">
          <span>{notice.text}</span>
          <button type="button" class="btn btn-compact" onClick={() => setNotice(null)}>
            {t(locale, "app.dismiss")}
          </button>
        </div>
      ) : null}

      <div class="kpi-grid">
        <div class="card">
          <div class="card-label">{t(locale, "nodes.kpi.total")}</div>
          <div class="kpi-value tabular">{summary.total}</div>
        </div>
        <div class="card">
          <div class="card-label">{t(locale, "nodes.kpi.healthy")}</div>
          <div class="kpi-value tabular" style={{ color: "var(--ok)" }}>{summary.healthy}</div>
        </div>
        <div class="card">
          <div class="card-label">{t(locale, "nodes.kpi.issues")}</div>
          <div
            class="kpi-value tabular"
            style={{ color: summary.issues > 0 ? "var(--warn)" : "var(--text)" }}
          >
            {summary.issues}
          </div>
        </div>
        <div class="card">
          <div class="card-label">{t(locale, "nodes.kpi.boundChannels")}</div>
          <div class="kpi-value tabular">{summary.boundTotal}</div>
        </div>
      </div>

      {formOpen && canManage ? (
        <article class="card" style={{ marginTop: "16px" }}>
          <div class="detail-header">
            <div>
              <h3 class="detail-title">
                {editingNode
                  ? t(locale, "nodes.form.editTitle", { id: editingNode.id })
                  : t(locale, "nodes.form.createTitle")}
              </h3>
              <p class="page-subtitle">{t(locale, "nodes.form.secretPolicyHint")}</p>
            </div>
            <button type="button" class="btn btn-compact" onClick={closeForm} disabled={saving}>
              {t(locale, "dialog.cancel")}
            </button>
          </div>

          {formError ? (
            <div class="callout callout-danger" role="alert" style={{ marginTop: "12px" }}>
              <span>{formError}</span>
            </div>
          ) : null}

          <form class="channel-form" style={{ marginTop: "12px" }} onSubmit={(e) => void handleSubmitForm(e)}>
            <div class="form-grid">
              <div class="field">
                <label class="field-label" htmlFor="node-id">
                  {t(locale, "nodes.field.id")} {!editingNode ? "*" : ""}
                </label>
                <input
                  id="node-id"
                  class="input mono"
                  type="text"
                  disabled={Boolean(editingNode) || saving}
                  placeholder="edge-voice-eu"
                  value={draft.id}
                  onInput={(e) =>
                    setDraft({ ...draft, id: (e.currentTarget as HTMLInputElement).value })
                  }
                />
              </div>

              <div class="field">
                <label class="field-label" htmlFor="node-name">
                  {t(locale, "nodes.field.name")} *
                </label>
                <input
                  id="node-name"
                  class="input"
                  type="text"
                  maxLength={128}
                  disabled={saving}
                  value={draft.name}
                  onInput={(e) =>
                    setDraft({ ...draft, name: (e.currentTarget as HTMLInputElement).value })
                  }
                />
              </div>

              <div class="field">
                <label class="field-label" htmlFor="node-region">
                  {t(locale, "nodes.field.region")}
                </label>
                <input
                  id="node-region"
                  class="input"
                  type="text"
                  maxLength={64}
                  disabled={saving}
                  placeholder="us-east-1"
                  value={draft.region}
                  onInput={(e) =>
                    setDraft({ ...draft, region: (e.currentTarget as HTMLInputElement).value })
                  }
                />
              </div>

              <div class="field">
                <label class="field-label" htmlFor="node-ws-url">
                  {t(locale, "nodes.field.wsUrl")} *
                </label>
                <input
                  id="node-ws-url"
                  class="input mono"
                  type="text"
                  disabled={saving}
                  placeholder="wss://livekit.example.invalid"
                  value={draft.wsUrl}
                  onInput={(e) =>
                    setDraft({ ...draft, wsUrl: (e.currentTarget as HTMLInputElement).value })
                  }
                />
              </div>

              <div class="field">
                <label class="field-label" htmlFor="node-api-url">
                  {t(locale, "nodes.field.apiUrl")}
                </label>
                <input
                  id="node-api-url"
                  class="input mono"
                  type="text"
                  disabled={saving}
                  placeholder="https://livekit-api.example.invalid"
                  value={draft.apiUrl}
                  onInput={(e) =>
                    setDraft({ ...draft, apiUrl: (e.currentTarget as HTMLInputElement).value })
                  }
                />
              </div>

              <div class="field">
                <label class="field-label" htmlFor="node-whip-url">
                  {t(locale, "nodes.field.publicWhipUrl")}
                </label>
                <input
                  id="node-whip-url"
                  class="input mono"
                  type="text"
                  disabled={saving}
                  placeholder="https://whip.example.invalid/w"
                  value={draft.publicWhipUrl}
                  onInput={(e) =>
                    setDraft({ ...draft, publicWhipUrl: (e.currentTarget as HTMLInputElement).value })
                  }
                />
              </div>

              <div class="field">
                <label class="field-label" htmlFor="node-api-key">
                  {t(locale, "nodes.field.apiKey")} {!editingNode ? "*" : ""}
                </label>
                <input
                  id="node-api-key"
                  class="input mono"
                  type="text"
                  autoComplete="off"
                  disabled={saving}
                  placeholder={
                    editingNode
                      ? t(locale, "nodes.field.apiKeyEditPlaceholder")
                      : t(locale, "nodes.field.apiKeyCreatePlaceholder")
                  }
                  value={draft.apiKey}
                  onInput={(e) =>
                    setDraft({ ...draft, apiKey: (e.currentTarget as HTMLInputElement).value })
                  }
                />
                {editingNode?.api_key_hint ? (
                  <span class="field-hint mono">
                    {t(locale, "nodes.field.currentKeyHint", { hint: editingNode.api_key_hint })}
                  </span>
                ) : null}
              </div>

              <div class="field">
                <label class="field-label" htmlFor="node-api-secret">
                  {t(locale, "nodes.field.apiSecret")} {!editingNode ? "*" : ""}
                </label>
                <input
                  id="node-api-secret"
                  class="input mono"
                  type="password"
                  autoComplete="new-password"
                  disabled={saving}
                  placeholder={
                    editingNode
                      ? t(locale, "nodes.field.apiSecretEditPlaceholder")
                      : t(locale, "nodes.field.apiSecretCreatePlaceholder")
                  }
                  value={draft.apiSecret}
                  onInput={(e) =>
                    setDraft({ ...draft, apiSecret: (e.currentTarget as HTMLInputElement).value })
                  }
                />
                <span class="field-hint">
                  {editingNode
                    ? t(locale, editingNode.has_api_secret ? "nodes.field.secretConfigured" : "nodes.field.secretMissing")
                    : t(locale, "nodes.field.secretWriteOnly")}
                </span>
              </div>

              <div class="field">
                <label class="field-label" htmlFor="node-priority">
                  {t(locale, "nodes.field.priority")}
                </label>
                <input
                  id="node-priority"
                  class="input tabular"
                  type="number"
                  step={1}
                  disabled={saving}
                  value={draft.priority}
                  onInput={(e) =>
                    setDraft({ ...draft, priority: (e.currentTarget as HTMLInputElement).value })
                  }
                />
              </div>

              <div class="field">
                <label class="field-label" htmlFor="node-max-rooms">
                  {t(locale, "nodes.field.maxRooms")}
                </label>
                <input
                  id="node-max-rooms"
                  class="input tabular"
                  type="number"
                  min={0}
                  step={1}
                  disabled={saving}
                  value={draft.maxRooms}
                  onInput={(e) =>
                    setDraft({ ...draft, maxRooms: (e.currentTarget as HTMLInputElement).value })
                  }
                />
              </div>
            </div>

            <div class="badge-group" style={{ marginTop: "6px" }}>
              <label class="checkbox-inline">
                <input
                  type="checkbox"
                  checked={draft.capVoice}
                  disabled={saving}
                  onChange={(e) =>
                    setDraft({ ...draft, capVoice: (e.currentTarget as HTMLInputElement).checked })
                  }
                />
                <span>{t(locale, "nodes.cap.voice")}</span>
              </label>
              <label class="checkbox-inline">
                <input
                  type="checkbox"
                  checked={draft.capStream}
                  disabled={saving}
                  onChange={(e) =>
                    setDraft({ ...draft, capStream: (e.currentTarget as HTMLInputElement).checked })
                  }
                />
                <span>{t(locale, "nodes.cap.stream")}</span>
              </label>
              <label class="checkbox-inline">
                <input
                  type="checkbox"
                  checked={draft.enabled}
                  disabled={saving || Boolean(editingNode?.is_default)}
                  onChange={(e) =>
                    setDraft({ ...draft, enabled: (e.currentTarget as HTMLInputElement).checked })
                  }
                />
                <span>{t(locale, "nodes.field.enabled")}</span>
              </label>
            </div>

            {editingNode?.is_default ? (
              <p class="field-hint">{t(locale, "nodes.defaultProtectedHint")}</p>
            ) : null}

            <div class="form-actions">
              <button type="button" class="btn" disabled={saving} onClick={closeForm}>
                {t(locale, "dialog.cancel")}
              </button>
              <button type="submit" class="btn btn-primary btn-inline" disabled={saving}>
                {saving
                  ? t(locale, "channels.saving")
                  : editingNode
                    ? t(locale, "nodes.form.saveUpdate")
                    : t(locale, "nodes.form.saveCreate")}
              </button>
            </div>
          </form>
        </article>
      ) : null}

      <article class="card" style={{ marginTop: "16px" }}>
        {loading && nodes.length === 0 ? (
          <p class="muted-text">{t(locale, "app.loading")}</p>
        ) : nodes.length === 0 ? (
          <p class="muted-text">{t(locale, "nodes.empty")}</p>
        ) : (
          <div class="table-wrap">
            <table class="data-table">
              <thead>
                <tr>
                  <th>{t(locale, "nodes.col.node")}</th>
                  <th>{t(locale, "nodes.col.region")}</th>
                  <th>{t(locale, "nodes.col.capabilities")}</th>
                  <th>{t(locale, "nodes.col.health")}</th>
                  <th>{t(locale, "nodes.col.channels")}</th>
                  <th>{t(locale, "nodes.col.endpoints")}</th>
                  {canManage ? <th>{t(locale, "nodes.col.actions")}</th> : null}
                </tr>
              </thead>
              <tbody>
                {nodes.map((node) => {
                  const bound = getBoundChannelCount(node);
                  const probe = probeResults[node.id];
                  const isProbing = probingId === node.id;

                  return (
                    <tr key={node.id}>
                      <td>
                        <div class="participant-name">{node.name}</div>
                        <div class="badge-group" style={{ marginTop: "4px" }}>
                          <span class="mono field-hint">{node.id}</span>
                          {node.is_default ? (
                            <span class="badge badge-info">{t(locale, "nodes.badge.default")}</span>
                          ) : null}
                          {!node.enabled ? (
                            <span class="badge badge-neutral">{t(locale, "nodes.badge.disabled")}</span>
                          ) : null}
                        </div>
                      </td>
                      <td class="cell-nowrap">{node.region || "—"}</td>
                      <td>
                        <div class="badge-group">
                          {node.capabilities.includes("voice") ? (
                            <span class="badge badge-ok">{t(locale, "nodes.cap.voice")}</span>
                          ) : null}
                          {node.capabilities.includes("stream") ? (
                            <span class="badge badge-info">{t(locale, "nodes.cap.stream")}</span>
                          ) : null}
                        </div>
                      </td>
                      <td>
                        <div class="badge-group">
                          <span class={HEALTH_BADGE_CLASS[node.health_status]}>
                            {t(locale, `nodes.health.${node.health_status}`)}
                          </span>
                          <span class="mono field-hint tabular">{node.health_latency_ms} ms</span>
                        </div>
                        <div class="field-hint">{formatTimestamp(node.last_probe_at)}</div>
                        {probe?.error_message ? (
                          <div class="field-error">{probe.error_message}</div>
                        ) : probe ? (
                          <div class="field-hint">
                            {t(locale, "nodes.probe.roomsCount", { count: probe.room_count })}
                          </div>
                        ) : null}
                      </td>
                      <td class="cell-nowrap tabular mono">
                        {t(locale, "nodes.channelsSummary", {
                          voice: bound.voice,
                          stream: bound.stream,
                        })}
                      </td>
                      <td>
                        <div class="mono" style={{ fontSize: "12px", wordBreak: "break-all" }}>
                          {node.ws_url}
                        </div>
                        {node.public_whip_url ? (
                          <div class="mono field-hint" style={{ wordBreak: "break-all" }}>
                            WHIP: {node.public_whip_url}
                          </div>
                        ) : null}
                        <div class="field-hint mono" style={{ marginTop: "2px" }}>
                          {node.has_api_key ? (node.api_key_hint || "****") : "—"}
                          {" · "}
                          {node.has_api_secret
                            ? t(locale, "nodes.secret.present")
                            : t(locale, "nodes.secret.missing")}
                        </div>
                      </td>
                      {canManage ? (
                        <td class="cell-nowrap">
                          <div class="badge-group">
                            <button
                              type="button"
                              class="btn btn-compact"
                              disabled={Boolean(probingId)}
                              onClick={() => void handleProbe(node)}
                            >
                              {isProbing
                                ? t(locale, "nodes.action.probing")
                                : t(locale, "nodes.action.probe")}
                            </button>
                            <button
                              type="button"
                              class="btn btn-compact"
                              onClick={() => openEditForm(node)}
                            >
                              {t(locale, "nodes.action.edit")}
                            </button>
                            <button
                              type="button"
                              class="btn btn-compact btn-danger-outline"
                              disabled={node.is_default}
                              title={
                                node.is_default
                                  ? t(locale, "nodes.defaultProtectedHint")
                                  : undefined
                              }
                              onClick={() => openDeleteDialog(node)}
                            >
                              {t(locale, "nodes.action.delete")}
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
      </article>

      <ConfirmDialog
        open={deleteTarget !== null}
        locale={locale}
        tone="danger"
        showReason={false}
        title={t(locale, "nodes.delete.title", { id: deleteTarget?.id ?? "" })}
        description={
          deleteBound.total > 0
            ? t(locale, "nodes.delete.inUseDesc", {
                voice: deleteBound.voice,
                stream: deleteBound.stream,
              })
            : t(locale, "nodes.delete.desc", { id: deleteTarget?.id ?? "" })
        }
        confirmLabel={t(locale, "nodes.action.delete")}
        busy={deleting}
        error={deleteError}
        canSubmitExtra={canConfirmDelete}
        onConfirm={() => void handleConfirmDelete()}
        onCancel={closeDeleteDialog}
      >
        {deleteTarget && deleteBound.total > 0 ? (
          <div style={{ display: "flex", flexDirection: "column", gap: "10px", marginBottom: "8px" }}>
            <label class="checkbox-inline">
              <input
                type="radio"
                name="node-delete-mode"
                checked={deleteMode === "reassign"}
                disabled={reassignCandidates.length === 0 || deleting}
                onChange={() => setDeleteMode("reassign")}
              />
              <span>{t(locale, "nodes.delete.modeReassign")}</span>
            </label>

            {deleteMode === "reassign" ? (
              <div class="field" style={{ marginBottom: 0 }}>
                <label class="field-label" htmlFor="node-reassign-select">
                  {t(locale, "nodes.delete.reassignLabel")}
                </label>
                <select
                  id="node-reassign-select"
                  class="select"
                  disabled={deleting || reassignCandidates.length === 0}
                  value={reassignTo}
                  onChange={(e) => setReassignTo((e.currentTarget as HTMLSelectElement).value)}
                >
                  {reassignCandidates.map((cand) => (
                    <option key={cand.id} value={cand.id}>
                      {cand.name} ({cand.id})
                    </option>
                  ))}
                </select>
              </div>
            ) : null}

            {reassignCandidates.length === 0 ? (
              <div class="callout callout-warn" role="note" style={{ marginBottom: 0 }}>
                <span>{t(locale, "nodes.delete.noCandidates")}</span>
              </div>
            ) : null}

            <label class="checkbox-inline">
              <input
                type="radio"
                name="node-delete-mode"
                checked={deleteMode === "force"}
                disabled={deleting}
                onChange={() => setDeleteMode("force")}
              />
              <span>{t(locale, "nodes.delete.modeForce")}</span>
            </label>
          </div>
        ) : null}
      </ConfirmDialog>
    </section>
  );
}
