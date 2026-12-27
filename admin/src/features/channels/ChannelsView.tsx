import { useCallback, useEffect, useMemo, useState } from "preact/hooks";
import { OpsAPIError, hasRole } from "../../api/client.ts";
import type { OpsAPIClient } from "../../api/client.ts";
import type {
  AdminRole,
  AdminRoomSummary,
  AudioProfile,
  Channel,
  MediaNode,
} from "../../api/types.ts";
import type { Locale } from "../../i18n/messages.ts";
import { t } from "../../i18n/messages.ts";
import { formatCapacityLabel } from "../rooms/roomModel.ts";
import { ChannelACLPanel } from "./ChannelACLPanel.tsx";
import { ChannelTokenPanel } from "./ChannelTokenPanel.tsx";
import {
  buildChannelUpdatePatch,
  canEditChannels,
  collectDescendantIds,
  createChannelEditDraft,
  deriveChannelsFromRooms,
  filterChannelTree,
  formatAPIErrorMessage,
  resolveEffectiveNodeIds,
  sortChannelsDeterministically,
} from "./channelModel.ts";
import type { ChannelEditDraft } from "./channelModel.ts";

export interface ChannelsViewProps {
  client: OpsAPIClient;
  role: AdminRole;
  locale: Locale;
  onInspectRoom?: (roomName: string) => void;
}

export function ChannelsView({
  client,
  role,
  locale,
  onInspectRoom,
}: ChannelsViewProps) {
  const [channels, setChannels] = useState<Channel[]>([]);
  const [rooms, setRooms] = useState<AdminRoomSummary[]>([]);
  const [mediaNodes, setMediaNodes] = useState<MediaNode[]>([]);
  const [nodesUnavailable, setNodesUnavailable] = useState(false);
  const [fallbackFromRooms, setFallbackFromRooms] = useState(false);
  const [loading, setLoading] = useState(true);
  const [loadError, setLoadError] = useState<string | null>(null);

  const [searchQuery, setSearchQuery] = useState("");
  const [selectedId, setSelectedId] = useState<string | null>(null);
  const [draft, setDraft] = useState<ChannelEditDraft | null>(null);
  const [saving, setSaving] = useState(false);
  const [formError, setFormError] = useState<string | null>(null);
  const [formSuccess, setFormSuccess] = useState<string | null>(null);

  const canEdit = canEditChannels(role, fallbackFromRooms);
  const canEditNodeBindings = canEdit && hasRole(role, "admin") && !nodesUnavailable;

  const loadData = useCallback(async () => {
    setLoading(true);
    setLoadError(null);
    setFallbackFromRooms(false);
    setNodesUnavailable(false);

    try {
      const roomsRes = await client.listRooms();
      setRooms(roomsRes.rooms);

      try {
        const chRes = await client.listChannels();
        setChannels(chRes.channels);
      } catch (err) {
        if (err instanceof OpsAPIError && err.status === 404) {
          setChannels(deriveChannelsFromRooms(roomsRes.rooms));
          setFallbackFromRooms(true);
        } else {
          throw err;
        }
      }

      try {
        const nodeRes = await client.listMediaNodes();
        setMediaNodes(nodeRes.items);
      } catch (err) {
        if (err instanceof OpsAPIError && (err.status === 404 || err.status === 503)) {
          setMediaNodes([]);
          setNodesUnavailable(true);
        } else if (err instanceof OpsAPIError && err.status === 401) {
          return;
        } else {
          setMediaNodes([]);
          setNodesUnavailable(true);
        }
      }
    } catch (err) {
      if (err instanceof OpsAPIError && err.status === 401) {
        return;
      }
      setLoadError(formatAPIErrorMessage(err, t(locale, "channels.error.load")));
    } finally {
      setLoading(false);
    }
  }, [client, locale]);

  useEffect(() => {
    void loadData();
  }, [loadData]);

  const sortedNodes = useMemo(
    () => sortChannelsDeterministically(channels),
    [channels],
  );

  const visibleNodes = useMemo(
    () => filterChannelTree(sortedNodes, searchQuery),
    [sortedNodes, searchQuery],
  );

  const roomByName = useMemo(() => {
    const map = new Map<string, AdminRoomSummary>();
    for (const r of rooms) {
      map.set(r.room_name, r);
    }
    return map;
  }, [rooms]);

  useEffect(() => {
    if (sortedNodes.length === 0) {
      setSelectedId(null);
      setDraft(null);
      return;
    }
    const stillExists = selectedId && sortedNodes.some((n) => n.channel.id === selectedId);
    const nextId = stillExists ? selectedId! : sortedNodes[0].channel.id;
    if (nextId !== selectedId) {
      setSelectedId(nextId);
    }
  }, [sortedNodes, selectedId]);

  const selectedNode = useMemo(
    () => sortedNodes.find((n) => n.channel.id === selectedId) ?? null,
    [sortedNodes, selectedId],
  );

  const selectedResolvedNodes = useMemo(
    () => (selectedNode ? resolveEffectiveNodeIds(selectedNode.channel, mediaNodes) : null),
    [selectedNode, mediaNodes],
  );

  const voiceNodeOptions = useMemo(
    () => mediaNodes.filter((n) => n.enabled && n.capabilities.includes("voice")),
    [mediaNodes],
  );

  const streamNodeOptions = useMemo(
    () => mediaNodes.filter((n) => n.enabled && n.capabilities.includes("stream")),
    [mediaNodes],
  );

  useEffect(() => {
    if (!selectedNode) {
      setDraft(null);
      return;
    }
    setDraft(createChannelEditDraft(selectedNode.channel));
    setFormError(null);
    setFormSuccess(null);
  }, [selectedNode]);

  const selectedRoom = selectedNode
    ? roomByName.get(selectedNode.channel.room_name)
    : undefined;

  const descendantIds = useMemo(() => {
    if (!selectedNode) return new Set<string>();
    return collectDescendantIds(channels, selectedNode.channel.id);
  }, [channels, selectedNode]);

  const handleSave = async (event: Event) => {
    event.preventDefault();
    if (!selectedNode || !draft || !canEdit) return;

    setFormError(null);
    setFormSuccess(null);

    const built = buildChannelUpdatePatch(selectedNode.channel, draft, {
      allowNodeBindings: canEditNodeBindings,
    });
    if (!built.ok) {
      setFormError(t(locale, `channels.validation.${built.error}`));
      return;
    }

    setSaving(true);
    try {
      const updated = await client.updateChannel(selectedNode.channel.id, built.patch);
      setChannels((prev) =>
        prev.map((ch) => (ch.id === updated.id ? updated : ch)),
      );
      setDraft(createChannelEditDraft(updated));
      setFormSuccess(
        t(locale, "channels.saveSuccess", {
          name: updated.name,
          fields: built.changedFields.join(", "),
        }),
      );
      // Refresh room summaries so capacity/max_participants badges stay accurate.
      try {
        const refreshedRooms = await client.listRooms();
        setRooms(refreshedRooms.rooms);
      } catch {
        // Non-fatal; channel update already succeeded.
      }
    } catch (err) {
      if (err instanceof OpsAPIError && err.status === 401) {
        return;
      }
      setFormError(formatAPIErrorMessage(err, t(locale, "channels.error.update")));
    } finally {
      setSaving(false);
    }
  };

  return (
    <section class="channels-page">
      <div class="section-header">
        <div>
          <h2 class="section-title">{t(locale, "channels.title")}</h2>
          <p class="page-subtitle">{t(locale, "channels.subtitle")}</p>
        </div>
        <div class="header-actions">
          {!canEdit ? (
            <span class="badge badge-neutral">{t(locale, "rbac.readOnlyBadge")}</span>
          ) : null}
          <button
            type="button"
            class="btn btn-compact"
            onClick={() => void loadData()}
            disabled={loading}
          >
            {loading ? t(locale, "app.refreshing") : t(locale, "app.refresh")}
          </button>
        </div>
      </div>

      {loadError ? (
        <div class="callout callout-danger" role="alert">
          <span>{loadError}</span>
        </div>
      ) : null}

      {fallbackFromRooms ? (
        <div class="callout callout-warn" role="alert">
          <span>{t(locale, "channels.fallbackNotice")}</span>
        </div>
      ) : !canEdit ? (
        <div class="callout callout-info" role="status">
          <span>{t(locale, "channels.readOnlyNotice", { role })}</span>
        </div>
      ) : null}

      <div class="split-pane">
        <div class="card tree-pane">
          <div class="tree-toolbar">
            <input
              type="search"
              class="input"
              aria-label={t(locale, "channels.searchPlaceholder")}
              placeholder={t(locale, "channels.searchPlaceholder")}
              value={searchQuery}
              onInput={(event) =>
                setSearchQuery((event.currentTarget as HTMLInputElement).value)
              }
            />
            <span class="badge badge-neutral tabular">
              {t(locale, "channels.count", {
                shown: visibleNodes.length,
                total: sortedNodes.length,
              })}
            </span>
          </div>

          {loading && sortedNodes.length === 0 ? (
            <p class="muted-text">{t(locale, "app.loading")}</p>
          ) : visibleNodes.length === 0 ? (
            <p class="muted-text">{t(locale, "channels.emptySearch")}</p>
          ) : (
            <ul class="channel-tree" role="tree" aria-label={t(locale, "channels.title")}>
              {visibleNodes.map((node) => {
                const room = roomByName.get(node.channel.room_name);
                const occupancy = room?.num_participants ?? 0;
                const maxUsers = node.channel.max_users;
                const isFull = maxUsers > 0 && occupancy >= maxUsers;
                const isSelected = node.channel.id === selectedId;
                const nodeRouting = !nodesUnavailable
                  ? resolveEffectiveNodeIds(node.channel, mediaNodes)
                  : null;

                return (
                  <li key={node.channel.id} role="treeitem" aria-selected={isSelected}>
                    <button
                      type="button"
                      class={isSelected ? "tree-row active" : "tree-row"}
                      style={{ paddingLeft: `${12 + node.depth * 20}px` }}
                      onClick={() => setSelectedId(node.channel.id)}
                    >
                      <div class="tree-row-main">
                        <span class="tree-name">
                          {node.depth > 0 ? <span class="tree-connector" aria-hidden="true">└</span> : null}
                          {node.channel.name}
                        </span>
                        {node.isRoot ? (
                          <span class="badge badge-info">{t(locale, "channels.rootBadge")}</span>
                        ) : null}
                      </div>
                      <div class="tree-row-badges">
                        {nodeRouting?.isSplit ? (
                          <span
                            class="badge badge-warn"
                            title={t(locale, "channels.badge.splitNodeDetail", {
                              voice: nodeRouting.voiceNodeId,
                              stream: nodeRouting.streamNodeId,
                              liveRoom: nodeRouting.liveRoomName,
                            })}
                          >
                            {t(locale, "channels.badge.splitNode")}
                          </span>
                        ) : null}
                        <span
                          class={
                            isFull
                              ? "badge badge-danger tabular"
                              : occupancy > 0
                                ? "badge badge-ok tabular"
                                : "badge badge-neutral tabular"
                          }
                        >
                          {formatCapacityLabel(occupancy, maxUsers)}
                        </span>
                      </div>
                    </button>
                  </li>
                );
              })}
            </ul>
          )}
        </div>

        <div class="card detail-pane">
          {!selectedNode || !draft ? (
            <p class="muted-text">{t(locale, "channels.selectPrompt")}</p>
          ) : (
            <>
              <div class="detail-header">
                <div>
                  <h3 class="detail-title">{selectedNode.channel.name}</h3>
                  <div class="detail-path">{selectedNode.path}</div>
                </div>
                {onInspectRoom ? (
                  <button
                    type="button"
                    class="btn btn-compact"
                    onClick={() => onInspectRoom(selectedNode.channel.room_name)}
                  >
                    {t(locale, "channels.inspectRoom")}
                  </button>
                ) : null}
              </div>

              <div class="meta-grid">
                <div>
                  <div class="posture-item-label">{t(locale, "channels.field.id")}</div>
                  <div class="posture-item-value mono">{selectedNode.channel.id}</div>
                </div>
                <div>
                  <div class="posture-item-label">{t(locale, "channels.field.roomName")}</div>
                  <div class="posture-item-value mono">{selectedNode.channel.room_name}</div>
                </div>
                <div>
                  <div class="posture-item-label">{t(locale, "channels.field.occupancy")}</div>
                  <div class="posture-item-value tabular">
                    {formatCapacityLabel(
                      selectedRoom?.num_participants ?? 0,
                      selectedNode.channel.max_users,
                    )}
                    {" "}
                    {selectedRoom?.active ? (
                      <span class="badge badge-ok">{t(locale, "rooms.active")}</span>
                    ) : (
                      <span class="badge badge-neutral">{t(locale, "rooms.idle")}</span>
                    )}
                  </div>
                </div>
                <div>
                  <div class="posture-item-label">{t(locale, "channels.field.children")}</div>
                  <div class="posture-item-value tabular">{selectedNode.childCount}</div>
                </div>
              </div>

              <div class="badge-group" style={{ marginTop: "0.75rem" }}>
                <span class="badge badge-neutral mono">
                  {selectedNode.channel.audio_profile ?? "voice"}
                </span>
                {selectedNode.channel.temporary ? (
                  <span class="badge badge-warn">{t(locale, "channels.badge.temporary")}</span>
                ) : null}
                {selectedNode.channel.has_password ? (
                  <span class="badge badge-info">{t(locale, "channels.badge.passwordProtected")}</span>
                ) : null}
                {selectedNode.channel.e2ee_enabled ? (
                  <span class="badge badge-ok">
                    {t(locale, "channels.badge.e2ee")}
                    {selectedNode.channel.e2ee_mode && selectedNode.channel.e2ee_mode !== "none"
                      ? ` (${selectedNode.channel.e2ee_mode})`
                      : ""}
                  </span>
                ) : null}
                {selectedNode.channel.allow_screen_share === false ? (
                  <span class="badge badge-neutral">{t(locale, "channels.badge.noScreenShare")}</span>
                ) : null}
                {selectedNode.channel.allow_video === false ? (
                  <span class="badge badge-neutral">{t(locale, "channels.badge.noVideo")}</span>
                ) : null}
                {selectedResolvedNodes && !nodesUnavailable ? (
                  selectedResolvedNodes.isSplit ? (
                    <span class="badge badge-warn mono">
                      {t(locale, "channels.badge.splitNodeDetail", {
                        voice: selectedResolvedNodes.voiceNodeId,
                        stream: selectedResolvedNodes.streamNodeId,
                        liveRoom: selectedResolvedNodes.liveRoomName,
                      })}
                    </span>
                  ) : (
                    <span class="badge badge-neutral mono">
                      {t(locale, "channels.badge.nodeSingle", {
                        node: selectedResolvedNodes.voiceNodeId,
                      })}
                    </span>
                  )
                ) : null}
              </div>

              {formError ? (
                <div class="callout callout-danger" role="alert">
                  <span>{formError}</span>
                </div>
              ) : null}
              {formSuccess ? (
                <div class="callout callout-ok" role="status">
                  <span>{formSuccess}</span>
                </div>
              ) : null}

              {canEdit ? (
                <form class="channel-form" onSubmit={(event) => void handleSave(event)}>
                  <div class="form-grid">
                    <div class="field">
                      <label class="field-label" htmlFor="ch-name">
                        {t(locale, "channels.field.name")}
                      </label>
                      <input
                        id="ch-name"
                        class="input"
                        type="text"
                        maxLength={64}
                        disabled={selectedNode.isRoot || saving}
                        value={draft.name}
                        onInput={(event) =>
                          setDraft({
                            ...draft,
                            name: (event.currentTarget as HTMLInputElement).value,
                          })
                        }
                      />
                    </div>

                    <div class="field">
                      <label class="field-label" htmlFor="ch-parent">
                        {t(locale, "channels.field.parent")}
                      </label>
                      <select
                        id="ch-parent"
                        class="select"
                        disabled={selectedNode.isRoot || saving}
                        value={draft.parentId}
                        onChange={(event) =>
                          setDraft({
                            ...draft,
                            parentId: (event.currentTarget as HTMLSelectElement).value,
                          })
                        }
                      >
                        {sortedNodes.map((candidate) => {
                          const isSelf = candidate.channel.id === selectedNode.channel.id;
                          const isDesc = descendantIds.has(candidate.channel.id);
                          const invalidCycle = isSelf || isDesc;
                          return (
                            <option
                              key={candidate.channel.id}
                              value={candidate.channel.id}
                              disabled={invalidCycle}
                            >
                              {"\u00A0".repeat(candidate.depth * 2)}
                              {candidate.channel.name} ({candidate.channel.id})
                              {invalidCycle ? ` — ${t(locale, "channels.cycleOption")}` : ""}
                            </option>
                          );
                        })}
                      </select>
                    </div>

                    <div class="field">
                      <label class="field-label" htmlFor="ch-position">
                        {t(locale, "channels.field.position")}
                      </label>
                      <input
                        id="ch-position"
                        class="input tabular"
                        type="number"
                        min={0}
                        step={1}
                        disabled={saving}
                        value={draft.position}
                        onInput={(event) =>
                          setDraft({
                            ...draft,
                            position: (event.currentTarget as HTMLInputElement).value,
                          })
                        }
                      />
                    </div>

                    <div class="field">
                      <label class="field-label" htmlFor="ch-max-users">
                        {t(locale, "channels.field.maxUsers")}
                      </label>
                      <input
                        id="ch-max-users"
                        class="input tabular"
                        type="number"
                        min={0}
                        step={1}
                        disabled={saving}
                        value={draft.maxUsers}
                        onInput={(event) =>
                          setDraft({
                            ...draft,
                            maxUsers: (event.currentTarget as HTMLInputElement).value,
                          })
                        }
                      />
                    </div>
                  </div>

                  <div class="field">
                    <label class="field-label" htmlFor="ch-desc">
                      {t(locale, "channels.field.description")}
                    </label>
                    <textarea
                      id="ch-desc"
                      class="input textarea"
                      rows={3}
                      maxLength={512}
                      disabled={saving}
                      value={draft.description}
                      onInput={(event) =>
                        setDraft({
                          ...draft,
                          description: (event.currentTarget as HTMLTextAreaElement).value,
                        })
                      }
                    />
                  </div>

                  <div class="form-grid">
                    <div class="field">
                      <label class="field-label" htmlFor="ch-audio-profile">
                        {t(locale, "channels.field.audioProfile")}
                      </label>
                      <select
                        id="ch-audio-profile"
                        class="select"
                        disabled={saving}
                        value={draft.audioProfile}
                        onChange={(event) =>
                          setDraft({
                            ...draft,
                            audioProfile: (event.currentTarget as HTMLSelectElement).value as AudioProfile,
                          })
                        }
                      >
                        <option value="voice">voice</option>
                        <option value="low_bandwidth">low_bandwidth</option>
                        <option value="music_hifi">music_hifi</option>
                      </select>
                    </div>

                    <div class="field">
                      <label class="field-label" htmlFor="ch-new-password">
                        {t(locale, "channels.field.newPassword")}
                      </label>
                      <input
                        id="ch-new-password"
                        class="input"
                        type="password"
                        autoComplete="new-password"
                        placeholder={t(locale, "channels.field.passwordPlaceholder")}
                        disabled={saving || draft.clearPassword}
                        value={draft.newPassword}
                        onInput={(event) =>
                          setDraft({
                            ...draft,
                            newPassword: (event.currentTarget as HTMLInputElement).value,
                          })
                        }
                      />
                    </div>
                  </div>

                  <div class="form-grid">
                    <div class="field">
                      <label class="field-label" htmlFor="ch-voice-node">
                        {t(locale, "channels.field.voiceNode")}
                      </label>
                      <select
                        id="ch-voice-node"
                        class="select"
                        disabled={saving || !canEditNodeBindings}
                        value={draft.voiceNodeId}
                        onChange={(event) =>
                          setDraft({
                            ...draft,
                            voiceNodeId: (event.currentTarget as HTMLSelectElement).value,
                          })
                        }
                      >
                        <option value="">{t(locale, "channels.node.inheritDefault")}</option>
                        {voiceNodeOptions.map((n) => (
                          <option key={n.id} value={n.id}>
                            {n.name} ({n.id}){n.region ? ` · ${n.region}` : ""}
                          </option>
                        ))}
                        {draft.voiceNodeId &&
                        !voiceNodeOptions.some((n) => n.id === draft.voiceNodeId) ? (
                          <option value={draft.voiceNodeId}>
                            {draft.voiceNodeId}
                          </option>
                        ) : null}
                      </select>
                    </div>

                    <div class="field">
                      <label class="field-label" htmlFor="ch-stream-node">
                        {t(locale, "channels.field.streamNode")}
                      </label>
                      <select
                        id="ch-stream-node"
                        class="select"
                        disabled={saving || !canEditNodeBindings}
                        value={draft.streamNodeId}
                        onChange={(event) =>
                          setDraft({
                            ...draft,
                            streamNodeId: (event.currentTarget as HTMLSelectElement).value,
                          })
                        }
                      >
                        <option value="">{t(locale, "channels.node.inheritVoiceOrDefault")}</option>
                        {streamNodeOptions.map((n) => (
                          <option key={n.id} value={n.id}>
                            {n.name} ({n.id}){n.region ? ` · ${n.region}` : ""}
                          </option>
                        ))}
                        {draft.streamNodeId &&
                        !streamNodeOptions.some((n) => n.id === draft.streamNodeId) ? (
                          <option value={draft.streamNodeId}>
                            {draft.streamNodeId}
                          </option>
                        ) : null}
                      </select>
                    </div>
                  </div>
                  {nodesUnavailable ? (
                    <p class="field-hint">{t(locale, "channels.node.unavailableHint")}</p>
                  ) : !hasRole(role, "admin") ? (
                    <p class="field-hint">{t(locale, "channels.node.adminOnlyHint")}</p>
                  ) : null}

                  <div class="badge-group">
                    {!selectedNode.isRoot ? (
                      <label class="checkbox-inline">
                        <input
                          type="checkbox"
                          checked={draft.temporary}
                          disabled={saving}
                          onChange={(event) =>
                            setDraft({
                              ...draft,
                              temporary: (event.currentTarget as HTMLInputElement).checked,
                            })
                          }
                        />
                        <span>{t(locale, "channels.field.temporary")}</span>
                      </label>
                    ) : null}
                    <label class="checkbox-inline">
                      <input
                        type="checkbox"
                        checked={draft.e2eeEnabled}
                        disabled={saving}
                        onChange={(event) =>
                          setDraft({
                            ...draft,
                            e2eeEnabled: (event.currentTarget as HTMLInputElement).checked,
                          })
                        }
                      />
                      <span>{t(locale, "channels.field.e2ee")}</span>
                    </label>
                    <label class="checkbox-inline">
                      <input
                        type="checkbox"
                        checked={draft.allowScreenShare}
                        disabled={saving}
                        onChange={(event) =>
                          setDraft({
                            ...draft,
                            allowScreenShare: (event.currentTarget as HTMLInputElement).checked,
                          })
                        }
                      />
                      <span>{t(locale, "channels.field.screenShare")}</span>
                    </label>
                    <label class="checkbox-inline">
                      <input
                        type="checkbox"
                        checked={draft.allowVideo}
                        disabled={saving}
                        onChange={(event) =>
                          setDraft({
                            ...draft,
                            allowVideo: (event.currentTarget as HTMLInputElement).checked,
                          })
                        }
                      />
                      <span>{t(locale, "channels.field.video")}</span>
                    </label>
                    {selectedNode.channel.has_password ? (
                      <label class="checkbox-inline">
                        <input
                          type="checkbox"
                          checked={draft.clearPassword}
                          disabled={saving}
                          onChange={(event) =>
                            setDraft({
                              ...draft,
                              clearPassword: (event.currentTarget as HTMLInputElement).checked,
                              newPassword: (event.currentTarget as HTMLInputElement).checked
                                ? ""
                                : draft.newPassword,
                            })
                          }
                        />
                        <span>{t(locale, "channels.field.clearPassword")}</span>
                      </label>
                    ) : null}
                  </div>

                  {selectedNode.isRoot ? (
                    <p class="field-hint">{t(locale, "channels.rootProtectedHint")}</p>
                  ) : null}

                  <div class="form-actions">
                    <button
                      type="button"
                      class="btn"
                      disabled={saving}
                      onClick={() => {
                        setDraft(createChannelEditDraft(selectedNode.channel));
                        setFormError(null);
                        setFormSuccess(null);
                      }}
                    >
                      {t(locale, "channels.reset")}
                    </button>
                    <button
                      type="submit"
                      class="btn btn-primary btn-inline"
                      disabled={saving}
                    >
                      {saving ? t(locale, "channels.saving") : t(locale, "channels.save")}
                    </button>
                  </div>
                </form>
              ) : (
                <div class="readonly-summary">
                  <div>
                    <div class="posture-item-label">{t(locale, "channels.field.description")}</div>
                    <div>{selectedNode.channel.description || "—"}</div>
                  </div>
                  <div class="meta-grid">
                    <div>
                      <div class="posture-item-label">{t(locale, "channels.field.position")}</div>
                      <div class="tabular">{selectedNode.channel.position}</div>
                    </div>
                    <div>
                      <div class="posture-item-label">{t(locale, "channels.field.maxUsers")}</div>
                      <div class="tabular">
                        {selectedNode.channel.max_users === 0
                          ? t(locale, "channels.unlimited")
                          : selectedNode.channel.max_users}
                      </div>
                    </div>
                    <div>
                      <div class="posture-item-label">{t(locale, "channels.field.parent")}</div>
                      <div class="mono">{selectedNode.channel.parent_id ?? "—"}</div>
                    </div>
                  </div>
                </div>
              )}

              <ChannelACLPanel
                client={client}
                channelId={selectedNode.channel.id}
                role={role}
                locale={locale}
              />

              {hasRole(role, "admin") ? (
                <ChannelTokenPanel
                  client={client}
                  channel={selectedNode.channel}
                  locale={locale}
                />
              ) : null}
            </>
          )}
        </div>
      </div>
    </section>
  );
}
