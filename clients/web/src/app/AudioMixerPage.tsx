import { useEffect, useRef, useState } from "preact/hooks";
import { isMixerServiceIdentity } from "../index.ts";
import {
  AUDIO_MIX_UI_COPY,
  MIXER_SIDEBAR_BREAKPOINT_PX,
  REMOTE_USER_FX_CATALOG,
  SERVER_MIX_VOLUME_MAX,
  VOLUME_MAX,
  VOLUME_MIN,
  computeMixerTrackDisplayLevel,
  formattedDbfs,
  parseRemoteUserMixerTrackId,
  remoteUserMixerTrackId,
  resolveEffectiveLocalIdentity,
  resolvePerUserAudioMixControlState,
  snapParticipantVolumeGain,
} from "./state.ts";
import type {
  LocalMicPreviewState,
  MixerTrackId,
  MixerTrackState,
  RemoteUserFxKind,
  WebAppViewState,
} from "./state.ts";
import { AudioMeterBar } from "./AudioMeterBar.tsx";
import { AudioMixRouteBadge, PerUserAudioMixSection } from "./AudioMixUI.tsx";
import { ScrollEdgeOverlays, useScrollEdges } from "./useScrollEdges.tsx";
import {
  IconAlert,
  IconChevronLeft,
  IconClose,
  IconSettings,
  IconSpeakerOff,
  IconUser,
  IconWaveform,
} from "./Icons.tsx";

interface AudioMixerPageProps {
  state: WebAppViewState;
  getLocalMicPreviewState?: () => LocalMicPreviewState;
  subscribeLocalMicPreview?: (listener: (preview: LocalMicPreviewState) => void) => () => void;
  onBackToChannels: () => void;
  onOpenAudioPreferences: () => void;
  onSelectTrack: (trackId: MixerTrackId) => void;
  onUpdateTrack: (
    trackId: MixerTrackId,
    partial: Partial<Pick<MixerTrackState, "gain" | "muted" | "bypassed">>,
  ) => void;
  onResetTracks: () => void;
  onUpdateParticipantAudio?: (
    participantId: string,
    partial: { gain?: number; muted?: boolean; split?: boolean },
  ) => void;
  onResetParticipantAudio?: (participantId: string) => void;
  onSwitchToServerMixed?: () => void;
  onAddRemoteUserFx?: (participantId: string, kind: RemoteUserFxKind) => void;
  onToggleRemoteUserFx?: (participantId: string, pluginId: string, enabled?: boolean) => void;
  onRemoveRemoteUserFx?: (participantId: string, pluginId: string) => void;
}

function mixerMonitorStatus(
  connectionStatus: WebAppViewState["connectionState"]["status"],
  preview: LocalMicPreviewState,
): {
  label: string;
  tone: "green" | "orange" | "neutral";
} {
  if (connectionStatus === "connected") {
    return { label: "Active Voice Call", tone: "green" };
  }
  switch (preview.status) {
    case "active":
      return { label: "Local Monitor · Zero network uplink", tone: "green" };
    case "starting":
      return { label: "Starting local monitor…", tone: "neutral" };
    case "denied":
    case "error":
      return { label: "Microphone unavailable", tone: "orange" };
    default:
      return { label: "Mic Standby", tone: "neutral" };
  }
}

export function AudioMixerPage({
  state,
  getLocalMicPreviewState,
  subscribeLocalMicPreview,
  onBackToChannels,
  onOpenAudioPreferences,
  onSelectTrack,
  onUpdateTrack,
  onResetTracks,
  onUpdateParticipantAudio,
  onResetParticipantAudio,
  onSwitchToServerMixed,
  onAddRemoteUserFx,
  onToggleRemoteUserFx,
  onRemoveRemoteUserFx,
}: AudioMixerPageProps) {
  const [liveMicPreview, setLiveMicPreview] = useState<LocalMicPreviewState>(() =>
    getLocalMicPreviewState ? getLocalMicPreviewState() : state.localMicPreview,
  );
  const preview = subscribeLocalMicPreview ? liveMicPreview : state.localMicPreview;

  useEffect(() => {
    if (!subscribeLocalMicPreview) return;
    return subscribeLocalMicPreview(setLiveMicPreview);
  }, [subscribeLocalMicPreview]);
  const [wideLayout, setWideLayout] = useState<boolean>(() =>
    typeof window !== "undefined" ? window.innerWidth >= MIXER_SIDEBAR_BREAKPOINT_PX : true,
  );
  const sidebarRef = useRef<HTMLElement | null>(null);
  const detailRef = useRef<HTMLDivElement | null>(null);
  const { edges: sidebarEdges } = useScrollEdges(sidebarRef, {
    hasContent: state.mixerTracks.length > 0,
    deps: [wideLayout, state.mixerTracks.length],
  });
  const { edges: detailEdges } = useScrollEdges(detailRef, {
    hasContent: true,
    deps: [state.selectedMixerTrackId, wideLayout],
  });

  useEffect(() => {
    const onResize = () => setWideLayout(window.innerWidth >= MIXER_SIDEBAR_BREAKPOINT_PX);
    window.addEventListener("resize", onResize);
    return () => window.removeEventListener("resize", onResize);
  }, []);

  const localIdentity = resolveEffectiveLocalIdentity({
    activeJoinTokenIdentity: state.activeJoinTokenIdentity,
    accountSummary: state.accountSummary,
    identity: state.identity,
  });
  const remoteUsers = state.participants
    .filter(
      (p) =>
        p.channel_id === state.joinedChannelId &&
        !p.hidden &&
        !isMixerServiceIdentity(p.identity, state.audioMix.mixerIdentity) &&
        (!localIdentity || p.identity !== localIdentity),
    )
    .sort((a, b) => {
      const aName = (a.display_name || a.identity).toLowerCase();
      const bName = (b.display_name || b.identity).toLowerCase();
      if (aName !== bName) return aName < bName ? -1 : 1;
      return a.identity.localeCompare(b.identity);
    });

  const inVoice = state.connectionState.status === "connected";
  const serverSupportsAudioMix = Boolean(state.serverInfo?.capabilities?.server_audio_mix);
  const selectedRemoteIdentity = parseRemoteUserMixerTrackId(state.selectedMixerTrackId);
  const selectedRemoteUser = selectedRemoteIdentity
    ? remoteUsers.find((p) => p.identity === selectedRemoteIdentity) ?? null
    : null;
  const selectedTrack =
    state.mixerTracks.find((t) => t.id === state.selectedMixerTrackId) ?? state.mixerTracks[0];
  const status = mixerMonitorStatus(state.connectionState.status, preview);
  const rawInputLevel = state.isMuted || state.isDeafened ? 0 : preview.level;
  const showPermissionBanner =
    preview.status === "denied" || preview.status === "error";

  const selectedLevel = computeMixerTrackDisplayLevel(selectedTrack, rawInputLevel);
  const selectedLevelPct = Math.round(selectedLevel * 100);
  const selectedLevelDbfs = formattedDbfs(selectedLevel, { showInfinityAtFloor: true });
  const selectedGainPct = Math.round(selectedTrack.gain * 100);
  const detailHeaderTitle = selectedRemoteUser
    ? selectedRemoteUser.display_name || selectedRemoteUser.identity
    : selectedTrack.name;

  const selectedRemotePref = selectedRemoteUser
    ? state.participantAudio[selectedRemoteUser.identity] ?? { gain: 1, muted: false }
    : null;
  const selectedRemotePlugins = selectedRemoteUser
    ? state.remoteUserFxByIdentity[selectedRemoteUser.identity] ?? []
    : [];
  const selectedRemoteControl = selectedRemoteUser
    ? resolvePerUserAudioMixControlState({
        participantIdentity: selectedRemoteUser.identity,
        preference: selectedRemotePref ?? undefined,
        audioMix: state.audioMix,
        preferredMode: state.audioPrefs.downlinkAudioMode,
        isE2EEChannel: state.e2eeEnabled,
        isConnectedToServer: state.serverConnected,
        serverSupportsAudioMix,
        isInVoiceChannel: inVoice,
      })
    : null;

  return (
    <main class="mixer-page" aria-label="Audio Plugin Mixer">
      {!wideLayout && (
        <header
          class="mixer-header"
          data-glass-surface="static-chrome"
          data-glass-role="toolbar"
        >
          <div class="mixer-header-left">
            <button
              type="button"
              class="mixer-back-btn"
              aria-label="Back to Channels"
              onClick={onBackToChannels}
            >
              <IconChevronLeft size={14} />
              <span>Channels</span>
            </button>

            <div class="mixer-title-block">
              <div class="mixer-title-row">
                <IconWaveform size={15} />
                <h2>Audio Plugin Mixer</h2>
              </div>
              <div class="mixer-status-row">
                <span class={`mixer-status-dot ${status.tone}`} aria-hidden="true" />
                <span class="mixer-status-label">{status.label}</span>
              </div>
            </div>
          </div>

          <button
            type="button"
            class="btn-glass-pill"
            onClick={onOpenAudioPreferences}
            aria-label="Open Audio Preferences"
          >
            <IconSettings size={13} />
            <span>Audio Settings</span>
          </button>
        </header>
      )}

      {!wideLayout && showPermissionBanner && (
        <div class="mixer-banner-wrap">
          <div class="permission-banner" role="alert">
            <IconAlert size={15} />
            <span>
              {preview.permissionError ??
                "Microphone permission denied. Local meter is paused; track routing remains editable."}
            </span>
          </div>
        </div>
      )}

      <div class={`mixer-body${wideLayout ? " wide" : " compact"}`}>
        {wideLayout ? (
          <div class="mixer-split-sidebar">
            <div class="mixer-sidebar-header">
              <button
                type="button"
                class="mixer-back-btn"
                aria-label="Back to Channels"
                onClick={onBackToChannels}
              >
                <IconChevronLeft size={14} />
                <span>Channels</span>
              </button>
              <div class="mixer-sidebar-title">
                <IconWaveform size={14} />
                <span>Mixer</span>
              </div>
            </div>
            <div class="scroll-edge-host mixer-sidebar-scroll-host">
              <aside
                ref={sidebarRef}
                class="mixer-track-sidebar"
                role="tablist"
                aria-label="Mixer tracks"
              >
                {state.mixerTracks.map((track) => {
                  const isSelected = !selectedRemoteUser && track.id === selectedTrack.id;
                  const trackLevel = computeMixerTrackDisplayLevel(track, rawInputLevel);
                  const trackPct = Math.round(trackLevel * 100);
                  const gainPct = Math.round(track.gain * 100);

                  return (
                    <button
                      key={track.id}
                      type="button"
                      role="tab"
                      aria-selected={isSelected}
                      class={`mixer-track-item${isSelected ? " selected" : ""}${track.muted ? " muted" : ""}`}
                      onClick={() => onSelectTrack(track.id)}
                    >
                      <div class="mixer-track-top">
                        <span class="mixer-track-badge">{track.badge}</span>
                        <span class="mixer-track-name">{track.name}</span>
                        <span class="mono-val mixer-track-pct">{gainPct}%</span>
                      </div>
                      <AudioMeterBar
                        level={trackLevel}
                        lowerThreshold={state.audioPrefs.vadLowerThreshold}
                        upperThreshold={state.audioPrefs.vadUpperThreshold}
                        heightPx={8}
                        muted={track.muted || state.isMuted || state.isDeafened}
                        gateOpen={preview.gateOpen}
                        label={`${track.name} level ${trackPct}%`}
                      />
                      <div class="mixer-track-meta">
                        <span class="mixer-send-badge">{track.sendRoute}</span>
                        {track.muted && (
                          <span class="mixer-flag-pill muted">
                            <IconSpeakerOff size={10} /> M
                          </span>
                        )}
                        {track.bypassed && <span class="mixer-flag-pill">BYP</span>}
                      </div>
                    </button>
                  );
                })}

                {remoteUsers.length > 0 && (
                  <>
                    <hr class="audio-mix-divider" />
                    <div class="mixer-remote-section-label">
                      {AUDIO_MIX_UI_COPY.remoteUsersSectionLabel}
                    </div>
                    {remoteUsers.map((member) => {
                      const trackId = remoteUserMixerTrackId(member.identity);
                      const isSelected = state.selectedMixerTrackId === trackId;
                      const pref = state.participantAudio[member.identity] ?? {
                        gain: 1,
                        muted: false,
                      };
                      const plugins = state.remoteUserFxByIdentity[member.identity] ?? [];
                      const enabledPluginCount = plugins.filter((p) => p.enabled).length;
                      const control = resolvePerUserAudioMixControlState({
                        participantIdentity: member.identity,
                        preference: pref,
                        audioMix: state.audioMix,
                        preferredMode: state.audioPrefs.downlinkAudioMode,
                        isE2EEChannel: state.e2eeEnabled,
                        isConnectedToServer: state.serverConnected,
                        serverSupportsAudioMix,
                        isInVoiceChannel: inVoice,
                      });
                      const memberLabel = member.display_name || member.identity;

                      return (
                        <button
                          key={trackId}
                          type="button"
                          role="tab"
                          aria-selected={isSelected}
                          aria-label={`${memberLabel}, ${control.badgeLabel}`}
                          class={`mixer-track-item mixer-remote-track-item${isSelected ? " selected" : ""}${pref.muted ? " muted" : ""}`}
                          onClick={() => onSelectTrack(trackId)}
                        >
                          <div class="mixer-track-top">
                            <span class="mixer-track-badge">USR</span>
                            <span class="mixer-track-name">{memberLabel}</span>
                            {enabledPluginCount > 0 && (
                              <span
                                class={`mixer-plugin-count-pill${isSelected ? " on-accent" : ""}`}
                                aria-label={`${enabledPluginCount} enabled effects`}
                              >
                                {enabledPluginCount}
                              </span>
                            )}
                          </div>
                          <div class="mixer-track-meta">
                            <AudioMixRouteBadge
                              kind={control.badgeKind}
                              isPending={control.isPending}
                              isOnAccentBackground={isSelected}
                            />
                            {pref.muted && (
                              <span class="mixer-flag-pill muted">
                                <IconSpeakerOff size={10} /> M
                              </span>
                            )}
                          </div>
                        </button>
                      );
                    })}
                  </>
                )}
              </aside>
              <ScrollEdgeOverlays edges={sidebarEdges} />
            </div>
            <footer class="mixer-sidebar-footer" aria-label="Audio buffer format">
              <span class="mixer-sidebar-footer-label">Buffer</span>
              <span class="mono-val mixer-format-label">256f · 48 kHz</span>
            </footer>
          </div>
        ) : (
          <div class="scroll-edge-host mixer-strip-scroll-host">
            <aside
              ref={sidebarRef}
              class="mixer-track-strip"
              role="tablist"
              aria-label="Mixer tracks"
            >
              {state.mixerTracks.map((track) => {
                const isSelected = !selectedRemoteUser && track.id === selectedTrack.id;
                const trackLevel = computeMixerTrackDisplayLevel(track, rawInputLevel);
                const trackPct = Math.round(trackLevel * 100);
                const gainPct = Math.round(track.gain * 100);

                return (
                  <button
                    key={track.id}
                    type="button"
                    role="tab"
                    aria-selected={isSelected}
                    class={`mixer-track-item${isSelected ? " selected" : ""}${track.muted ? " muted" : ""}`}
                    onClick={() => onSelectTrack(track.id)}
                  >
                    <div class="mixer-track-top">
                      <span class="mixer-track-badge">{track.badge}</span>
                      <span class="mixer-track-name">{track.name}</span>
                      <span class="mono-val mixer-track-pct">{gainPct}%</span>
                    </div>
                    <AudioMeterBar
                      level={trackLevel}
                      lowerThreshold={state.audioPrefs.vadLowerThreshold}
                      upperThreshold={state.audioPrefs.vadUpperThreshold}
                      heightPx={8}
                      muted={track.muted || state.isMuted || state.isDeafened}
                      gateOpen={preview.gateOpen}
                      label={`${track.name} level ${trackPct}%`}
                    />
                    <div class="mixer-track-meta">
                      <span class="mixer-send-badge">{track.sendRoute}</span>
                      {track.muted && (
                        <span class="mixer-flag-pill muted">
                          <IconSpeakerOff size={10} /> M
                        </span>
                      )}
                      {track.bypassed && <span class="mixer-flag-pill">BYP</span>}
                    </div>
                  </button>
                );
              })}

              {remoteUsers.map((member) => {
                const trackId = remoteUserMixerTrackId(member.identity);
                const isSelected = state.selectedMixerTrackId === trackId;
                const pref = state.participantAudio[member.identity] ?? {
                  gain: 1,
                  muted: false,
                };
                const control = resolvePerUserAudioMixControlState({
                  participantIdentity: member.identity,
                  preference: pref,
                  audioMix: state.audioMix,
                  preferredMode: state.audioPrefs.downlinkAudioMode,
                  isE2EEChannel: state.e2eeEnabled,
                  isConnectedToServer: state.serverConnected,
                  serverSupportsAudioMix,
                  isInVoiceChannel: inVoice,
                });
                const memberLabel = member.display_name || member.identity;

                return (
                  <button
                    key={trackId}
                    type="button"
                    role="tab"
                    aria-selected={isSelected}
                    aria-label={`${memberLabel}, ${control.badgeLabel}`}
                    class={`mixer-track-item mixer-remote-track-item${isSelected ? " selected" : ""}${pref.muted ? " muted" : ""}`}
                    onClick={() => onSelectTrack(trackId)}
                  >
                    <div class="mixer-track-top">
                      <span class="mixer-track-badge">USR</span>
                      <span class="mixer-track-name">{memberLabel}</span>
                    </div>
                    <div class="mixer-track-meta">
                      <AudioMixRouteBadge
                        kind={control.badgeKind}
                        isPending={control.isPending}
                        isOnAccentBackground={isSelected}
                      />
                    </div>
                  </button>
                );
              })}
            </aside>
          </div>
        )}

        <div class="mixer-split-detail">
          {wideLayout && (
            <header class="mixer-detail-header">
              <div class="mixer-detail-title-group">
                <h2>{detailHeaderTitle}</h2>
                <div class="mixer-status-row">
                  <span class={`mixer-status-dot ${status.tone}`} aria-hidden="true" />
                  <span class="mixer-status-label">{status.label}</span>
                </div>
              </div>
              <button
                type="button"
                class="btn-glass-pill"
                onClick={onOpenAudioPreferences}
                aria-label="Open Audio Preferences"
              >
                <IconSettings size={13} />
                <span>Audio Settings</span>
              </button>
            </header>
          )}

          {wideLayout && showPermissionBanner && (
            <div class="mixer-banner-wrap">
              <div class="permission-banner" role="alert">
                <IconAlert size={15} />
                <span>
                  {preview.permissionError ??
                    "Microphone permission denied. Local meter is paused; track routing remains editable."}
                </span>
              </div>
            </div>
          )}

          <div class="scroll-edge-host mixer-detail-scroll-host">
            <div ref={detailRef} class="mixer-detail">
              {selectedRemoteUser && selectedRemotePref && selectedRemoteControl ? (
                <>
                  <section class="mixer-remote-header-card">
                    <div class="mixer-remote-header-title">
                      <span class="mixer-remote-user-icon" aria-hidden="true">
                        <IconUser size={16} />
                      </span>
                      <h3>{detailHeaderTitle}</h3>
                    </div>
                    <PerUserAudioMixSection
                      control={selectedRemoteControl}
                      onSetManualSplit={(split) =>
                        onUpdateParticipantAudio?.(selectedRemoteUser.identity, { split })
                      }
                      onSwitchToServerMixed={() => onSwitchToServerMixed?.()}
                    />
                  </section>

                  <section class="mixer-card">
                    <h4 class="mixer-section-label">Track Controls</h4>
                    <div class="prefs-slider-block">
                      <div class="prefs-slider-header">
                        <label for="mixer-remote-user-gain">Local Volume</label>
                        <div class="prefs-slider-val-row">
                          <span
                            class={`mono-val${
                              Math.round(selectedRemotePref.gain * 100) > 100
                                ? " tone-warn"
                                : Math.round(selectedRemotePref.gain * 100) === 100
                                  ? " tone-accent"
                                  : ""
                            }`}
                          >
                            {Math.round(selectedRemotePref.gain * 100)}%
                          </span>
                          {Math.round(selectedRemotePref.gain * 100) !== 100 && (
                            <button
                              type="button"
                              class="prefs-reset-btn"
                              onClick={() =>
                                onUpdateParticipantAudio?.(selectedRemoteUser.identity, {
                                  gain: 1.0,
                                })
                              }
                            >
                              100%
                            </button>
                          )}
                        </div>
                      </div>
                      <input
                        id="mixer-remote-user-gain"
                        type="range"
                        min={VOLUME_MIN}
                        max={SERVER_MIX_VOLUME_MAX}
                        step={0.01}
                        value={selectedRemotePref.gain}
                        onInput={(e) => {
                          const raw = Number((e.currentTarget as HTMLInputElement).value);
                          onUpdateParticipantAudio?.(selectedRemoteUser.identity, {
                            gain: snapParticipantVolumeGain(raw, SERVER_MIX_VOLUME_MAX),
                          });
                        }}
                      />
                    </div>

                    <div class="mixer-toggle-row">
                      <button
                        type="button"
                        class={`btn-glass-pill${selectedRemotePref.muted ? " active-red" : ""}`}
                        aria-pressed={selectedRemotePref.muted}
                        onClick={() =>
                          onUpdateParticipantAudio?.(selectedRemoteUser.identity, {
                            muted: !selectedRemotePref.muted,
                          })
                        }
                      >
                        {selectedRemotePref.muted ? "Muted" : "Mute"}
                      </button>
                      <button
                        type="button"
                        class="btn-glass-pill"
                        onClick={() =>
                          onResetParticipantAudio?.(selectedRemoteUser.identity)
                        }
                      >
                        Reset Default
                      </button>
                    </div>
                  </section>

                  <section class="mixer-card">
                    <div class="mixer-card-header">
                      <h4 class="mixer-section-label">Local Effects</h4>
                      <span class="prefs-caption">Auto-splits track when enabled</span>
                    </div>

                    {selectedRemoteControl.badgeKind === "server_mix" && (
                      <p class="prefs-caption">
                        {AUDIO_MIX_UI_COPY.trackInServerMixFxNote}
                      </p>
                    )}

                    <div class="mixer-fx-add-row">
                      {REMOTE_USER_FX_CATALOG.map((item) => (
                        <button
                          key={item.kind}
                          type="button"
                          class="btn-glass-pill"
                          onClick={() =>
                            onAddRemoteUserFx?.(selectedRemoteUser.identity, item.kind)
                          }
                        >
                          + {item.name}
                        </button>
                      ))}
                    </div>

                    {selectedRemotePlugins.length > 0 ? (
                      <div
                        class={`mixer-fx-list${
                          selectedRemoteControl.badgeKind === "server_mix" ? " dimmed" : ""
                        }`}
                      >
                        {selectedRemotePlugins.map((plugin) => (
                          <div key={plugin.id} class="mixer-fx-row">
                            <label class="mixer-fx-toggle">
                              <input
                                type="checkbox"
                                checked={plugin.enabled}
                                onChange={(e) =>
                                  onToggleRemoteUserFx?.(
                                    selectedRemoteUser.identity,
                                    plugin.id,
                                    (e.currentTarget as HTMLInputElement).checked,
                                  )
                                }
                              />
                              <span>{plugin.name}</span>
                            </label>
                            <button
                              type="button"
                              class="btn-ghost"
                              aria-label={`Remove ${plugin.name}`}
                              onClick={() =>
                                onRemoveRemoteUserFx?.(
                                  selectedRemoteUser.identity,
                                  plugin.id,
                                )
                              }
                            >
                              <IconClose size={12} />
                            </button>
                          </div>
                        ))}
                      </div>
                    ) : (
                      <p class="prefs-caption">
                        No local effects attached. Adding an enabled effect automatically splits
                        this speaker from Server Mix.
                      </p>
                    )}
                  </section>
                </>
              ) : (
                <>
              <section class="mixer-card">
                <div class="mixer-card-header">
                  <div>
                    <div class="mixer-selected-title">
                      <span class="mixer-track-badge large">{selectedTrack.badge}</span>
                      <h3>{selectedTrack.name}</h3>
                    </div>
                    <p class="prefs-caption">{selectedTrack.role}</p>
                  </div>
                  <span class="mixer-send-badge large">{selectedTrack.sendRoute}</span>
                </div>

                <div class="mixer-meter-section">
                  <div class="prefs-slider-header">
                    <span class="mixer-section-label">Track Meter</span>
                    <span class="mono-val">
                      {selectedTrack.muted ? "Muted" : `${selectedLevelDbfs} (${selectedLevelPct}%)`}
                    </span>
                  </div>
                  <AudioMeterBar
                    level={selectedLevel}
                    lowerThreshold={state.audioPrefs.vadLowerThreshold}
                    upperThreshold={state.audioPrefs.vadUpperThreshold}
                    heightPx={24}
                    muted={selectedTrack.muted || state.isMuted || state.isDeafened}
                    gateOpen={preview.gateOpen}
                    label={`${selectedTrack.name} live meter`}
                  />
                </div>
              </section>

              <section class="mixer-card">
                <h4 class="mixer-section-label">Track Controls</h4>
                <div class="prefs-slider-block">
                  <div class="prefs-slider-header">
                    <label for="mixer-track-gain">Track Gain</label>
                    <div class="prefs-slider-val-row">
                      <span class={`mono-val${selectedGainPct === 100 ? " tone-accent" : ""}`}>
                        {selectedGainPct}%
                      </span>
                      {selectedGainPct !== 100 && (
                        <button
                          type="button"
                          class="prefs-reset-btn"
                          onClick={() => onUpdateTrack(selectedTrack.id, { gain: 1.0 })}
                        >
                          100%
                        </button>
                      )}
                    </div>
                  </div>
                  <input
                    id="mixer-track-gain"
                    type="range"
                    min={VOLUME_MIN}
                    max={VOLUME_MAX}
                    step={0.01}
                    value={selectedTrack.gain}
                    onInput={(e) =>
                      onUpdateTrack(selectedTrack.id, {
                        gain: Number((e.currentTarget as HTMLInputElement).value),
                      })
                    }
                  />
                </div>

                <div class="mixer-toggle-row">
                  <button
                    type="button"
                    class={`btn-glass-pill${selectedTrack.muted ? " active-red" : ""}`}
                    aria-pressed={selectedTrack.muted}
                    onClick={() => onUpdateTrack(selectedTrack.id, { muted: !selectedTrack.muted })}
                  >
                    {selectedTrack.muted ? "Muted" : "Mute"}
                  </button>
                  <button
                    type="button"
                    class={`btn-glass-pill${selectedTrack.bypassed ? " active-orange" : ""}`}
                    aria-pressed={selectedTrack.bypassed}
                    onClick={() =>
                      onUpdateTrack(selectedTrack.id, { bypassed: !selectedTrack.bypassed })
                    }
                  >
                    {selectedTrack.bypassed ? "Bypassed" : "Bypass"}
                  </button>
                </div>
              </section>

              <section class="mixer-card">
                <div class="mixer-card-header">
                  <h4 class="mixer-section-label">Plugin Chain</h4>
                  <span class="prefs-caption">Zero-latency browser routing</span>
                </div>
                <p class="prefs-caption">
                  {selectedTrack.bypassed
                    ? "Processing bypassed — unity gain pass-through active."
                    : "Native Web Audio processing bus ready. Local monitor never transmits to the voice channel."}
                </p>
              </section>
                </>
              )}
            </div>
            <ScrollEdgeOverlays edges={detailEdges} />
          </div>

          <footer class="mixer-preset-bar">
            <button
              type="button"
              class="btn-glass-pill"
              aria-label="Restore Previous Chain"
              title="Restore Previous Chain"
              onClick={onResetTracks}
            >
              Restore
            </button>
            {!wideLayout && <span class="mono-val mixer-format-label">48 kHz · 256f</span>}
          </footer>
        </div>
      </div>
    </main>
  );
}
