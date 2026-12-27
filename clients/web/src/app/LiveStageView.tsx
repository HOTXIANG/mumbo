import { useEffect, useRef, useState } from "preact/hooks";
import type { LiveStream, VideoQoSSnapshot } from "../index.ts";
import {
  formatLivePresetLabel,
  formatLiveStreamSourceTag,
  formatSplitNodeBadgeLabel,
  getActiveLiveStreams,
  getChannelMaxConcurrentStreams,
} from "./state.ts";
import type { WebAppViewState } from "./state.ts";
import {
  IconAlert,
  IconBranch,
  IconBroadcast,
  IconClose,
  IconFullscreen,
  IconGauge,
  IconPip,
  IconPlay,
  IconScreenShare,
  IconSpeaker,
  IconSpeakerOff,
  IconStop,
  IconTheater,
} from "./Icons.tsx";

interface LiveStageViewProps {
  state: WebAppViewState;
  channelId: string;
  channelName: string;
  onWatchStream: (streamId: string) => void;
  onStopWatching: (streamId?: string) => void;
  onSelectStream: (streamId: string) => void;
  onSetStreamAudio: (streamId: string, volume: number, muted: boolean) => void;
  onStopScreenShare: () => void;
  onRetrySplitStream?: () => void;
  onAttachVideo: (trackSid: string, element: HTMLMediaElement) => boolean;
  onDetachVideo: (trackSid: string, element?: HTMLMediaElement) => void;
  resolveTrackSid: (streamId: string) => string | null;
  onRefreshVideoQoS: () => void;
}

function formatStreamTitle(stream: LiveStream): string {
  const custom = stream.title?.trim();
  if (custom) return custom;
  return stream.source === "whip"
    ? `${stream.participant_identity} (WHIP)`
    : `${stream.participant_identity} · Screen`;
}

function formatBitrate(kbps: number | null | undefined): string {
  if (typeof kbps !== "number" || !Number.isFinite(kbps) || kbps < 0) return "—";
  if (kbps >= 1000) return `${(kbps / 1000).toFixed(1)} Mbps`;
  return `${Math.round(kbps)} kbps`;
}

function formatLoss(ratio: number | null | undefined): string {
  if (typeof ratio !== "number" || !Number.isFinite(ratio) || ratio < 0) return "—";
  return `${(ratio * 100).toFixed(1)}%`;
}

function formatResolution(qos: VideoQoSSnapshot | null): string {
  if (qos?.width && qos?.height) return `${qos.width}×${qos.height}`;
  return "—";
}

interface StageVideoElementProps {
  trackSid: string | null;
  muted: boolean;
  className: string;
  onAttachVideo: (trackSid: string, element: HTMLMediaElement) => boolean;
  onDetachVideo: (trackSid: string, element?: HTMLMediaElement) => void;
  videoRefOut?: { current: HTMLVideoElement | null };
  onHasVideoChange?: (attached: boolean) => void;
}

function StageVideoElement({
  trackSid,
  muted,
  className,
  onAttachVideo,
  onDetachVideo,
  videoRefOut,
  onHasVideoChange,
}: StageVideoElementProps) {
  const elRef = useRef<HTMLVideoElement | null>(null);

  useEffect(() => {
    const el = elRef.current;
    if (videoRefOut) videoRefOut.current = el;
    if (!el || !trackSid) {
      onHasVideoChange?.(false);
      return;
    }
    const attached = onAttachVideo(trackSid, el);
    onHasVideoChange?.(attached);
    return () => {
      onDetachVideo(trackSid, el);
    };
  }, [trackSid, onAttachVideo, onDetachVideo, onHasVideoChange, videoRefOut]);

  return (
    <video
      ref={elRef}
      class={className}
      autoPlay
      playsInline
      muted={muted}
    />
  );
}

export function LiveStageView({
  state,
  channelId,
  channelName,
  onWatchStream,
  onStopWatching,
  onSelectStream,
  onSetStreamAudio,
  onStopScreenShare,
  onRetrySplitStream,
  onAttachVideo,
  onDetachVideo,
  resolveTrackSid,
  onRefreshVideoQoS,
}: LiveStageViewProps) {
  const [theaterMode, setTheaterMode] = useState(false);
  const [floatingPip, setFloatingPip] = useState(false);
  const [showStatsHud, setShowStatsHud] = useState(false);
  const [videoAttached, setVideoAttached] = useState(false);
  const stageRef = useRef<HTMLDivElement | null>(null);
  const videoRef = useRef<HTMLVideoElement | null>(null);

  const channelStreams = state.liveStreamsByChannel[channelId] ?? [];
  const activeStreams = getActiveLiveStreams(channelStreams);
  const channelLiveConfig = state.liveConfigByChannel[channelId];
  const channelRecord = state.channels.find((c) => c.id === channelId);
  const maxStreams = getChannelMaxConcurrentStreams(channelLiveConfig);
  const visibleStreams = activeStreams.slice(0, Math.max(maxStreams, state.subscribedStreamIds.length));

  const isJoinedChannel = state.joinedChannelId === channelId;
  const isSplitChannel = Boolean(
    (isJoinedChannel && state.isStreamRoomSplit) ||
      channelLiveConfig?.streamSplit ||
      channelRecord?.stream_split,
  );
  const voiceNodeRegion =
    (isJoinedChannel ? state.activeVoiceNodeRegion : null) ??
    channelRecord?.voice_node_region ??
    null;
  const streamNodeRegion =
    (isJoinedChannel ? state.activeStreamNodeRegion : null) ??
    channelLiveConfig?.streamNodeRegion ??
    channelRecord?.stream_node_region ??
    null;
  const splitBadgeLabel = isSplitChannel ? formatSplitNodeBadgeLabel(streamNodeRegion) : null;
  const splitStreamError =
    isJoinedChannel && state.splitStreamStatus === "failed" ? state.splitStreamError : null;

  const subscribedInChannel = visibleStreams.filter((s) =>
    state.subscribedStreamIds.includes(s.stream_id),
  );
  const isWatchingAny = subscribedInChannel.length > 0;
  const primaryStream =
    subscribedInChannel.find((s) => s.stream_id === state.watchedStreamId) ??
    subscribedInChannel[0] ??
    null;

  const isLocalBroadcastInChannel =
    state.isScreenSharing && isJoinedChannel;

  useEffect(() => {
    if (!showStatsHud || !isWatchingAny) return;
    onRefreshVideoQoS();
    const timer = setInterval(onRefreshVideoQoS, 2000);
    return () => clearInterval(timer);
  }, [showStatsHud, isWatchingAny, onRefreshVideoQoS]);

  if (visibleStreams.length === 0 && !isLocalBroadcastInChannel && !splitStreamError) {
    return null;
  }

  const renderSplitBadge = (isError = false) => {
    if (!splitBadgeLabel) return null;
    return (
      <span
        class={`split-node-badge${isError ? " error" : ""}`}
        aria-label={isError ? `${splitBadgeLabel} unavailable` : splitBadgeLabel}
      >
        {isError ? <IconAlert size={11} /> : <IconBranch size={11} />}
        <span>{splitBadgeLabel}</span>
      </span>
    );
  };

  const renderSplitErrorBanner = () => {
    if (!splitStreamError) return null;
    return (
      <div class="split-stream-error-banner" role="alert">
        <span class="split-stream-error-icon" aria-hidden="true">
          <IconAlert size={16} />
        </span>
        <div class="split-stream-error-body">
          <div class="split-stream-error-title-row">
            <strong>Live-Stream node unavailable</strong>
            {renderSplitBadge(true)}
          </div>
          <p class="split-stream-error-copy">
            Voice remains connected. {splitStreamError}
          </p>
        </div>
        {onRetrySplitStream && (
          <button
            type="button"
            class="split-stream-retry-btn"
            onClick={onRetrySplitStream}
          >
            Retry
          </button>
        )}
      </div>
    );
  };

  const handleTogglePip = async () => {
    const el = videoRef.current;
    const doc = document as Document & {
      pictureInPictureElement?: Element | null;
      exitPictureInPicture?: () => Promise<void>;
    };
    const videoWithPip = el as
      | (HTMLVideoElement & { requestPictureInPicture?: () => Promise<unknown> })
      | null;
    if (videoWithPip && typeof videoWithPip.requestPictureInPicture === "function") {
      try {
        if (doc.pictureInPictureElement === videoWithPip && doc.exitPictureInPicture) {
          await doc.exitPictureInPicture();
          setFloatingPip(false);
          return;
        }
        await videoWithPip.requestPictureInPicture();
        return;
      } catch {
        // Fallback to in-page floating mini-player below.
      }
    }
    setFloatingPip((prev) => !prev);
  };

  const handleToggleFullscreen = async () => {
    const stageEl = stageRef.current;
    if (!stageEl) return;
    try {
      if (document.fullscreenElement === stageEl) {
        await document.exitFullscreen();
      } else if (typeof stageEl.requestFullscreen === "function") {
        await stageEl.requestFullscreen();
      }
    } catch {
      // Ignore fullscreen rejections from browser permissions.
    }
  };

  // On-demand watch shelf (default before clicking Watch).
  if (!isWatchingAny) {
    return (
      <section class="live-stage-shell" aria-label={`Live streams in ${channelName}`}>
        {renderSplitErrorBanner()}
        {(visibleStreams.length > 0 || isLocalBroadcastInChannel) && (
          <div class="live-ondemand-shelf">
            <div class="live-ondemand-header">
              <div class="live-ondemand-title-group">
                <span class="live-badge-pill" aria-label={visibleStreams.length === 1 ? "1 live stream active" : `${visibleStreams.length} live streams active`}>
                  <span class="live-badge-dot" aria-hidden="true" />
                  {visibleStreams.length > 1 ? `LIVE ${visibleStreams.length}` : "LIVE"}
                </span>
                <strong>
                  {visibleStreams.length > 0
                    ? `${visibleStreams.length} live in ${channelName}`
                    : `Sharing screen in ${channelName}`}
                </strong>
                {renderSplitBadge(Boolean(splitStreamError))}
              </div>

            <div class="live-ondemand-actions">
              {visibleStreams.length > 0 && (
                <span class="live-ondemand-hint">On-demand · click Watch to subscribe</span>
              )}
              {isLocalBroadcastInChannel && (
                <button
                  type="button"
                  class="live-stop-share-btn"
                  onClick={onStopScreenShare}
                  aria-label="Stop sharing screen"
                >
                  <IconStop size={11} />
                  <span>Stop Sharing</span>
                </button>
              )}
            </div>
          </div>

          {visibleStreams.length > 0 && (
            <div class="live-ondemand-cards">
              {visibleStreams.map((stream) => {
                const title = formatStreamTitle(stream);
                const isWhip = stream.source === "whip";
                const subtitle = `${isWhip ? "WHIP" : "Screen"} · ${formatLivePresetLabel(stream.preset)}`;
                return (
                  <div key={stream.stream_id} class="live-ondemand-card">
                    <div class={`live-ondemand-icon${isWhip ? " whip" : " screen"}`} aria-hidden="true">
                      {isWhip ? <IconBroadcast size={18} /> : <IconScreenShare size={18} />}
                    </div>
                    <div class="live-ondemand-meta">
                      <strong title={title}>{title}</strong>
                      <span>{subtitle}</span>
                    </div>
                    <button
                      type="button"
                      class="live-watch-btn"
                      onClick={() => onWatchStream(stream.stream_id)}
                      aria-label={`Watch ${title}`}
                    >
                      Watch
                    </button>
                  </div>
                );
              })}
            </div>
          )}
          </div>
        )}
      </section>
    );
  }

  // Active stage mode.
  const activeTitle = primaryStream ? formatStreamTitle(primaryStream) : "Live Preview";
  const activeTrackSid = primaryStream ? resolveTrackSid(primaryStream.stream_id) : null;
  const activeQos = activeTrackSid ? (state.videoQosByTrackSid[activeTrackSid] ?? null) : null;
  const audioMix = primaryStream
    ? (state.streamAudioById[primaryStream.stream_id] ?? { volume: 1, muted: false })
    : { volume: 1, muted: false };
  const volPct = Math.round(audioMix.volume * 100);
  const secondaryStreams = visibleStreams.filter(
    (s) => s.stream_id !== primaryStream?.stream_id,
  );
  const stageClass = `live-stage-player${theaterMode ? " theater" : ""}${floatingPip ? " pip" : ""}`;

  return (
    <section class="live-stage-shell" aria-label={`Active live stage in ${channelName}`}>
      {renderSplitErrorBanner()}
      {isLocalBroadcastInChannel && (
        <div class="live-local-share-bar" role="status">
          <span class="live-badge-pill">
            <span class="live-badge-dot" aria-hidden="true" />
            SHARING
          </span>
          <span>You are sharing your screen to #{channelName}</span>
          <button
            type="button"
            class="live-stop-share-btn"
            onClick={onStopScreenShare}
            aria-label="Stop sharing screen"
          >
            <IconStop size={11} />
            <span>Stop Sharing</span>
          </button>
        </div>
      )}

      {primaryStream && (
        <div class={stageClass} ref={stageRef}>
          <StageVideoElement
            trackSid={activeTrackSid}
            muted={audioMix.muted || state.isDeafened}
            className={`live-stage-video${videoAttached ? " attached" : ""}`}
            onAttachVideo={onAttachVideo}
            onDetachVideo={onDetachVideo}
            videoRefOut={videoRef}
            onHasVideoChange={setVideoAttached}
          />

          {!videoAttached && (
            <div class="live-stage-placeholder" aria-hidden="true">
              <div class="live-stage-placeholder-icon">
                <IconPlay size={22} />
              </div>
              <span>{primaryStream.status === "buffering" ? "Buffering stream…" : "Live Preview"}</span>
            </div>
          )}

          {/* Top-left frosted header pill */}
          <div class="live-stage-header-pill">
            <span class="live-badge-dot" aria-hidden="true" />
            <span class="live-stage-source-tag">
              {formatLiveStreamSourceTag(primaryStream.source)}
            </span>
            <span class="live-stage-title" title={activeTitle}>
              {activeTitle}
            </span>
            <span class="live-stage-res-badge">
              {activeQos?.width && activeQos?.height
                ? `${activeQos.width}×${activeQos.height}`
                : formatLivePresetLabel(primaryStream.preset)}
            </span>
            {renderSplitBadge(Boolean(splitStreamError))}
          </div>

          {/* Top-right frosted controls pill */}
          <div class="live-stage-controls-pill" role="toolbar" aria-label="Stage controls">
            <button
              type="button"
              class={`live-stage-ctrl-btn${showStatsHud ? " active" : ""}`}
              onClick={() => setShowStatsHud((prev) => !prev)}
              aria-label="Show stream stats"
              aria-pressed={showStatsHud}
              title="Stream stats"
            >
              <IconGauge size={14} />
            </button>
            <button
              type="button"
              class={`live-stage-ctrl-btn${theaterMode ? " active" : ""}`}
              onClick={() => setTheaterMode((prev) => !prev)}
              aria-label={theaterMode ? "Exit Theatre Mode" : "Enter Theatre Mode"}
              aria-pressed={theaterMode}
              title={theaterMode ? "Exit Theatre Mode" : "Theatre Mode"}
            >
              <IconTheater size={14} />
            </button>
            <button
              type="button"
              class={`live-stage-ctrl-btn${floatingPip ? " active" : ""}`}
              onClick={() => void handleTogglePip()}
              aria-label="Enter Picture in Picture"
              aria-pressed={floatingPip}
              title="Picture in Picture"
            >
              <IconPip size={14} />
            </button>
            <button
              type="button"
              class="live-stage-ctrl-btn"
              onClick={() => void handleToggleFullscreen()}
              aria-label="Open Fullscreen"
              title="Fullscreen"
            >
              <IconFullscreen size={14} />
            </button>
            <button
              type="button"
              class="live-stage-ctrl-btn"
              onClick={() => onStopWatching(primaryStream.stream_id)}
              aria-label={`Stop watching ${activeTitle}`}
              title="Stop watching"
            >
              <IconClose size={13} />
            </button>
          </div>

          {/* Bottom-left toggleable QoS stats HUD */}
          {showStatsHud && (
            <div class="live-stats-hud" role="region" aria-label="Stream statistics">
              <div class="live-stats-hud-head">
                <span>STREAM STATS</span>
                <span class="live-stats-codec">
                  {activeQos?.codec ? `VIDEO/${activeQos.codec}` : "VIDEO/—"}
                </span>
              </div>
              <div class="live-stats-hud-row">
                <div>
                  <label>RES</label>
                  <span>{formatResolution(activeQos)}</span>
                </div>
                <div>
                  <label>FPS</label>
                  <span>{activeQos?.fps ?? "—"}</span>
                </div>
                <div>
                  <label>BITRATE</label>
                  <span>{formatBitrate(activeQos?.bitrate_kbps)}</span>
                </div>
              </div>
              <div class="live-stats-hud-row">
                <div>
                  <label>LOSS</label>
                  <span>{formatLoss(activeQos?.packet_loss_ratio)}</span>
                </div>
                <div>
                  <label>JITTER</label>
                  <span>
                    {typeof activeQos?.jitter_ms === "number"
                      ? `${activeQos.jitter_ms.toFixed(1)} ms`
                      : "—"}
                  </span>
                </div>
                <div>
                  <label>RTT</label>
                  <span>
                    {typeof activeQos?.rtt_ms === "number"
                      ? `${Math.round(activeQos.rtt_ms)} ms`
                      : "—"}
                  </span>
                </div>
                <div>
                  <label>LAYER</label>
                  <span>{activeQos?.layer ?? "—"}</span>
                </div>
              </div>
              {(voiceNodeRegion || streamNodeRegion || isSplitChannel) && (
                <div class="live-stats-hud-row">
                  <div>
                    <label>VOICE NODE</label>
                    <span>{voiceNodeRegion ?? "default"}</span>
                  </div>
                  <div>
                    <label>STREAM NODE</label>
                    <span>{streamNodeRegion ?? (isSplitChannel ? "split" : "shared")}</span>
                  </div>
                </div>
              )}
            </div>
          )}

          {/* Bottom-right independent stream audio pill */}
          <div class="live-audio-pill" role="group" aria-label={`Stream audio for ${activeTitle}`}>
            <button
              type="button"
              class={`live-audio-mute-btn${audioMix.muted || state.isDeafened ? " muted" : ""}`}
              onClick={() =>
                onSetStreamAudio(primaryStream.stream_id, audioMix.volume, !audioMix.muted)
              }
              aria-label={
                audioMix.muted
                  ? `Unmute stream audio for ${activeTitle}`
                  : `Mute stream audio for ${activeTitle}`
              }
              aria-pressed={audioMix.muted}
            >
              {audioMix.muted || state.isDeafened ? (
                <IconSpeakerOff size={14} />
              ) : (
                <IconSpeaker size={14} />
              )}
            </button>
            <input
              type="range"
              min={0}
              max={2}
              step={0.05}
              value={audioMix.volume}
              aria-label={`Stream volume for ${activeTitle}`}
              onInput={(e) => {
                const raw = Number((e.currentTarget as HTMLInputElement).value);
                onSetStreamAudio(primaryStream.stream_id, raw, false);
              }}
            />
            <span class="live-audio-pct">{volPct}%</span>
          </div>
        </div>
      )}

      {/* Multi-stream thumbnail switcher (up to max_concurrent_streams) */}
      {secondaryStreams.length > 0 && (
        <div class="live-thumb-strip" role="list" aria-label="Other active streams">
          {secondaryStreams.map((stream) => {
            const title = formatStreamTitle(stream);
            const isSub = state.subscribedStreamIds.includes(stream.stream_id);
            const trackSid = isSub ? resolveTrackSid(stream.stream_id) : null;
            return (
              <button
                key={stream.stream_id}
                type="button"
                role="listitem"
                class={`live-thumb-card${isSub ? " subscribed" : ""}`}
                onClick={() => (isSub ? onSelectStream(stream.stream_id) : onWatchStream(stream.stream_id))}
                aria-label={isSub ? `Switch to ${title}` : `Watch ${title}`}
              >
                {isSub && trackSid ? (
                  <StageVideoElement
                    trackSid={trackSid}
                    muted={true}
                    className="live-thumb-video"
                    onAttachVideo={onAttachVideo}
                    onDetachVideo={onDetachVideo}
                  />
                ) : (
                  <div class="live-thumb-placeholder">
                    {stream.source === "whip" ? (
                      <IconBroadcast size={14} />
                    ) : (
                      <IconScreenShare size={14} />
                    )}
                    <span>{isSub ? "Live" : "Watch"}</span>
                  </div>
                )}
                <div class="live-thumb-label">
                  <span class="live-thumb-src">{formatLiveStreamSourceTag(stream.source)}</span>
                  <span class="live-thumb-title">{title}</span>
                </div>
              </button>
            );
          })}
        </div>
      )}
    </section>
  );
}
