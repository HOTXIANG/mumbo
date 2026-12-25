import { useCallback, useEffect, useMemo, useRef, useState } from "preact/hooks";
import { OpsAPIError, hasRole } from "../../api/client.ts";
import type { OpsAPIClient } from "../../api/client.ts";
import type {
  AdminParticipantSummary,
  AdminRole,
  AdminRoomParticipantsResponse,
  AdminRoomsResponse,
  Channel,
} from "../../api/types.ts";
import { ConfirmDialog } from "../../components/ConfirmDialog.tsx";
import type { Locale } from "../../i18n/messages.ts";
import { t } from "../../i18n/messages.ts";
import { ParticipantStatsPanel, RoomMetadataPanel } from "./RoomInspectorPanel.tsx";
import {
  deriveChannelsFromRooms,
  formatAPIErrorMessage,
} from "../channels/channelModel.ts";
import {
  applyModerationResponse,
  describePresenceFreshness,
  formatCapacityLabel,
  getModerationActionState,
  getMoveTargetOptions,
  getParticipantStatus,
  summarizeTrackPermissions,
} from "./roomModel.ts";

export interface RoomsViewProps {
  client: OpsAPIClient;
  role: AdminRole;
  locale: Locale;
  initialRoomName?: string | null;
  referenceNowMs?: number;
}

type PendingAction =
  | { kind: "kick"; participant: AdminParticipantSummary }
  | { kind: "mute"; participant: AdminParticipantSummary; muted: boolean }
  | { kind: "deafen"; participant: AdminParticipantSummary; deafened: boolean }
  | { kind: "move"; participant: AdminParticipantSummary };

function formatTimestamp(iso?: string): string {
  if (!iso) return "—";
  const parsed = Date.parse(iso);
  if (!Number.isFinite(parsed)) return iso;
  return new Date(parsed).toISOString().replace("T", " ").slice(0, 19) + "Z";
}

export function RoomsView({
  client,
  role,
  locale,
  initialRoomName,
  referenceNowMs,
}: RoomsViewProps) {
  const [roomsResponse, setRoomsResponse] = useState<AdminRoomsResponse | null>(null);
  const [channels, setChannels] = useState<Channel[]>([]);
  const [selectedRoomName, setSelectedRoomName] = useState<string | null>(
    initialRoomName ?? null,
  );
  const [participantsRes, setParticipantsRes] =
    useState<AdminRoomParticipantsResponse | null>(null);

  const [loadingRooms, setLoadingRooms] = useState(true);
  const [loadingParticipants, setLoadingParticipants] = useState(false);
  const [loadError, setLoadError] = useState<string | null>(null);
  const [actionError, setActionError] = useState<string | null>(null);
  const [actionSuccess, setActionSuccess] = useState<string | null>(null);

  const [pendingAction, setPendingAction] = useState<PendingAction | null>(null);
  const [moveTargetId, setMoveTargetId] = useState("");
  const [dialogBusy, setDialogBusy] = useState(false);
  const [dialogError, setDialogError] = useState<string | null>(null);
  const [inspectIdentity, setInspectIdentity] = useState<string | null>(null);
  const participantsReqSeqRef = useRef(0);

  const canModerate = hasRole(role, "moderator");

  const loadRoomsAndChannels = useCallback(async () => {
    setLoadingRooms(true);
    setLoadError(null);
    try {
      const roomsData = await client.listRooms();
      setRoomsResponse(roomsData);

      try {
        const chData = await client.listChannels();
        setChannels(chData.channels);
      } catch (err) {
        if (err instanceof OpsAPIError && err.status === 404) {
          setChannels(deriveChannelsFromRooms(roomsData.rooms));
        } else {
          throw err;
        }
      }
    } catch (err) {
      if (err instanceof OpsAPIError && err.status === 401) {
        return;
      }
      setLoadError(formatAPIErrorMessage(err, t(locale, "rooms.error.load")));
    } finally {
      setLoadingRooms(false);
    }
  }, [client, locale]);

  const loadParticipants = useCallback(
    async (roomName: string) => {
      const seq = ++participantsReqSeqRef.current;
      setLoadingParticipants(true);
      setActionError(null);
      try {
        const res = await client.listRoomParticipants(roomName);
        if (seq !== participantsReqSeqRef.current) return;
        setParticipantsRes(res);
      } catch (err) {
        if (seq !== participantsReqSeqRef.current) return;
        if (err instanceof OpsAPIError && err.status === 401) {
          return;
        }
        setActionError(formatAPIErrorMessage(err, t(locale, "rooms.error.participants")));
      } finally {
        if (seq === participantsReqSeqRef.current) {
          setLoadingParticipants(false);
        }
      }
    },
    [client, locale],
  );

  useEffect(() => {
    void loadRoomsAndChannels();
  }, [loadRoomsAndChannels]);

  useEffect(() => {
    if (initialRoomName) {
      setSelectedRoomName(initialRoomName);
    }
  }, [initialRoomName]);

  useEffect(() => {
    const rooms = roomsResponse?.rooms ?? [];
    if (rooms.length === 0) {
      setSelectedRoomName(null);
      setParticipantsRes(null);
      return;
    }
    const exists = selectedRoomName && rooms.some((r) => r.room_name === selectedRoomName);
    if (!exists) {
      const firstActive = rooms.find((r) => r.active) ?? rooms[0];
      setSelectedRoomName(firstActive.room_name);
    }
  }, [roomsResponse, selectedRoomName]);

  useEffect(() => {
    if (selectedRoomName) {
      setParticipantsRes(null);
      void loadParticipants(selectedRoomName);
    }
  }, [selectedRoomName, loadParticipants]);

  const rooms = roomsResponse?.rooms ?? [];
  const selectedRoom = rooms.find((r) => r.room_name === selectedRoomName) ?? null;

  const moveOptions = useMemo(
    () =>
      selectedRoomName
        ? getMoveTargetOptions(channels, selectedRoomName, rooms)
        : [],
    [channels, selectedRoomName, rooms],
  );

  const freshness = useMemo(() => {
    const active = participantsRes ?? roomsResponse;
    if (!active) return null;
    return describePresenceFreshness(
      active.source,
      active.stale,
      active.warning,
      active.last_updated_at,
      referenceNowMs,
    );
  }, [participantsRes, roomsResponse, referenceNowMs]);

  const openAction = (action: PendingAction) => {
    setDialogError(null);
    setActionError(null);
    setActionSuccess(null);
    if (action.kind === "move") {
      const firstAvailable = moveOptions.find((o) => !o.isFull) ?? moveOptions[0];
      setMoveTargetId(firstAvailable?.channelId ?? "");
    }
    setPendingAction(action);
  };

  const closeDialog = () => {
    if (dialogBusy) return;
    setPendingAction(null);
    setDialogError(null);
  };

  const handleConfirmAction = async (reason: string) => {
    if (!pendingAction || !selectedRoomName) return;
    setDialogBusy(true);
    setDialogError(null);

    try {
      let response;
      const reasonPayload = reason ? { reason } : {};

      if (pendingAction.kind === "kick") {
        response = await client.kickParticipant(
          selectedRoomName,
          pendingAction.participant.identity,
          reasonPayload,
        );
      } else if (pendingAction.kind === "mute") {
        response = await client.muteParticipant(
          selectedRoomName,
          pendingAction.participant.identity,
          { muted: pendingAction.muted, ...reasonPayload },
        );
      } else if (pendingAction.kind === "deafen") {
        response = await client.deafenParticipant(
          selectedRoomName,
          pendingAction.participant.identity,
          { deafened: pendingAction.deafened, ...reasonPayload },
        );
      } else {
        response = await client.moveParticipant(
          selectedRoomName,
          pendingAction.participant.identity,
          { target_channel_id: moveTargetId, ...reasonPayload },
        );
      }

      setParticipantsRes((prev) =>
        prev
          ? {
              ...prev,
              participants: applyModerationResponse(prev.participants, response),
            }
          : prev,
      );

      if (pendingAction.kind === "deafen" && !pendingAction.deafened) {
        const restored = response.muted
          ? t(locale, "rooms.state.muted")
          : t(locale, "rooms.state.unmuted");
        setActionSuccess(
          t(locale, "rooms.success.undeafen", {
            identity: pendingAction.participant.identity,
            restored,
          }),
        );
      } else {
        setActionSuccess(
          t(locale, "rooms.success.action", {
            action: response.action,
            identity: response.identity,
          }),
        );
      }

      setPendingAction(null);
      // Refresh room counts so occupancy badges stay in sync.
      void loadRoomsAndChannels();
    } catch (err) {
      if (err instanceof OpsAPIError && err.status === 401) {
        setPendingAction(null);
        return;
      }
      const formatted = formatAPIErrorMessage(err, t(locale, "rooms.error.action"));
      setDialogError(formatted);
      setActionError(formatted);
    } finally {
      setDialogBusy(false);
    }
  };

  const dialogProps = (() => {
    if (!pendingAction) return null;
    const targetName = pendingAction.participant.display_name || pendingAction.participant.identity;

    if (pendingAction.kind === "kick") {
      return {
        title: t(locale, "rooms.dialog.kickTitle", { name: targetName }),
        description: t(locale, "rooms.dialog.kickDesc", {
          identity: pendingAction.participant.identity,
          room: selectedRoomName ?? "",
        }),
        confirmLabel: t(locale, "rooms.action.kick"),
        tone: "danger" as const,
        requireReason: true,
        confirmText: pendingAction.participant.identity,
        canSubmitExtra: true,
      };
    }

    if (pendingAction.kind === "mute") {
      return {
        title: pendingAction.muted
          ? t(locale, "rooms.dialog.muteTitle", { name: targetName })
          : t(locale, "rooms.dialog.unmuteTitle", { name: targetName }),
        description: pendingAction.muted
          ? t(locale, "rooms.dialog.muteDesc")
          : t(locale, "rooms.dialog.unmuteDesc"),
        confirmLabel: pendingAction.muted
          ? t(locale, "rooms.action.mute")
          : t(locale, "rooms.action.unmute"),
        tone: "default" as const,
        requireReason: false,
        confirmText: undefined,
        canSubmitExtra: true,
      };
    }

    if (pendingAction.kind === "deafen") {
      return {
        title: pendingAction.deafened
          ? t(locale, "rooms.dialog.deafenTitle", { name: targetName })
          : t(locale, "rooms.dialog.undeafenTitle", { name: targetName }),
        description: pendingAction.deafened
          ? t(locale, "rooms.dialog.deafenDesc")
          : t(locale, "rooms.dialog.undeafenDesc", {
              state: pendingAction.participant.was_muted_before_deafen
                ? t(locale, "rooms.state.muted")
                : t(locale, "rooms.state.unmuted"),
            }),
        confirmLabel: pendingAction.deafened
          ? t(locale, "rooms.action.deafen")
          : t(locale, "rooms.action.undeafen"),
        tone: "default" as const,
        requireReason: false,
        confirmText: undefined,
        canSubmitExtra: true,
      };
    }

    return {
      title: t(locale, "rooms.dialog.moveTitle", { name: targetName }),
      description: t(locale, "rooms.dialog.moveDesc"),
      confirmLabel: t(locale, "rooms.action.move"),
      tone: "default" as const,
      requireReason: false,
      confirmText: undefined,
      canSubmitExtra: moveTargetId.trim().length > 0,
    };
  })();

  const participants = participantsRes?.participants ?? [];

  return (
    <section class="rooms-page">
      <div class="section-header">
        <div>
          <h2 class="section-title">{t(locale, "rooms.title")}</h2>
          <p class="page-subtitle">{t(locale, "rooms.subtitle")}</p>
        </div>
        <div class="header-actions">
          {!canModerate ? (
            <span class="badge badge-neutral">{t(locale, "rbac.readOnlyBadge")}</span>
          ) : null}
          <button
            type="button"
            class="btn btn-compact"
            onClick={() => {
              void loadRoomsAndChannels();
              if (selectedRoomName) {
                void loadParticipants(selectedRoomName);
              }
            }}
            disabled={loadingRooms || loadingParticipants}
          >
            {loadingRooms || loadingParticipants
              ? t(locale, "app.refreshing")
              : t(locale, "app.refresh")}
          </button>
        </div>
      </div>

      {freshness ? (
        <div
          class={
            freshness.severity === "warn"
              ? "callout callout-warn"
              : "callout callout-info"
          }
          role="status"
        >
          <div class="freshness-row">
            <span class={freshness.stale ? "badge badge-warn" : "badge badge-ok"}>
              {freshness.source}
            </span>
            <span>
              {freshness.stale
                ? t(locale, "rooms.freshness.stale")
                : t(locale, "rooms.freshness.fresh")}
              {freshness.ageMinutes !== null
                ? ` (${t(locale, "rooms.freshness.age", { minutes: freshness.ageMinutes })})`
                : ""}
            </span>
            {freshness.warning ? <span class="mono">{freshness.warning}</span> : null}
          </div>
        </div>
      ) : null}

      {loadError ? (
        <div class="callout callout-danger" role="alert">
          <span>{loadError}</span>
        </div>
      ) : null}

      {actionError ? (
        <div class="callout callout-danger" role="alert">
          <span>{actionError}</span>
          <button
            type="button"
            class="btn btn-compact"
            onClick={() => setActionError(null)}
          >
            {t(locale, "app.dismiss")}
          </button>
        </div>
      ) : null}

      {actionSuccess ? (
        <div class="callout callout-ok" role="status">
          <span>{actionSuccess}</span>
          <button
            type="button"
            class="btn btn-compact"
            onClick={() => setActionSuccess(null)}
          >
            {t(locale, "app.dismiss")}
          </button>
        </div>
      ) : null}

      {!canModerate ? (
        <div class="callout callout-info" role="status">
          <span>{t(locale, "rooms.readOnlyNotice", { role })}</span>
        </div>
      ) : null}

      <div class="split-pane split-pane-rooms">
        <div class="card tree-pane">
          <div class="card-top">
            <span class="card-label">{t(locale, "rooms.listTitle")}</span>
            <span class="badge badge-neutral tabular">
              {t(locale, "rooms.summary", {
                active: roomsResponse?.active_count ?? 0,
                users: roomsResponse?.total_users ?? 0,
              })}
            </span>
          </div>

          {rooms.length === 0 ? (
            <p class="muted-text">{t(locale, "rooms.emptyRooms")}</p>
          ) : (
            <ul class="room-list">
              {rooms.map((room) => {
                const isSelected = room.room_name === selectedRoomName;
                const isFull =
                  room.max_participants > 0 &&
                  room.num_participants >= room.max_participants;
                return (
                  <li key={room.room_name}>
                    <button
                      type="button"
                      class={isSelected ? "tree-row active" : "tree-row"}
                      onClick={() => setSelectedRoomName(room.room_name)}
                    >
                      <div class="room-row-info">
                        <span class="tree-name">
                          {room.channel_name || room.room_name}
                        </span>
                        <span class="mono room-row-sub">{room.room_name}</span>
                      </div>
                      <div class="tree-row-badges">
                        <span
                          class={
                            isFull
                              ? "badge badge-danger tabular"
                              : room.active
                                ? "badge badge-ok tabular"
                                : "badge badge-neutral tabular"
                          }
                        >
                          {formatCapacityLabel(
                            room.num_participants,
                            room.max_participants,
                          )}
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
          {!selectedRoom ? (
            <p class="muted-text">{t(locale, "rooms.selectPrompt")}</p>
          ) : (
            <>
              <div class="detail-header">
                <div>
                  <h3 class="detail-title">
                    {selectedRoom.channel_name || selectedRoom.room_name}
                  </h3>
                  <div class="detail-path mono">
                    {selectedRoom.room_name}
                    {selectedRoom.started_at
                      ? ` · ${t(locale, "rooms.startedAt", {
                          time: formatTimestamp(selectedRoom.started_at),
                        })}`
                      : ""}
                  </div>
                </div>
                <div class="header-actions">
                  <span class={selectedRoom.active ? "badge badge-ok" : "badge badge-neutral"}>
                    {selectedRoom.active
                      ? t(locale, "rooms.active")
                      : t(locale, "rooms.idle")}
                  </span>
                  <span class="badge badge-neutral tabular">
                    {formatCapacityLabel(
                      participants.length,
                      selectedRoom.max_participants,
                    )}
                  </span>
                </div>
              </div>

              {loadingParticipants && participants.length === 0 ? (
                <p class="muted-text">{t(locale, "app.loading")}</p>
              ) : participants.length === 0 ? (
                <p class="muted-text">{t(locale, "rooms.emptyParticipants")}</p>
              ) : (
                <div class="table-wrap">
                  <table class="data-table">
                    <thead>
                      <tr>
                        <th>{t(locale, "rooms.col.participant")}</th>
                        <th>{t(locale, "rooms.col.joined")}</th>
                        <th>{t(locale, "rooms.col.state")}</th>
                        <th>{t(locale, "rooms.col.tracks")}</th>
                        {canModerate ? (
                          <th class="col-actions">{t(locale, "rooms.col.actions")}</th>
                        ) : null}
                      </tr>
                    </thead>
                    <tbody>
                      {participants.map((p) => {
                        const status = getParticipantStatus(p);
                        const perms = getModerationActionState(role, p);
                        const trackTags = summarizeTrackPermissions(p);

                        return (
                          <tr key={p.identity}>
                            <td>
                              <div class="participant-name">
                                {p.display_name || p.identity}
                              </div>
                              <div class="mono participant-id">{p.identity}</div>
                            </td>
                            <td class="mono cell-nowrap">
                              {formatTimestamp(p.joined_at)}
                            </td>
                            <td>
                              <div class="badge-group">
                                <span
                                  class={
                                    status.isMuted
                                      ? "badge badge-warn"
                                      : "badge badge-ok"
                                  }
                                >
                                  {status.isMuted
                                    ? t(locale, "rooms.state.muted")
                                    : t(locale, "rooms.state.unmuted")}
                                </span>
                                {status.isDeafened ? (
                                  <span class="badge badge-danger">
                                    {t(locale, "rooms.state.deafened")}
                                  </span>
                                ) : null}
                              </div>
                              {status.isDeafened ? (
                                <div class="field-hint">
                                  {t(locale, "rooms.state.priorMute", {
                                    state: status.wasMutedBeforeDeafen
                                      ? t(locale, "rooms.state.muted")
                                      : t(locale, "rooms.state.unmuted"),
                                  })}
                                </div>
                              ) : null}
                            </td>
                            <td>
                              <div class="badge-group">
                                {trackTags.length > 0 ? (
                                  trackTags.map((tag) => (
                                    <span key={tag} class="badge badge-neutral mono">
                                      {tag}
                                    </span>
                                  ))
                                ) : (
                                  <span class="muted-text">—</span>
                                )}
                              </div>
                            </td>
                            {canModerate ? (
                              <td class="col-actions">
                                <div class="action-buttons">
                                  <button
                                    type="button"
                                    class="btn btn-compact"
                                    disabled={
                                      status.isMuted ? !perms.canUnmute : !perms.canMute
                                    }
                                    title={
                                      status.isMuted && perms.unmuteDisabledReason === "deafened"
                                        ? t(locale, "rooms.unmuteDeafenedHint")
                                        : undefined
                                    }
                                    onClick={() =>
                                      openAction({
                                        kind: "mute",
                                        participant: p,
                                        muted: !status.isMuted,
                                      })
                                    }
                                  >
                                    {status.isMuted
                                      ? t(locale, "rooms.action.unmute")
                                      : t(locale, "rooms.action.mute")}
                                  </button>

                                  <button
                                    type="button"
                                    class="btn btn-compact"
                                    onClick={() =>
                                      openAction({
                                        kind: "deafen",
                                        participant: p,
                                        deafened: !status.isDeafened,
                                      })
                                    }
                                  >
                                    {status.isDeafened
                                      ? t(locale, "rooms.action.undeafen")
                                      : t(locale, "rooms.action.deafen")}
                                  </button>

                                  <button
                                    type="button"
                                    class="btn btn-compact"
                                    disabled={moveOptions.length === 0}
                                    onClick={() =>
                                      openAction({ kind: "move", participant: p })
                                    }
                                  >
                                    {t(locale, "rooms.action.move")}
                                  </button>

                                  <button
                                    type="button"
                                    class="btn btn-compact"
                                    onClick={() => setInspectIdentity(p.identity)}
                                  >
                                    {t(locale, "rooms.action.stats")}
                                  </button>

                                  <button
                                    type="button"
                                    class="btn btn-compact btn-danger-outline"
                                    onClick={() =>
                                      openAction({ kind: "kick", participant: p })
                                    }
                                  >
                                    {t(locale, "rooms.action.kick")}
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

              {canModerate && selectedRoomName ? (
                <RoomMetadataPanel
                  client={client}
                  roomName={selectedRoomName}
                  locale={locale}
                />
              ) : null}

              {canModerate && selectedRoomName && inspectIdentity ? (
                <ParticipantStatsPanel
                  client={client}
                  roomName={selectedRoomName}
                  identity={inspectIdentity}
                  locale={locale}
                  onClose={() => setInspectIdentity(null)}
                />
              ) : null}
            </>
          )}
        </div>
      </div>

      {pendingAction && dialogProps ? (
        <ConfirmDialog
          open={true}
          locale={locale}
          title={dialogProps.title}
          description={dialogProps.description}
          confirmLabel={dialogProps.confirmLabel}
          tone={dialogProps.tone}
          requireReason={dialogProps.requireReason}
          confirmText={dialogProps.confirmText}
          busy={dialogBusy}
          error={dialogError}
          canSubmitExtra={dialogProps.canSubmitExtra}
          onConfirm={handleConfirmAction}
          onCancel={closeDialog}
        >
          {pendingAction.kind === "move" ? (
            <div class="field">
              <label class="field-label" htmlFor="move-target-channel">
                {t(locale, "rooms.dialog.targetChannel")}
              </label>
              <select
                id="move-target-channel"
                class="select"
                value={moveTargetId}
                disabled={dialogBusy}
                onChange={(event) =>
                  setMoveTargetId((event.currentTarget as HTMLSelectElement).value)
                }
              >
                {moveOptions.map((opt) => (
                  <option key={opt.channelId} value={opt.channelId}>
                    {opt.name} ({formatCapacityLabel(opt.currentUsers, opt.maxUsers)})
                    {opt.isFull ? ` — ${t(locale, "rooms.fullBadge")}` : ""}
                  </option>
                ))}
              </select>
            </div>
          ) : null}
        </ConfirmDialog>
      ) : null}
    </section>
  );
}
