import { useCallback, useEffect, useMemo, useRef, useState } from "preact/hooks";
import { OpsAPIError, hasRole } from "../../api/client.ts";
import type { OpsAPIClient } from "../../api/client.ts";
import type {
  AdminRole,
  AgentDispatchSnapshot,
  Channel,
  EgressSnapshot,
  IngressSnapshot,
  LiveStream,
} from "../../api/types.ts";
import { ConfirmDialog } from "../../components/ConfirmDialog.tsx";
import type { Locale } from "../../i18n/messages.ts";
import { t } from "../../i18n/messages.ts";
import {
  EGRESS_FILE_TYPES,
  INGRESS_INPUT_TYPES,
  classifyMediaError,
  findChannelByRoomName,
  formatAgentDispatchSummary,
  formatIngressSummary,
  getEgressStatusTone,
  getIngressStatusTone,
  getLiveStreamStatusTone,
  isChannelE2EEBlocked,
  isEgressActive,
  validateCreateAgentDispatchInput,
  validateCreateIngressInput,
  validateStartEgressInput,
} from "./mediaModel.ts";
import type { IngressInputType, StatusTone } from "./mediaModel.ts";

export interface MediaOpsViewProps {
  client: OpsAPIClient;
  role: AdminRole;
  locale: Locale;
}

type PendingConfirm =
  | { kind: "stop-egress"; egress: EgressSnapshot }
  | { kind: "delete-ingress"; ingress: IngressSnapshot }
  | { kind: "stop-live-whip"; stream: LiveStream }
  | { kind: "delete-dispatch"; channelId: string; dispatch: AgentDispatchSnapshot };

function formatTimestamp(iso?: string): string {
  if (!iso) return "—";
  const parsed = Date.parse(iso);
  if (!Number.isFinite(parsed)) return iso;
  return new Date(parsed).toISOString().replace("T", " ").slice(0, 19) + "Z";
}

function badgeClass(tone: StatusTone): string {
  return `badge badge-${tone}`;
}

export function MediaOpsView({ client, role, locale }: MediaOpsViewProps) {
  const isAdmin = hasRole(role, "admin");

  // Shared channels for pickers & E2EE guardrails
  const [channels, setChannels] = useState<Channel[]>([]);

  // Egress state
  const [egressItems, setEgressItems] = useState<EgressSnapshot[]>([]);
  const [egressFilterRoom, setEgressFilterRoom] = useState("");
  const [egressActiveOnly, setEgressActiveOnly] = useState(false);
  const [egressLoading, setEgressLoading] = useState(true);
  const [egressUnavailable, setEgressUnavailable] = useState(false);
  const [egressError, setEgressError] = useState<string | null>(null);
  const [egressNotice, setEgressNotice] = useState<string | null>(null);
  const [egressRoom, setEgressRoom] = useState("");
  const [egressLayout, setEgressLayout] = useState("");
  const [egressFileType, setEgressFileType] = useState<string>("DEFAULT");
  const [egressFilepath, setEgressFilepath] = useState("");
  const [egressAudioOnly, setEgressAudioOnly] = useState(false);
  const [egressReason, setEgressReason] = useState("");
  const [egressBusy, setEgressBusy] = useState(false);

  // Ingress state
  const [ingressItems, setIngressItems] = useState<IngressSnapshot[]>([]);
  const [ingressFilterRoom, setIngressFilterRoom] = useState("");
  const [ingressLoading, setIngressLoading] = useState(true);
  const [ingressUnavailable, setIngressUnavailable] = useState(false);
  const [ingressError, setIngressError] = useState<string | null>(null);
  const [ingressNotice, setIngressNotice] = useState<string | null>(null);
  const [ingressInputType, setIngressInputType] = useState<IngressInputType>("RTMP_INPUT");
  const [ingressName, setIngressName] = useState("");
  const [ingressRoom, setIngressRoom] = useState("");
  const [ingressIdentity, setIngressIdentity] = useState("");
  const [ingressParticipantName, setIngressParticipantName] = useState("");
  const [ingressUrl, setIngressUrl] = useState("");
  const [ingressTranscoding, setIngressTranscoding] = useState(true);
  const [ingressEnabled, setIngressEnabled] = useState(true);
  const [ingressReason, setIngressReason] = useState("");
  const [ingressBusy, setIngressBusy] = useState(false);

  // Channel Live Streams state
  const [liveItems, setLiveItems] = useState<LiveStream[]>([]);
  const [liveFilterChannel, setLiveFilterChannel] = useState("");
  const [liveFilterRoom, setLiveFilterRoom] = useState("");
  const [liveLoading, setLiveLoading] = useState(true);
  const [liveError, setLiveError] = useState<string | null>(null);
  const [liveNotice, setLiveNotice] = useState<string | null>(null);

  // Agent Dispatches state
  const [selectedChannelId, setSelectedChannelId] = useState("");
  const [dispatches, setDispatches] = useState<AgentDispatchSnapshot[]>([]);
  const [dispatchesLoading, setDispatchesLoading] = useState(false);
  const [agentsUnavailable, setAgentsUnavailable] = useState(false);
  const [agentsError, setAgentsError] = useState<string | null>(null);
  const [agentsNotice, setAgentsNotice] = useState<string | null>(null);
  const [agentName, setAgentName] = useState("");
  const [agentMetadata, setAgentMetadata] = useState("");
  const [agentAttributes, setAgentAttributes] = useState("");
  const [agentBusy, setAgentBusy] = useState(false);
  const dispatchReqSeqRef = useRef(0);

  // Destructive confirmation dialog
  const [pendingConfirm, setPendingConfirm] = useState<PendingConfirm | null>(null);
  const [dialogBusy, setDialogBusy] = useState(false);
  const [dialogError, setDialogError] = useState<string | null>(null);

  const loadChannels = useCallback(async () => {
    try {
      const res = await client.listChannels();
      setChannels(res.channels);
      const firstNonE2EE = res.channels.find((ch) => !ch.e2ee_enabled) ?? res.channels[0];
      if (firstNonE2EE) {
        setEgressRoom((prev) => prev || firstNonE2EE.room_name);
        setIngressRoom((prev) => prev || firstNonE2EE.room_name);
        setSelectedChannelId((prev) =>
          prev && res.channels.some((c) => c.id === prev) ? prev : firstNonE2EE.id,
        );
      }
    } catch (err) {
      if (err instanceof OpsAPIError && err.status === 401) return;
      setAgentsError((prev) => prev ?? (err instanceof Error ? err.message : String(err)));
    }
  }, [client]);

  const loadEgress = useCallback(async () => {
    setEgressLoading(true);
    setEgressError(null);
    setEgressUnavailable(false);
    try {
      const res = await client.listEgress({
        roomName: egressFilterRoom.trim() || undefined,
        active: egressActiveOnly ? true : undefined,
      });
      setEgressItems(res.items);
    } catch (err) {
      if (err instanceof OpsAPIError && err.status === 401) return;
      const classified = classifyMediaError(err);
      if (classified.kind === "unavailable") {
        setEgressUnavailable(true);
        setEgressItems([]);
      } else {
        setEgressError(classified.message);
      }
    } finally {
      setEgressLoading(false);
    }
  }, [client, egressFilterRoom, egressActiveOnly]);

  const loadIngress = useCallback(async () => {
    setIngressLoading(true);
    setIngressError(null);
    setIngressUnavailable(false);
    try {
      const res = await client.listIngress({
        roomName: ingressFilterRoom.trim() || undefined,
      });
      setIngressItems(res.items);
    } catch (err) {
      if (err instanceof OpsAPIError && err.status === 401) return;
      const classified = classifyMediaError(err);
      if (classified.kind === "unavailable") {
        setIngressUnavailable(true);
        setIngressItems([]);
      } else {
        setIngressError(classified.message);
      }
    } finally {
      setIngressLoading(false);
    }
  }, [client, ingressFilterRoom]);

  const loadLiveStreams = useCallback(async () => {
    setLiveLoading(true);
    setLiveError(null);
    try {
      const res = await client.listLiveStreams({
        channelId: liveFilterChannel.trim() || undefined,
        roomName: liveFilterRoom.trim() || undefined,
      });
      setLiveItems(res.items);
    } catch (err) {
      if (err instanceof OpsAPIError && err.status === 401) return;
      const classified = classifyMediaError(err);
      setLiveError(classified.message);
    } finally {
      setLiveLoading(false);
    }
  }, [client, liveFilterChannel, liveFilterRoom]);

  const loadDispatches = useCallback(
    async (channelId: string) => {
      if (!channelId) {
        setDispatches([]);
        return;
      }
      const seq = ++dispatchReqSeqRef.current;
      setDispatchesLoading(true);
      setAgentsError(null);
      setAgentsUnavailable(false);
      try {
        const res = await client.listAgentDispatches(channelId);
        if (seq !== dispatchReqSeqRef.current) return;
        setDispatches(res.dispatches);
      } catch (err) {
        if (seq !== dispatchReqSeqRef.current) return;
        if (err instanceof OpsAPIError && err.status === 401) return;
        const classified = classifyMediaError(err);
        if (classified.kind === "unavailable") {
          setAgentsUnavailable(true);
          setDispatches([]);
        } else {
          setAgentsError(classified.message);
        }
      } finally {
        if (seq === dispatchReqSeqRef.current) {
          setDispatchesLoading(false);
        }
      }
    },
    [client],
  );

  useEffect(() => {
    void loadChannels();
  }, [loadChannels]);

  useEffect(() => {
    void loadEgress();
  }, [loadEgress]);

  useEffect(() => {
    void loadIngress();
  }, [loadIngress]);

  useEffect(() => {
    void loadLiveStreams();
  }, [loadLiveStreams]);

  useEffect(() => {
    if (selectedChannelId) {
      void loadDispatches(selectedChannelId);
    }
  }, [selectedChannelId, loadDispatches]);

  const selectedEgressChannel = useMemo(
    () => findChannelByRoomName(channels, egressRoom),
    [channels, egressRoom],
  );
  const egressRoomBlocked = isChannelE2EEBlocked(selectedEgressChannel);

  const selectedIngressChannel = useMemo(
    () => findChannelByRoomName(channels, ingressRoom),
    [channels, ingressRoom],
  );
  const ingressRoomBlocked = isChannelE2EEBlocked(selectedIngressChannel);

  const selectedAgentChannel = useMemo(
    () => channels.find((ch) => ch.id === selectedChannelId) ?? null,
    [channels, selectedChannelId],
  );
  const agentChannelBlocked = isChannelE2EEBlocked(selectedAgentChannel);

  const handleStartEgress = async (event: Event) => {
    event.preventDefault();
    setEgressError(null);
    setEgressNotice(null);
    const check = validateStartEgressInput({
      roomName: egressRoom,
      fileType: egressFileType,
      channel: selectedEgressChannel,
    });
    if (!check.ok) {
      setEgressError(t(locale, `media.validation.${check.code}`));
      return;
    }

    setEgressBusy(true);
    try {
      const res = await client.startEgress(check.roomName, {
        layout: egressLayout.trim() || undefined,
        audio_only: egressAudioOnly,
        filepath: egressFilepath.trim() || undefined,
        file_type: check.fileType,
        reason: egressReason.trim() || undefined,
      });
      setEgressNotice(
        t(locale, "media.egress.notice.started", {
          id: res.egress.egress_id,
          notice: String(res.recording_notice),
        }),
      );
      setEgressLayout("");
      setEgressFilepath("");
      setEgressReason("");
      await loadEgress();
    } catch (err) {
      const classified = classifyMediaError(err);
      if (classified.kind === "unavailable") {
        setEgressUnavailable(true);
      } else if (classified.kind === "e2ee_blocked") {
        setEgressError(
          t(locale, "media.egress.e2eeBlocked", {
            name: selectedEgressChannel?.name ?? check.roomName,
          }),
        );
      } else {
        setEgressError(classified.message);
      }
    } finally {
      setEgressBusy(false);
    }
  };

  const handleCreateIngress = async (event: Event) => {
    event.preventDefault();
    setIngressError(null);
    setIngressNotice(null);
    const check = validateCreateIngressInput({
      inputType: ingressInputType,
      roomName: ingressRoom,
      participantIdentity: ingressIdentity,
      url: ingressUrl,
      channel: selectedIngressChannel,
    });
    if (!check.ok) {
      setIngressError(t(locale, `media.validation.${check.code}`));
      return;
    }

    setIngressBusy(true);
    try {
      const created = await client.createIngress({
        input_type: check.inputType,
        name: ingressName.trim() || undefined,
        room_name: check.roomName,
        participant_identity: check.participantIdentity,
        participant_name: ingressParticipantName.trim() || undefined,
        url: check.url,
        enable_transcoding: ingressTranscoding,
        enabled: ingressEnabled,
        reason: ingressReason.trim() || undefined,
      });
      setIngressNotice(
        t(locale, "media.ingress.notice.created", {
          id: created.ingress_id,
          summary: formatIngressSummary(created),
        }),
      );
      setIngressName("");
      setIngressIdentity("");
      setIngressParticipantName("");
      setIngressUrl("");
      setIngressReason("");
      await loadIngress();
    } catch (err) {
      const classified = classifyMediaError(err);
      if (classified.kind === "unavailable") {
        setIngressUnavailable(true);
      } else if (classified.kind === "e2ee_blocked") {
        setIngressError(
          t(locale, "media.ingress.e2eeBlocked", {
            name: selectedIngressChannel?.name ?? check.roomName,
          }),
        );
      } else {
        setIngressError(classified.message);
      }
    } finally {
      setIngressBusy(false);
    }
  };

  const handleCreateDispatch = async (event: Event) => {
    event.preventDefault();
    setAgentsError(null);
    setAgentsNotice(null);
    const check = validateCreateAgentDispatchInput({
      channel: selectedAgentChannel,
      agentName,
      metadata: agentMetadata,
      attributesText: agentAttributes,
    });
    if (!check.ok) {
      setAgentsError(t(locale, `media.validation.${check.code}`));
      return;
    }
    if (!selectedAgentChannel) return;

    setAgentBusy(true);
    try {
      const created = await client.createAgentDispatch(selectedAgentChannel.id, {
        agent_name: check.agentName,
        metadata: check.metadata,
        attributes: check.attributes,
      });
      setAgentsNotice(
        t(locale, "media.agents.notice.created", {
          agent: created.agent_name,
          id: created.id,
        }),
      );
      setAgentName("");
      setAgentMetadata("");
      setAgentAttributes("");
      await loadDispatches(selectedAgentChannel.id);
    } catch (err) {
      const classified = classifyMediaError(err);
      if (classified.kind === "unavailable") {
        setAgentsUnavailable(true);
      } else if (classified.kind === "e2ee_blocked") {
        setAgentsError(
          t(locale, "media.agents.e2eeBlocked", { name: selectedAgentChannel.name }),
        );
      } else {
        setAgentsError(classified.message);
      }
    } finally {
      setAgentBusy(false);
    }
  };

  const closeDialog = () => {
    if (dialogBusy) return;
    setPendingConfirm(null);
    setDialogError(null);
  };

  const handleConfirm = async () => {
    if (!pendingConfirm) return;
    setDialogBusy(true);
    setDialogError(null);
    try {
      if (pendingConfirm.kind === "stop-egress") {
        const res = await client.stopEgress(pendingConfirm.egress.egress_id);
        setEgressNotice(
          t(locale, "media.egress.notice.stopped", {
            id: res.egress.egress_id,
            notice: String(res.recording_notice),
          }),
        );
        setPendingConfirm(null);
        await loadEgress();
      } else if (pendingConfirm.kind === "delete-ingress") {
        const removed = await client.deleteIngress(pendingConfirm.ingress.ingress_id);
        setIngressNotice(
          t(locale, "media.ingress.notice.deleted", { id: removed.ingress_id }),
        );
        setPendingConfirm(null);
        await Promise.all([loadIngress(), loadLiveStreams()]);
      } else if (pendingConfirm.kind === "stop-live-whip") {
        const targetId = pendingConfirm.stream.ingress_id ?? pendingConfirm.stream.stream_id;
        const removed = await client.deleteIngress(targetId);
        setLiveNotice(
          t(locale, "media.live.notice.stopped", { id: removed.ingress_id }),
        );
        setPendingConfirm(null);
        await Promise.all([loadLiveStreams(), loadIngress()]);
      } else if (pendingConfirm.kind === "delete-dispatch") {
        const res = await client.deleteAgentDispatch(
          pendingConfirm.channelId,
          pendingConfirm.dispatch.id,
        );
        setAgentsNotice(
          t(locale, "media.agents.notice.deleted", { id: res.dispatch_id }),
        );
        setPendingConfirm(null);
        await loadDispatches(pendingConfirm.channelId);
      }
    } catch (err) {
      const classified = classifyMediaError(err);
      setDialogError(classified.message);
    } finally {
      setDialogBusy(false);
    }
  };

  const dialogProps = (() => {
    if (!pendingConfirm) return null;
    if (pendingConfirm.kind === "stop-egress") {
      return {
        title: t(locale, "media.egress.dialog.stopTitle", {
          id: pendingConfirm.egress.egress_id,
        }),
        description: t(locale, "media.egress.dialog.stopDesc", {
          id: pendingConfirm.egress.egress_id,
          room: pendingConfirm.egress.room_name,
        }),
        confirmLabel: t(locale, "media.action.stop"),
      };
    }
    if (pendingConfirm.kind === "delete-ingress") {
      return {
        title: t(locale, "media.ingress.dialog.deleteTitle", {
          id: pendingConfirm.ingress.ingress_id,
        }),
        description: t(locale, "media.ingress.dialog.deleteDesc", {
          id: pendingConfirm.ingress.ingress_id,
          name: pendingConfirm.ingress.name || pendingConfirm.ingress.ingress_id,
          room: pendingConfirm.ingress.room_name,
        }),
        confirmLabel: t(locale, "media.action.delete"),
      };
    }
    if (pendingConfirm.kind === "stop-live-whip") {
      const targetId = pendingConfirm.stream.ingress_id ?? pendingConfirm.stream.stream_id;
      return {
        title: t(locale, "media.live.dialog.stopTitle", { id: targetId }),
        description: t(locale, "media.live.dialog.stopDesc", {
          id: targetId,
          room: pendingConfirm.stream.room_name,
        }),
        confirmLabel: t(locale, "media.live.action.forceStop"),
      };
    }
    return {
      title: t(locale, "media.agents.dialog.deleteTitle", {
        id: pendingConfirm.dispatch.id,
      }),
      description: t(locale, "media.agents.dialog.deleteDesc", {
        id: pendingConfirm.dispatch.id,
        agent: pendingConfirm.dispatch.agent_name,
        room: pendingConfirm.dispatch.room_name,
      }),
      confirmLabel: t(locale, "media.action.delete"),
    };
  })();

  return (
    <div class="ops-stack">
      <div class="callout callout-info" role="note">
        <span>{t(locale, "media.secretNotice")}</span>
        {!isAdmin ? (
          <span class="badge badge-neutral">{t(locale, "rbac.readOnlyBadge")}</span>
        ) : null}
      </div>

      {!isAdmin ? (
        <div class="callout callout-warn" role="status">
          <span>{t(locale, "media.readOnlyNotice", { role })}</span>
        </div>
      ) : null}

      {/* Panel 1: Egress Recordings */}
      <section class="card">
        <div class="section-header">
          <div>
            <h2 class="section-title">{t(locale, "media.egress.title")}</h2>
            <p class="muted-note">{t(locale, "media.egress.subtitle")}</p>
          </div>
          <div class="inline-actions">
            <input
              type="text"
              class="input"
              style={{ width: "180px" }}
              aria-label={t(locale, "media.filter.room")}
              placeholder={t(locale, "media.filter.roomPlaceholder")}
              value={egressFilterRoom}
              onInput={(event) =>
                setEgressFilterRoom((event.currentTarget as HTMLInputElement).value)
              }
            />
            <label class="checkbox-label">
              <input
                type="checkbox"
                checked={egressActiveOnly}
                onChange={(event) =>
                  setEgressActiveOnly((event.currentTarget as HTMLInputElement).checked)
                }
              />
              <span>{t(locale, "media.filter.activeOnly")}</span>
            </label>
            <button
              type="button"
              class="btn btn-compact"
              onClick={() => void loadEgress()}
              disabled={egressLoading}
            >
              {t(locale, "media.action.refresh")}
            </button>
          </div>
        </div>

        {egressUnavailable ? (
          <div class="callout callout-warn" role="status">
            <strong>{t(locale, "media.unavailableTitle")}:</strong>{" "}
            <span>{t(locale, "media.egress.unavailable")}</span>
          </div>
        ) : null}

        {egressError ? (
          <div class="callout callout-danger" role="alert">
            <span>{egressError}</span>
            <button type="button" class="btn btn-compact" onClick={() => setEgressError(null)}>
              {t(locale, "app.dismiss")}
            </button>
          </div>
        ) : null}

        {egressNotice ? (
          <div class="callout callout-info" role="status">
            <span>{egressNotice}</span>
            <button type="button" class="btn btn-compact" onClick={() => setEgressNotice(null)}>
              {t(locale, "app.dismiss")}
            </button>
          </div>
        ) : null}

        {isAdmin && !egressUnavailable ? (
          <form class="ops-form" onSubmit={handleStartEgress}>
            {egressRoomBlocked && selectedEgressChannel ? (
              <div class="callout callout-warn" role="alert">
                <strong>{t(locale, "media.e2eeBlockedTitle")}:</strong>{" "}
                <span>
                  {t(locale, "media.egress.e2eeBlocked", {
                    name: selectedEgressChannel.name,
                  })}
                </span>
              </div>
            ) : null}
            <div class="form-grid">
              <label class="field">
                <span class="field-label">{t(locale, "media.egress.form.room")}</span>
                <select
                  class="select"
                  value={egressRoom}
                  onChange={(event) =>
                    setEgressRoom((event.currentTarget as HTMLSelectElement).value)
                  }
                >
                  {channels.length === 0 ? (
                    <option value="">{t(locale, "media.agents.noChannels")}</option>
                  ) : (
                    channels.map((ch) => (
                      <option key={ch.id} value={ch.room_name} disabled={Boolean(ch.e2ee_enabled)}>
                        {ch.name} ({ch.room_name}){ch.e2ee_enabled ? ` [${t(locale, "media.e2eeBadge")}]` : ""}
                      </option>
                    ))
                  )}
                </select>
              </label>

              <label class="field">
                <span class="field-label">{t(locale, "media.egress.form.fileType")}</span>
                <select
                  class="select"
                  value={egressFileType}
                  onChange={(event) =>
                    setEgressFileType((event.currentTarget as HTMLSelectElement).value)
                  }
                >
                  {EGRESS_FILE_TYPES.map((ft) => (
                    <option key={ft} value={ft}>
                      {ft}
                    </option>
                  ))}
                </select>
              </label>

              <label class="field">
                <span class="field-label">{t(locale, "media.egress.form.layout")}</span>
                <input
                  type="text"
                  class="input"
                  placeholder={t(locale, "media.egress.form.layoutPlaceholder")}
                  value={egressLayout}
                  onInput={(event) =>
                    setEgressLayout((event.currentTarget as HTMLInputElement).value)
                  }
                />
              </label>

              <label class="field">
                <span class="field-label">{t(locale, "media.egress.form.filepath")}</span>
                <input
                  type="text"
                  class="input mono"
                  placeholder={t(locale, "media.egress.form.filepathPlaceholder")}
                  value={egressFilepath}
                  onInput={(event) =>
                    setEgressFilepath((event.currentTarget as HTMLInputElement).value)
                  }
                />
              </label>

              <label class="field">
                <span class="field-label">{t(locale, "media.egress.form.reason")}</span>
                <input
                  type="text"
                  class="input"
                  value={egressReason}
                  onInput={(event) =>
                    setEgressReason((event.currentTarget as HTMLInputElement).value)
                  }
                />
              </label>
            </div>
            <div class="form-footer">
              <label class="checkbox-label">
                <input
                  type="checkbox"
                  checked={egressAudioOnly}
                  onChange={(event) =>
                    setEgressAudioOnly((event.currentTarget as HTMLInputElement).checked)
                  }
                />
                <span>{t(locale, "media.egress.form.audioOnly")}</span>
              </label>
              <button
                type="submit"
                class="btn btn-primary btn-auto"
                disabled={egressBusy || egressRoomBlocked || !egressRoom}
              >
                {t(locale, "media.egress.form.submit")}
              </button>
            </div>
          </form>
        ) : null}

        <div class="table-wrap">
          <table class="data-table">
            <thead>
              <tr>
                <th>{t(locale, "media.egress.col.id")}</th>
                <th>{t(locale, "media.col.room")}</th>
                <th>{t(locale, "media.col.status")}</th>
                <th>{t(locale, "media.egress.col.started")}</th>
                <th>{t(locale, "media.egress.col.ended")}</th>
                <th>{t(locale, "media.col.error")}</th>
                {isAdmin ? <th>{t(locale, "media.col.actions")}</th> : null}
              </tr>
            </thead>
            <tbody>
              {egressItems.length === 0 ? (
                <tr>
                  <td colSpan={isAdmin ? 7 : 6} style={{ color: "var(--text-muted)" }}>
                    {egressLoading ? t(locale, "app.loading") : t(locale, "media.egress.empty")}
                  </td>
                </tr>
              ) : (
                egressItems.map((item) => {
                  const active = isEgressActive(item.status);
                  return (
                    <tr key={item.egress_id}>
                      <td class="mono">{item.egress_id}</td>
                      <td class="mono">{item.room_name}</td>
                      <td>
                        <span class={badgeClass(getEgressStatusTone(item.status))}>
                          {item.status}
                        </span>
                      </td>
                      <td class="mono">{formatTimestamp(item.started_at)}</td>
                      <td class="mono">{formatTimestamp(item.ended_at ?? item.updated_at)}</td>
                      <td>{item.error || "—"}</td>
                      {isAdmin ? (
                        <td>
                          {active ? (
                            <button
                              type="button"
                              class="btn btn-compact btn-danger"
                              onClick={() => {
                                setDialogError(null);
                                setPendingConfirm({ kind: "stop-egress", egress: item });
                              }}
                            >
                              {t(locale, "media.action.stop")}
                            </button>
                          ) : (
                            <span style={{ color: "var(--text-subtle)" }}>—</span>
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

      {/* Panel 2: Ingress Endpoints */}
      <section class="card">
        <div class="section-header">
          <div>
            <h2 class="section-title">{t(locale, "media.ingress.title")}</h2>
            <p class="muted-note">{t(locale, "media.ingress.subtitle")}</p>
          </div>
          <div class="inline-actions">
            <input
              type="text"
              class="input"
              style={{ width: "180px" }}
              aria-label={t(locale, "media.filter.room")}
              placeholder={t(locale, "media.filter.roomPlaceholder")}
              value={ingressFilterRoom}
              onInput={(event) =>
                setIngressFilterRoom((event.currentTarget as HTMLInputElement).value)
              }
            />
            <button
              type="button"
              class="btn btn-compact"
              onClick={() => void loadIngress()}
              disabled={ingressLoading}
            >
              {t(locale, "media.action.refresh")}
            </button>
          </div>
        </div>

        {ingressUnavailable ? (
          <div class="callout callout-warn" role="status">
            <strong>{t(locale, "media.unavailableTitle")}:</strong>{" "}
            <span>{t(locale, "media.ingress.unavailable")}</span>
          </div>
        ) : null}

        {ingressError ? (
          <div class="callout callout-danger" role="alert">
            <span>{ingressError}</span>
            <button type="button" class="btn btn-compact" onClick={() => setIngressError(null)}>
              {t(locale, "app.dismiss")}
            </button>
          </div>
        ) : null}

        {ingressNotice ? (
          <div class="callout callout-info" role="status">
            <span>{ingressNotice}</span>
            <button type="button" class="btn btn-compact" onClick={() => setIngressNotice(null)}>
              {t(locale, "app.dismiss")}
            </button>
          </div>
        ) : null}

        {isAdmin && !ingressUnavailable ? (
          <form class="ops-form" onSubmit={handleCreateIngress}>
            {ingressRoomBlocked && selectedIngressChannel ? (
              <div class="callout callout-warn" role="alert">
                <strong>{t(locale, "media.e2eeBlockedTitle")}:</strong>{" "}
                <span>
                  {t(locale, "media.ingress.e2eeBlocked", {
                    name: selectedIngressChannel.name,
                  })}
                </span>
              </div>
            ) : null}
            <div class="form-grid">
              <label class="field">
                <span class="field-label">{t(locale, "media.ingress.form.type")}</span>
                <select
                  class="select"
                  value={ingressInputType}
                  onChange={(event) =>
                    setIngressInputType(
                      (event.currentTarget as HTMLSelectElement).value as IngressInputType,
                    )
                  }
                >
                  {INGRESS_INPUT_TYPES.map((type) => (
                    <option key={type} value={type}>
                      {type}
                    </option>
                  ))}
                </select>
              </label>

              <label class="field">
                <span class="field-label">{t(locale, "media.ingress.form.name")}</span>
                <input
                  type="text"
                  class="input"
                  placeholder={t(locale, "media.ingress.form.namePlaceholder")}
                  value={ingressName}
                  onInput={(event) =>
                    setIngressName((event.currentTarget as HTMLInputElement).value)
                  }
                />
              </label>

              <label class="field">
                <span class="field-label">{t(locale, "media.ingress.form.room")}</span>
                <select
                  class="select"
                  value={ingressRoom}
                  onChange={(event) =>
                    setIngressRoom((event.currentTarget as HTMLSelectElement).value)
                  }
                >
                  {channels.length === 0 ? (
                    <option value="">{t(locale, "media.agents.noChannels")}</option>
                  ) : (
                    channels.map((ch) => (
                      <option key={ch.id} value={ch.room_name} disabled={Boolean(ch.e2ee_enabled)}>
                        {ch.name} ({ch.room_name}){ch.e2ee_enabled ? ` [${t(locale, "media.e2eeBadge")}]` : ""}
                      </option>
                    ))
                  )}
                </select>
              </label>

              <label class="field">
                <span class="field-label">{t(locale, "media.ingress.form.identity")}</span>
                <input
                  type="text"
                  class="input mono"
                  placeholder={t(locale, "media.ingress.form.identityPlaceholder")}
                  value={ingressIdentity}
                  onInput={(event) =>
                    setIngressIdentity((event.currentTarget as HTMLInputElement).value)
                  }
                />
              </label>

              <label class="field">
                <span class="field-label">{t(locale, "media.ingress.form.participantName")}</span>
                <input
                  type="text"
                  class="input"
                  value={ingressParticipantName}
                  onInput={(event) =>
                    setIngressParticipantName((event.currentTarget as HTMLInputElement).value)
                  }
                />
              </label>

              {ingressInputType === "URL_INPUT" ? (
                <label class="field">
                  <span class="field-label">{t(locale, "media.ingress.form.url")}</span>
                  <input
                    type="text"
                    class="input mono"
                    placeholder={t(locale, "media.ingress.form.urlPlaceholder")}
                    value={ingressUrl}
                    onInput={(event) =>
                      setIngressUrl((event.currentTarget as HTMLInputElement).value)
                    }
                  />
                </label>
              ) : null}

              <label class="field">
                <span class="field-label">{t(locale, "media.ingress.form.reason")}</span>
                <input
                  type="text"
                  class="input"
                  value={ingressReason}
                  onInput={(event) =>
                    setIngressReason((event.currentTarget as HTMLInputElement).value)
                  }
                />
              </label>
            </div>
            <div class="form-footer">
              <div class="inline-actions">
                <label class="checkbox-label">
                  <input
                    type="checkbox"
                    checked={ingressTranscoding}
                    onChange={(event) =>
                      setIngressTranscoding((event.currentTarget as HTMLInputElement).checked)
                    }
                  />
                  <span>{t(locale, "media.ingress.form.transcoding")}</span>
                </label>
                <label class="checkbox-label">
                  <input
                    type="checkbox"
                    checked={ingressEnabled}
                    onChange={(event) =>
                      setIngressEnabled((event.currentTarget as HTMLInputElement).checked)
                    }
                  />
                  <span>{t(locale, "media.ingress.form.enabled")}</span>
                </label>
              </div>
              <button
                type="submit"
                class="btn btn-primary btn-auto"
                disabled={ingressBusy || ingressRoomBlocked || !ingressRoom}
              >
                {t(locale, "media.ingress.form.submit")}
              </button>
            </div>
          </form>
        ) : null}

        <div class="table-wrap">
          <table class="data-table">
            <thead>
              <tr>
                <th>{t(locale, "media.ingress.col.id")}</th>
                <th>{t(locale, "media.ingress.col.name")}</th>
                <th>{t(locale, "media.ingress.col.type")}</th>
                <th>{t(locale, "media.col.room")}</th>
                <th>{t(locale, "media.ingress.col.participant")}</th>
                <th>{t(locale, "media.ingress.col.enabled")}</th>
                <th>{t(locale, "media.ingress.col.streamKey")}</th>
                <th>{t(locale, "media.col.status")}</th>
                {isAdmin ? <th>{t(locale, "media.col.actions")}</th> : null}
              </tr>
            </thead>
            <tbody>
              {ingressItems.length === 0 ? (
                <tr>
                  <td colSpan={isAdmin ? 9 : 8} style={{ color: "var(--text-muted)" }}>
                    {ingressLoading ? t(locale, "app.loading") : t(locale, "media.ingress.empty")}
                  </td>
                </tr>
              ) : (
                ingressItems.map((item) => (
                  <tr key={item.ingress_id}>
                    <td class="mono">{item.ingress_id}</td>
                    <td>{item.name || "—"}</td>
                    <td class="mono">{item.input_type}</td>
                    <td class="mono">{item.room_name}</td>
                    <td class="mono">{item.participant_identity}</td>
                    <td>
                      <span class={item.enabled ? "badge badge-ok" : "badge badge-neutral"}>
                        {item.enabled
                          ? t(locale, "media.ingress.enabled.yes")
                          : t(locale, "media.ingress.enabled.no")}
                      </span>
                    </td>
                    <td>
                      <span class={item.has_stream_key ? "badge badge-info" : "badge badge-neutral"}>
                        {item.has_stream_key
                          ? t(locale, "media.ingress.streamKey.configured")
                          : t(locale, "media.ingress.streamKey.none")}
                      </span>
                    </td>
                    <td>
                      <span class={badgeClass(getIngressStatusTone(item.status))}>
                        {item.status || "—"}
                      </span>
                    </td>
                    {isAdmin ? (
                      <td>
                        <button
                          type="button"
                          class="btn btn-compact btn-danger"
                          onClick={() => {
                            setDialogError(null);
                            setPendingConfirm({ kind: "delete-ingress", ingress: item });
                          }}
                        >
                          {t(locale, "media.action.delete")}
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

      {/* Panel 2.5: Channel Live Streams */}
      <section class="card">
        <div class="section-header">
          <div>
            <h2 class="section-title">{t(locale, "media.live.title")}</h2>
            <p class="muted-note">{t(locale, "media.live.subtitle")}</p>
          </div>
          <div class="inline-actions">
            <input
              type="text"
              class="input"
              style={{ width: "160px" }}
              aria-label={t(locale, "media.live.filter.channel")}
              placeholder={t(locale, "media.live.filter.channelPlaceholder")}
              value={liveFilterChannel}
              onInput={(event) =>
                setLiveFilterChannel((event.currentTarget as HTMLInputElement).value)
              }
            />
            <input
              type="text"
              class="input"
              style={{ width: "180px" }}
              aria-label={t(locale, "media.filter.room")}
              placeholder={t(locale, "media.filter.roomPlaceholder")}
              value={liveFilterRoom}
              onInput={(event) =>
                setLiveFilterRoom((event.currentTarget as HTMLInputElement).value)
              }
            />
            <button
              type="button"
              class="btn btn-compact"
              onClick={() => void loadLiveStreams()}
              disabled={liveLoading}
            >
              {t(locale, "media.action.refresh")}
            </button>
          </div>
        </div>

        {liveError ? (
          <div class="callout callout-danger" role="alert">
            <span>{liveError}</span>
            <button type="button" class="btn btn-compact" onClick={() => setLiveError(null)}>
              {t(locale, "app.dismiss")}
            </button>
          </div>
        ) : null}

        {liveNotice ? (
          <div class="callout callout-info" role="status">
            <span>{liveNotice}</span>
            <button type="button" class="btn btn-compact" onClick={() => setLiveNotice(null)}>
              {t(locale, "app.dismiss")}
            </button>
          </div>
        ) : null}

        <div class="table-wrap">
          <table class="data-table">
            <thead>
              <tr>
                <th>{t(locale, "media.live.col.source")}</th>
                <th>{t(locale, "media.col.room")}</th>
                <th>{t(locale, "media.ingress.col.participant")}</th>
                <th>{t(locale, "media.live.col.owner")}</th>
                <th>{t(locale, "media.col.status")}</th>
                <th>{t(locale, "media.live.col.preset")}</th>
                <th>{t(locale, "media.ingress.col.streamKey")}</th>
                <th>{t(locale, "media.live.col.started")}</th>
                {isAdmin ? <th>{t(locale, "media.col.actions")}</th> : null}
              </tr>
            </thead>
            <tbody>
              {liveItems.length === 0 ? (
                <tr>
                  <td colSpan={isAdmin ? 9 : 8} style={{ color: "var(--text-muted)" }}>
                    {liveLoading ? t(locale, "app.loading") : t(locale, "media.live.empty")}
                  </td>
                </tr>
              ) : (
                liveItems.map((stream) => (
                  <tr key={`${stream.room_name}:${stream.stream_id}`}>
                    <td class="mono">{stream.source}</td>
                    <td class="mono">{stream.room_name}</td>
                    <td class="mono">{stream.participant_identity}</td>
                    <td class="mono">{stream.owner_identity || "—"}</td>
                    <td>
                      <span class={badgeClass(getLiveStreamStatusTone(stream.status))}>
                        {stream.status}
                      </span>
                    </td>
                    <td class="mono">{stream.preset || "—"}</td>
                    <td>
                      <span class={stream.has_stream_key ? "badge badge-info" : "badge badge-neutral"}>
                        {stream.has_stream_key
                          ? t(locale, "media.ingress.streamKey.configured")
                          : t(locale, "media.ingress.streamKey.none")}
                      </span>
                    </td>
                    <td class="mono">{formatTimestamp(stream.started_at)}</td>
                    {isAdmin ? (
                      <td>
                        {stream.source === "whip" && (stream.ingress_id || stream.stream_id) ? (
                          <button
                            type="button"
                            class="btn btn-compact btn-danger"
                            onClick={() => {
                              setDialogError(null);
                              setPendingConfirm({ kind: "stop-live-whip", stream });
                            }}
                          >
                            {t(locale, "media.live.action.forceStop")}
                          </button>
                        ) : (
                          <span style={{ color: "var(--text-subtle)" }}>—</span>
                        )}
                      </td>
                    ) : null}
                  </tr>
                ))
              )}
            </tbody>
          </table>
        </div>
      </section>

      {/* Panel 3: Channel Agent Dispatches */}
      <section class="card">
        <div class="section-header">
          <div>
            <h2 class="section-title">{t(locale, "media.agents.title")}</h2>
            <p class="muted-note">{t(locale, "media.agents.subtitle")}</p>
          </div>
          <div class="inline-actions">
            <select
              class="select select-compact"
              aria-label={t(locale, "media.agents.form.channel")}
              value={selectedChannelId}
              onChange={(event) =>
                setSelectedChannelId((event.currentTarget as HTMLSelectElement).value)
              }
            >
              {channels.length === 0 ? (
                <option value="">{t(locale, "media.agents.noChannels")}</option>
              ) : (
                channels.map((ch) => (
                  <option key={ch.id} value={ch.id}>
                    {ch.name} ({ch.id}){ch.e2ee_enabled ? ` [${t(locale, "media.e2eeBadge")}]` : ""}
                  </option>
                ))
              )}
            </select>
            <button
              type="button"
              class="btn btn-compact"
              onClick={() => void loadDispatches(selectedChannelId)}
              disabled={dispatchesLoading || !selectedChannelId}
            >
              {t(locale, "media.action.refresh")}
            </button>
          </div>
        </div>

        {agentsUnavailable ? (
          <div class="callout callout-warn" role="status">
            <strong>{t(locale, "media.unavailableTitle")}:</strong>{" "}
            <span>{t(locale, "media.agents.unavailable")}</span>
          </div>
        ) : null}

        {agentChannelBlocked && selectedAgentChannel ? (
          <div class="callout callout-warn" role="alert">
            <strong>{t(locale, "media.e2eeBlockedTitle")}:</strong>{" "}
            <span>
              {t(locale, "media.agents.e2eeBlocked", { name: selectedAgentChannel.name })}
            </span>
          </div>
        ) : null}

        {agentsError ? (
          <div class="callout callout-danger" role="alert">
            <span>{agentsError}</span>
            <button type="button" class="btn btn-compact" onClick={() => setAgentsError(null)}>
              {t(locale, "app.dismiss")}
            </button>
          </div>
        ) : null}

        {agentsNotice ? (
          <div class="callout callout-info" role="status">
            <span>{agentsNotice}</span>
            <button type="button" class="btn btn-compact" onClick={() => setAgentsNotice(null)}>
              {t(locale, "app.dismiss")}
            </button>
          </div>
        ) : null}

        {isAdmin && !agentsUnavailable ? (
          <form class="ops-form" onSubmit={handleCreateDispatch}>
            <div class="form-grid">
              <label class="field">
                <span class="field-label">{t(locale, "media.agents.form.agentName")}</span>
                <input
                  type="text"
                  class="input mono"
                  placeholder={t(locale, "media.agents.form.agentNamePlaceholder")}
                  value={agentName}
                  onInput={(event) =>
                    setAgentName((event.currentTarget as HTMLInputElement).value)
                  }
                />
              </label>

              <label class="field">
                <span class="field-label">{t(locale, "media.agents.form.metadata")}</span>
                <input
                  type="text"
                  class="input mono"
                  placeholder={t(locale, "media.agents.form.metadataPlaceholder")}
                  value={agentMetadata}
                  onInput={(event) =>
                    setAgentMetadata((event.currentTarget as HTMLInputElement).value)
                  }
                />
              </label>

              <label class="field">
                <span class="field-label">{t(locale, "media.agents.form.attributes")}</span>
                <textarea
                  class="input textarea mono"
                  rows={2}
                  placeholder={t(locale, "media.agents.form.attributesPlaceholder")}
                  value={agentAttributes}
                  onInput={(event) =>
                    setAgentAttributes((event.currentTarget as HTMLTextAreaElement).value)
                  }
                />
              </label>
            </div>
            <div class="form-footer">
              <span />
              <button
                type="submit"
                class="btn btn-primary btn-auto"
                disabled={agentBusy || agentChannelBlocked || !selectedChannelId}
              >
                {t(locale, "media.agents.form.submit")}
              </button>
            </div>
          </form>
        ) : null}

        <div class="table-wrap">
          <table class="data-table">
            <thead>
              <tr>
                <th>{t(locale, "media.agents.col.id")}</th>
                <th>{t(locale, "media.agents.col.agentName")}</th>
                <th>{t(locale, "media.col.room")}</th>
                <th>{t(locale, "media.agents.col.details")}</th>
                <th>{t(locale, "media.agents.col.created")}</th>
                {isAdmin ? <th>{t(locale, "media.col.actions")}</th> : null}
              </tr>
            </thead>
            <tbody>
              {dispatches.length === 0 ? (
                <tr>
                  <td colSpan={isAdmin ? 6 : 5} style={{ color: "var(--text-muted)" }}>
                    {dispatchesLoading ? t(locale, "app.loading") : t(locale, "media.agents.empty")}
                  </td>
                </tr>
              ) : (
                dispatches.map((dispatch) => (
                  <tr key={dispatch.id}>
                    <td class="mono">{dispatch.id}</td>
                    <td class="mono">{dispatch.agent_name}</td>
                    <td class="mono">{dispatch.room_name}</td>
                    <td class="mono">{formatAgentDispatchSummary(dispatch)}</td>
                    <td class="mono">{formatTimestamp(dispatch.created_at)}</td>
                    {isAdmin ? (
                      <td>
                        <button
                          type="button"
                          class="btn btn-compact btn-danger"
                          onClick={() => {
                            setDialogError(null);
                            setPendingConfirm({
                              kind: "delete-dispatch",
                              channelId: selectedChannelId,
                              dispatch,
                            });
                          }}
                        >
                          {t(locale, "media.action.delete")}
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

      {pendingConfirm && dialogProps ? (
        <ConfirmDialog
          open={true}
          locale={locale}
          title={dialogProps.title}
          description={dialogProps.description}
          confirmLabel={dialogProps.confirmLabel}
          tone="danger"
          showReason={false}
          busy={dialogBusy}
          error={dialogError}
          onConfirm={() => handleConfirm()}
          onCancel={closeDialog}
        />
      ) : null}
    </div>
  );
}
