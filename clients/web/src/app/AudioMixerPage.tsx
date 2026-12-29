import { useEffect, useRef, useState } from "preact/hooks";
import {
  MIXER_SIDEBAR_BREAKPOINT_PX,
  VOLUME_MAX,
  VOLUME_MIN,
  computeMixerTrackDisplayLevel,
  formattedDbfs,
} from "./state.ts";
import type {
  LocalMicPreviewState,
  MixerTrackId,
  MixerTrackState,
  WebAppViewState,
} from "./state.ts";
import { AudioMeterBar } from "./AudioMeterBar.tsx";
import { ScrollEdgeOverlays, useScrollEdges } from "./useScrollEdges.tsx";
import {
  IconAlert,
  IconChevronLeft,
  IconSettings,
  IconSpeakerOff,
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
                  const isSelected = track.id === selectedTrack.id;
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
                const isSelected = track.id === selectedTrack.id;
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
            </aside>
          </div>
        )}

        <div class="mixer-split-detail">
          {wideLayout && (
            <header class="mixer-detail-header">
              <div class="mixer-detail-title-group">
                <h2>{selectedTrack.name}</h2>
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
