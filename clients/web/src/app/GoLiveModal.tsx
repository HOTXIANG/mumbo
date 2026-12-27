import { useEffect, useRef, useState } from "preact/hooks";
import type { LiveStreamPreset, ScreenSharePreset } from "../index.ts";
import {
  DEFAULT_MAX_CONCURRENT_STREAMS,
  formatLivePresetLabel,
  formatSplitNodeBadgeLabel,
  getActiveLiveStreams,
} from "./state.ts";
import type { GoLiveTab, WebAppViewState } from "./state.ts";
import {
  IconAlert,
  IconBranch,
  IconBroadcast,
  IconCheck,
  IconClock,
  IconCopy,
  IconEye,
  IconEyeOff,
  IconLock,
  IconRefresh,
  IconScreenShare,
  IconShieldCheck,
  IconStop,
} from "./Icons.tsx";
import { ScrollEdgeOverlays, useScrollEdges } from "./useScrollEdges.tsx";

interface GoLiveModalProps {
  state: WebAppViewState;
  onSelectTab: (tab: GoLiveTab) => void;
  onStartScreenShare: (preset: ScreenSharePreset, includeAudio: boolean, showCursor: boolean) => Promise<boolean>;
  onStopScreenShare: () => Promise<void>;
  onCreateWhip: (title?: string, preset?: LiveStreamPreset, password?: string) => Promise<{ ok: boolean; error?: string; code?: string }>;
  onStopWhip: (ingressId: string) => Promise<{ ok: boolean; error?: string }>;
  onResetWhip: (title?: string, preset?: LiveStreamPreset, password?: string) => Promise<{ ok: boolean; error?: string; code?: string }>;
  onClose: () => void;
}

const SCREEN_SHARE_PRESET_INFO: Record<ScreenSharePreset, string> = {
  "720p30": "Smooth and efficient (1280×720 @ 30 fps, up to 2.5 Mbps).",
  "1080p60": "Crisp motion (1920×1080 @ 60 fps, up to 6 Mbps).",
  source: "Native display resolution & detail (up to 8 Mbps).",
};

const MASKED_KEY_PLACEHOLDER = "••••••••••••••••••••••••";

function formatExpiryMinutes(idleExpiresAt: string): string {
  if (!idleExpiresAt) return "Auto-expires if idle after 15m.";
  const targetMs = new Date(idleExpiresAt).getTime();
  if (Number.isNaN(targetMs)) return "Auto-expires if idle after 15m.";
  const diffMin = Math.max(1, Math.round((targetMs - Date.now()) / 60_000));
  return `Auto-expires if idle after ${diffMin}m.`;
}

export function GoLiveModal({
  state,
  onSelectTab,
  onStartScreenShare,
  onStopScreenShare,
  onCreateWhip,
  onStopWhip,
  onResetWhip,
  onClose,
}: GoLiveModalProps) {
  const [preset, setPreset] = useState<ScreenSharePreset>(state.screenSharePreset);
  const [includeAudio, setIncludeAudio] = useState<boolean>(state.screenShareAudioEnabled);
  const [showCursor, setShowCursor] = useState<boolean>(true);
  const [shareBusy, setShareBusy] = useState(false);

  const [whipTitle, setWhipTitle] = useState("");
  const [whipPreset, setWhipPreset] = useState<LiveStreamPreset>("bypass");
  const [whipPassword, setWhipPassword] = useState("");
  const [whipBusy, setWhipBusy] = useState(false);
  const [whipError, setWhipError] = useState<string | null>(null);
  const [keyRevealed, setKeyRevealed] = useState(false);
  const [copiedField, setCopiedField] = useState<"url" | "key" | null>(null);

  const channelId = state.joinedChannelId ?? state.selectedChannelId ?? "";
  const channel = state.channels.find((c) => c.id === channelId) ?? null;
  const channelName = channel?.name ?? (channelId || "channel");
  const liveConfig = channelId ? state.liveConfigByChannel[channelId] : undefined;
  const e2eeEnabled = Boolean(
    liveConfig?.e2eeEnabled || channel?.e2ee_enabled || (channelId === state.joinedChannelId && state.e2eeEnabled),
  );
  const whipAvailable = liveConfig?.whipAvailable ?? true;
  const maxStreams = liveConfig?.maxConcurrentStreams ?? DEFAULT_MAX_CONCURRENT_STREAMS;
  const activeCount = getActiveLiveStreams(state.liveStreamsByChannel[channelId]).length;
  const isSplitChannel = Boolean(
    (channelId === state.joinedChannelId && state.isStreamRoomSplit) ||
      liveConfig?.streamSplit ||
      channel?.stream_split,
  );
  const splitRegion =
    (channelId === state.joinedChannelId ? state.activeStreamNodeRegion : null) ??
    liveConfig?.streamNodeRegion ??
    channel?.stream_node_region ??
    null;
  const splitBadgeLabel = isSplitChannel ? formatSplitNodeBadgeLabel(splitRegion) : null;
  const session = state.ephemeralWhipSession;
  const allowScreenShare = channel?.allow_screen_share !== false;
  const bodyRef = useRef<HTMLDivElement | null>(null);
  const { edges: bodyEdges } = useScrollEdges(bodyRef, {
    hasContent: true,
    deps: [state.goLiveTab, session?.ingressId],
  });

  // Always wipe transient UI secrets on unmount.
  useEffect(() => {
    return () => {
      setKeyRevealed(false);
      setWhipPassword("");
    };
  }, []);

  // Re-mask whenever session changes or clears.
  useEffect(() => {
    setKeyRevealed(false);
    setCopiedField(null);
  }, [session?.ingressId]);

  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        e.preventDefault();
        setKeyRevealed(false);
        setWhipPassword("");
        onClose();
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [onClose]);

  const handleClose = () => {
    setKeyRevealed(false);
    setWhipPassword("");
    onClose();
  };

  const handleCopy = async (field: "url" | "key", value: string) => {
    if (!value) return;
    try {
      await navigator.clipboard.writeText(value);
      setCopiedField(field);
      setTimeout(() => {
        setCopiedField((curr) => (curr === field ? null : curr));
      }, 1800);
    } catch {
      // Clipboard write unavailable; never log or toast the secret value.
    }
  };

  const handleScreenShareAction = async () => {
    setShareBusy(true);
    try {
      if (state.isScreenSharing) {
        await onStopScreenShare();
      } else {
        await onStartScreenShare(preset, includeAudio, showCursor);
      }
    } finally {
      setShareBusy(false);
    }
  };

  const handleCreateWhip = async () => {
    setWhipBusy(true);
    setWhipError(null);
    const pwd = whipPassword;
    setWhipPassword("");
    try {
      const res = await onCreateWhip(whipTitle.trim() || undefined, whipPreset, pwd || undefined);
      if (!res.ok) {
        setWhipError(res.error ?? "Unable to create WHIP endpoint.");
      }
    } finally {
      setWhipBusy(false);
    }
  };

  const handleStopWhip = async () => {
    if (!session) return;
    setWhipBusy(true);
    setWhipError(null);
    setKeyRevealed(false);
    try {
      const res = await onStopWhip(session.ingressId);
      if (!res.ok) {
        setWhipError(res.error ?? "Failed to stop WHIP endpoint.");
      }
    } finally {
      setWhipBusy(false);
    }
  };

  const handleResetWhip = async () => {
    setWhipBusy(true);
    setWhipError(null);
    setKeyRevealed(false);
    const pwd = whipPassword;
    setWhipPassword("");
    try {
      const res = await onResetWhip(
        whipTitle.trim() || session?.title || undefined,
        whipPreset || session?.preset || "bypass",
        pwd || undefined,
      );
      if (!res.ok) {
        setWhipError(res.error ?? "Failed to reset WHIP key.");
      }
    } finally {
      setWhipBusy(false);
    }
  };

  return (
    <div
      class="modal-backdrop"
      role="dialog"
      aria-modal="true"
      aria-label="Go Live"
      onClick={handleClose}
    >
      <div class="golive-modal" onClick={(e) => e.stopPropagation()}>
        <header class="golive-header">
          <div class="golive-header-left">
            <span class="golive-header-icon" aria-hidden="true">
              <IconBroadcast size={20} />
            </span>
            <div class="golive-header-copy">
              <h2>Go Live</h2>
              <span>
                Broadcasting to #{channelName}
                {e2eeEnabled ? " (E2EE)" : ""}
              </span>
            </div>
          </div>
          <div class="golive-header-right">
            {splitBadgeLabel && (
              <span class="split-node-badge">
                <IconBranch size={11} />
                <span>{splitBadgeLabel}</span>
              </span>
            )}
            <span class="golive-active-pill">
              {activeCount}/{maxStreams} active
            </span>
          </div>
        </header>

        <div class="golive-tabs" role="tablist" aria-label="Broadcast source">
          <button
            type="button"
            role="tab"
            aria-selected={state.goLiveTab === "screen_share"}
            class={`golive-tab-btn${state.goLiveTab === "screen_share" ? " active" : ""}`}
            onClick={() => onSelectTab("screen_share")}
          >
            Quick Share
          </button>
          <button
            type="button"
            role="tab"
            aria-selected={state.goLiveTab === "whip"}
            class={`golive-tab-btn${state.goLiveTab === "whip" ? " active" : ""}`}
            onClick={() => onSelectTab("whip")}
          >
            WHIP Stream
          </button>
        </div>

        <div class="scroll-edge-host golive-body-host">
          <div ref={bodyRef} class="golive-body">
          {state.goLiveTab === "screen_share" ? (
            <div class="golive-panel" role="tabpanel" aria-label="Quick Share">
              <div class="golive-e2ee-ok-banner">
                <IconShieldCheck size={15} />
                <span>End-to-End Encryption (SFrame) Compatible</span>
              </div>

              <div class="golive-field-group">
                <span class="golive-label">Quality Preset</span>
                <div class="golive-segmented" role="radiogroup" aria-label="Screen share quality preset">
                  {(["720p30", "1080p60", "source"] as const).map((p) => (
                    <button
                      key={p}
                      type="button"
                      role="radio"
                      aria-checked={preset === p}
                      class={`golive-seg-btn${preset === p ? " active" : ""}`}
                      onClick={() => setPreset(p)}
                    >
                      {p === "720p30"
                        ? "720p · 30 fps"
                        : p === "1080p60"
                          ? "1080p · 60 fps"
                          : "Source"}
                    </button>
                  ))}
                </div>
                <span class="golive-caption">{SCREEN_SHARE_PRESET_INFO[preset]}</span>
              </div>

              <div class="golive-options-card">
                <label class="golive-check-row">
                  <input
                    type="checkbox"
                    checked={includeAudio}
                    onChange={(e) => setIncludeAudio((e.currentTarget as HTMLInputElement).checked)}
                  />
                  <div class="golive-check-copy">
                    <strong>Share System Audio</strong>
                    <span>Excludes Mumbo voice audio when supported by browser.</span>
                  </div>
                </label>

                <label class="golive-check-row">
                  <input
                    type="checkbox"
                    checked={showCursor}
                    onChange={(e) => setShowCursor((e.currentTarget as HTMLInputElement).checked)}
                  />
                  <div class="golive-check-copy">
                    <strong>Show Cursor</strong>
                  </div>
                </label>
              </div>

              {!allowScreenShare && (
                <div class="golive-inline-error" role="alert">
                  <IconAlert size={14} />
                  <span>Screen sharing is disabled in this channel.</span>
                </div>
              )}

              <button
                type="button"
                class={`golive-primary-btn${state.isScreenSharing ? " danger" : ""}`}
                disabled={shareBusy || (!state.isScreenSharing && !allowScreenShare)}
                onClick={() => void handleScreenShareAction()}
              >
                {state.isScreenSharing ? (
                  <>
                    <IconStop size={14} />
                    <span>Stop Sharing</span>
                  </>
                ) : (
                  <>
                    <IconScreenShare size={15} />
                    <span>{shareBusy ? "Starting…" : "Start Sharing"}</span>
                  </>
                )}
              </button>
            </div>
          ) : (
            <div class="golive-panel" role="tabpanel" aria-label="WHIP Stream">
              {e2eeEnabled ? (
                <>
                  <div class="golive-e2ee-blocked-card" role="alert">
                    <div class="golive-e2ee-blocked-head">
                      <IconLock size={14} />
                      <strong>Disabled in E2EE Channel</strong>
                    </div>
                    <p>
                      WHIP ingest is unavailable in end-to-end encrypted channels. Use Quick Share instead.
                    </p>
                    <button
                      type="button"
                      class="golive-secondary-btn"
                      onClick={() => onSelectTab("screen_share")}
                    >
                      Switch to Quick Share
                    </button>
                  </div>
                </>
              ) : session ? (
                <div class="golive-whip-active-card">
                  <div class="golive-whip-active-head">
                    <span class="golive-ready-label">
                      <IconCheck size={14} />
                      WHIP Endpoint Ready
                    </span>
                    <span class="golive-preset-pill">{formatLivePresetLabel(session.preset)}</span>
                  </div>

                  <div class="golive-secret-field">
                    <label>WHIP Server URL</label>
                    <div class="golive-secret-row">
                      <input
                        type="text"
                        readOnly
                        value={session.whipUrl}
                        aria-label="WHIP Server URL"
                      />
                      <button
                        type="button"
                        class="golive-secondary-btn"
                        onClick={() => void handleCopy("url", session.whipUrl)}
                        aria-label="Copy WHIP server URL"
                      >
                        {copiedField === "url" ? <IconCheck size={13} /> : <IconCopy size={13} />}
                        <span>{copiedField === "url" ? "Copied" : "Copy"}</span>
                      </button>
                    </div>
                  </div>

                  <div class="golive-secret-field">
                    <div class="golive-secret-label-row">
                      <label>One-Time Stream Key</label>
                      <span class="golive-cleared-hint">Cleared on close</span>
                    </div>
                    <div class="golive-secret-row">
                      <input
                        type={keyRevealed ? "text" : "password"}
                        readOnly
                        value={keyRevealed ? session.streamKey : MASKED_KEY_PLACEHOLDER}
                        aria-label="One-time stream key"
                        autoComplete="off"
                      />
                      <button
                        type="button"
                        class="golive-icon-btn"
                        onClick={() => setKeyRevealed((prev) => !prev)}
                        aria-label={keyRevealed ? "Hide stream key" : "Reveal stream key"}
                        aria-pressed={keyRevealed}
                      >
                        {keyRevealed ? <IconEyeOff size={15} /> : <IconEye size={15} />}
                      </button>
                      <button
                        type="button"
                        class="golive-secondary-btn"
                        onClick={() => void handleCopy("key", session.streamKey)}
                        aria-label="Copy stream key"
                      >
                        {copiedField === "key" ? <IconCheck size={13} /> : <IconCopy size={13} />}
                        <span>{copiedField === "key" ? "Copied" : "Copy"}</span>
                      </button>
                    </div>
                  </div>

                  <div class="golive-expiry-row">
                    <IconClock size={12} />
                    <span>{formatExpiryMinutes(session.idleExpiresAt)}</span>
                  </div>

                  {whipError && (
                    <div class="golive-inline-error" role="alert">
                      <IconAlert size={14} />
                      <span>{whipError}</span>
                    </div>
                  )}

                  <div class="golive-whip-actions">
                    <button
                      type="button"
                      class="golive-secondary-btn"
                      disabled={whipBusy}
                      onClick={() => void handleResetWhip()}
                    >
                      <IconRefresh size={13} />
                      <span>Reset Key</span>
                    </button>
                    <button
                      type="button"
                      class="golive-secondary-btn danger"
                      disabled={whipBusy}
                      onClick={() => void handleStopWhip()}
                    >
                      <IconStop size={12} />
                      <span>Stop Stream</span>
                    </button>
                  </div>
                </div>
              ) : (
                <div class="golive-whip-setup-card">
                  {!whipAvailable && (
                    <div class="golive-inline-error" role="alert">
                      <IconAlert size={14} />
                      <span>WHIP ingest is not available on this server.</span>
                    </div>
                  )}

                  <div class="golive-field-group">
                    <label class="golive-label" for="golive-whip-title">
                      Stream Title (optional)
                    </label>
                    <input
                      id="golive-whip-title"
                      type="text"
                      class="golive-input"
                      maxLength={128}
                      placeholder="OBS Studio Live"
                      value={whipTitle}
                      onInput={(e) => setWhipTitle((e.currentTarget as HTMLInputElement).value)}
                    />
                  </div>

                  <div class="golive-field-group">
                    <span class="golive-label">Encoding Preset</span>
                    <div class="golive-segmented" role="radiogroup" aria-label="WHIP encoding preset">
                      {(["bypass", "720p30", "1080p60"] as const).map((p) => (
                        <button
                          key={p}
                          type="button"
                          role="radio"
                          aria-checked={whipPreset === p}
                          class={`golive-seg-btn${whipPreset === p ? " active" : ""}`}
                          onClick={() => setWhipPreset(p)}
                        >
                          {formatLivePresetLabel(p)}
                        </button>
                      ))}
                    </div>
                    <span class="golive-caption">
                      {whipPreset === "bypass"
                        ? "Recommended: zero server transcoding for lowest latency."
                        : `Server transcoding enabled (${whipPreset}).`}
                    </span>
                  </div>

                  <div class="golive-field-group">
                    <label class="golive-label" for="golive-whip-password">
                      Channel Password (if protected)
                    </label>
                    <input
                      id="golive-whip-password"
                      type="password"
                      class="golive-input"
                      autoComplete="new-password"
                      placeholder="Memory-only, never stored"
                      value={whipPassword}
                      onInput={(e) => setWhipPassword((e.currentTarget as HTMLInputElement).value)}
                    />
                  </div>

                  {whipError && (
                    <div class="golive-inline-error" role="alert">
                      <IconAlert size={14} />
                      <span>{whipError}</span>
                    </div>
                  )}

                  <button
                    type="button"
                    class="golive-primary-btn"
                    disabled={whipBusy || !whipAvailable || !allowScreenShare}
                    onClick={() => void handleCreateWhip()}
                  >
                    <IconBroadcast size={15} />
                    <span>{whipBusy ? "Creating…" : "Create WHIP Endpoint"}</span>
                  </button>
                </div>
              )}

              <div class="golive-obs-card">
                <strong>OBS 30+ / FFmpeg Quick Setup</strong>
                <p>
                  In OBS → Settings → Stream, choose Service: WHIP, paste the WHIP Server URL and
                  Bearer Token (Stream Key). Enable H.264 baseline/main with B-frames off for lowest
                  glass-to-glass latency.
                </p>
              </div>
            </div>
          )}
          </div>
          <ScrollEdgeOverlays edges={bodyEdges} />
        </div>

        <footer class="golive-footer">
          <span>Stream keys are never saved to disk or logs.</span>
          <button type="button" class="golive-done-btn" onClick={handleClose}>
            Done
          </button>
        </footer>
      </div>
    </div>
  );
}
