import { useCallback, useEffect, useRef, useState } from "preact/hooks";
import type { AttachmentVariant, Channel, PresenceParticipant } from "../index.ts";
import type { MumboWebClientController } from "./client-controller.ts";
import {
  PASSIVE_SCROLL_LISTENER_OPTIONS,
  areChannelSwitchStatesEqual,
  canMoveParticipant,
  classifyLatencyTone,
  computeSplitViewEnabled,
  effectiveLocalIdentityFromState,
  formatChannelSwitchPhaseLabel,
} from "./state.ts";
import type {
  ChannelSwitchState,
  CompactPane,
  LocalMicPreviewState,
  SpeakingStateSnapshot,
  ThemePreference,
  WebAppViewState,
} from "./state.ts";
import { WelcomeView } from "./WelcomeView.tsx";
import { ChannelTreePane } from "./ChannelTreePane.tsx";
import { ChatPane } from "./ChatPane.tsx";
import { AudioMixerPage } from "./AudioMixerPage.tsx";
import { PreferencesModal } from "./PreferencesModal.tsx";
import { ConnectionStatsModal } from "./ConnectionStatsModal.tsx";
import { ParticipantAudioModal } from "./ParticipantAudioModal.tsx";
import { MoveParticipantModal, MovePasswordModal } from "./MoveParticipantModal.tsx";
import { FloatingPttButton } from "./FloatingPttButton.tsx";
import { LoopbackBanner } from "./LoopbackPanel.tsx";
import { LiveStageView } from "./LiveStageView.tsx";
import { GoLiveModal } from "./GoLiveModal.tsx";
import { ChannelNodeSettingsModal } from "./ChannelNodeSettingsModal.tsx";
import { AccountAuthModal } from "./AccountAuthModal.tsx";
import { UpdatePromptPill } from "./UpdatePromptPill.tsx";
import {
  buildAllLiquidGlassFilterConfigs,
  detectLiquidGlassCapability,
  subscribeLiquidGlassEnvironment,
} from "./liquid-glass.ts";
import type { LiquidGlassCapability } from "./liquid-glass.ts";
import { shouldBlockQuickLookSpaceKey } from "./imessage.ts";
import { createWebTabStatusBinder } from "./tab-status-indicator.ts";
import type { WebTabIndicatorInput } from "./tab-status-indicator.ts";
import {
  IconAlert,
  IconBroadcast,
  IconCheck,
  IconClose,
  IconInfo,
  IconLogOut,
  IconMic,
  IconMicOff,
  IconMoreHorizontal,
  IconPhoneDown,
  IconRefresh,
  IconSettings,
  IconSpeaker,
  IconSpeakerOff,
  IconStats,
  IconWaveform,
} from "./Icons.tsx";

interface AppProps {
  controller: MumboWebClientController;
  onRefreshQoS: () => void;
}

function nextTheme(theme: ThemePreference): ThemePreference {
  if (theme === "system") return "light";
  if (theme === "light") return "dark";
  return "system";
}

function isEditableElement(target: EventTarget | null): boolean {
  if (!(target instanceof HTMLElement)) return false;
  return shouldBlockQuickLookSpaceKey({
    targetTag: target.tagName,
    targetIsContentEditable: target.isContentEditable,
    targetRole: target.getAttribute("role"),
  });
}

function isQuickLookBlockingSpace(target: EventTarget | null): boolean {
  if (typeof document !== "undefined" && document.querySelector("[data-quicklook-modal='true']")) {
    return true;
  }
  if (target instanceof Element && target.closest("[data-quicklook-trigger='true']")) {
    return true;
  }
  return false;
}

const LIQUID_GLASS_FILTER_CONFIGS = buildAllLiquidGlassFilterConfigs();

function LiquidGlassSvgDefs() {
  return (
    <svg
      class="liquid-glass-svg-defs"
      aria-hidden="true"
      width="0"
      height="0"
      focusable="false"
    >
      <defs>
        {LIQUID_GLASS_FILTER_CONFIGS.map((cfg) => (
          <filter
            key={cfg.id}
            id={cfg.id}
            x="-4%"
            y="-4%"
            width="108%"
            height="108%"
            color-interpolation-filters="sRGB"
          >
            <feTurbulence
              type="fractalNoise"
              baseFrequency={cfg.baseFrequency}
              numOctaves={cfg.numOctaves}
              seed={cfg.seed}
              result="noise"
            />
            <feGaussianBlur
              in="noise"
              stdDeviation={cfg.blurStdDeviation}
              result="softNoise"
            />
            <feDisplacementMap
              in="SourceGraphic"
              in2="softNoise"
              scale={cfg.scale}
              xChannelSelector="R"
              yChannelSelector="G"
              result="refracted"
            />
            <feComponentTransfer in="refracted">
              <feFuncR
                type="linear"
                slope={cfg.specularSlope}
                intercept={cfg.specularIntercept}
              />
              <feFuncG
                type="linear"
                slope={cfg.specularSlope}
                intercept={cfg.specularIntercept}
              />
              <feFuncB
                type="linear"
                slope={cfg.specularSlope}
                intercept={cfg.specularIntercept}
              />
            </feComponentTransfer>
          </filter>
        ))}
      </defs>
    </svg>
  );
}

interface ServerRttBadgeProps {
  subscribeServerRtt: (listener: (rttMs: number | null) => void) => () => void;
  initialRttMs: number | null;
}

function ServerRttBadge({ subscribeServerRtt, initialRttMs }: ServerRttBadgeProps) {
  const [rttMs, setRttMs] = useState<number | null>(initialRttMs);

  useEffect(() => subscribeServerRtt(setRttMs), [subscribeServerRtt]);

  const rttTone = classifyLatencyTone(rttMs);
  return (
    <span
      class={`rtt-dot ${rttTone}`}
      title="Control-plane HTTP RTT"
      aria-label={rttMs !== null ? `Server latency ${rttMs} ms` : "Server latency unavailable"}
    >
      {rttMs !== null ? `${rttMs} ms` : "—"}
    </span>
  );
}

interface ChannelSwitchBannerProps {
  getChannelSwitchState: () => ChannelSwitchState;
  subscribeChannelSwitch: (listener: (sw: ChannelSwitchState) => void) => () => void;
  channels: readonly Channel[];
  onRetry: () => void;
  onDismiss: () => void;
}

function ChannelSwitchBanner({
  getChannelSwitchState,
  subscribeChannelSwitch,
  channels,
  onRetry,
  onDismiss,
}: ChannelSwitchBannerProps) {
  const [sw, setSw] = useState<ChannelSwitchState>(() => getChannelSwitchState());

  useEffect(
    () =>
      subscribeChannelSwitch((next) => {
        setSw((prev) => (areChannelSwitchStatesEqual(prev, next) ? prev : next));
      }),
    [subscribeChannelSwitch],
  );

  if (sw.phase === "idle") {
    return null;
  }

  const clampedProgress = Number.isFinite(sw.progress)
    ? Math.max(0, Math.min(1, sw.progress))
    : 0;
  const switchPct = Math.round(clampedProgress * 100);
  const switchIsFailed = sw.phase === "failed";
  const switchScale = switchIsFailed ? Math.max(0.25, clampedProgress) : clampedProgress;
  const switchDisplayName =
    sw.targetChannelName ??
    channels.find((c) => c.id === sw.targetChannelId)?.name ??
    "channel";

  return (
    <div class="switch-transition-chrome">
      <div
        class="switch-progress-bar"
        role="progressbar"
        aria-label="Channel switch progress"
        aria-valuemin={0}
        aria-valuemax={100}
        aria-valuenow={switchPct}
      >
        <div
          class={`switch-progress-fill${switchIsFailed ? " failed" : ""}`}
          style={{ transform: `scaleX(${switchScale})` }}
        />
      </div>

      <div class="switch-status-wrap">
        <div
          class={`switch-status-pill${switchIsFailed ? " failed" : ""}`}
          role="status"
          aria-live="polite"
        >
          {switchIsFailed ? (
            <>
              <span class="switch-pill-alert" aria-hidden="true">
                <IconAlert size={13} />
              </span>
              <span class="switch-pill-error">
                Switch to {switchDisplayName} failed:{" "}
                {sw.errorMessage || "Unable to switch channel."}
              </span>
              <button
                type="button"
                class="switch-pill-retry"
                aria-label="Retry switching channel"
                onClick={onRetry}
              >
                Retry
              </button>
              <button
                type="button"
                class="switch-pill-dismiss"
                aria-label="Dismiss channel switch error"
                onClick={onDismiss}
              >
                <IconClose size={12} />
              </button>
            </>
          ) : (
            <>
              <span class="channel-row-spinner" aria-hidden="true" />
              <span class="switch-pill-target">{switchDisplayName}</span>
              <span class="switch-pill-phase">
                {formatChannelSwitchPhaseLabel(sw.phase)}
              </span>
              <span class="switch-pill-percent" aria-hidden="true">
                {switchPct}%
              </span>
            </>
          )}
        </div>
      </div>
    </div>
  );
}

export function App({ controller, onRefreshQoS }: AppProps) {
  const [state, setState] = useState<WebAppViewState>(() => controller.getState());
  const [liquidGlassCapability, setLiquidGlassCapability] = useState<LiquidGlassCapability>(
    () => detectLiquidGlassCapability(),
  );
  const [splitEnabled, setSplitEnabled] = useState<boolean>(() =>
    typeof window !== "undefined" ? computeSplitViewEnabled(window.innerWidth, true) : true,
  );
  const [compactPane, setCompactPane] = useState<CompactPane>("channels");
  const [statsOpen, setStatsOpen] = useState(false);
  const [moreMenuOpen, setMoreMenuOpen] = useState(false);
  const [audioModalUser, setAudioModalUser] = useState<PresenceParticipant | null>(null);
  const [movePickerUser, setMovePickerUser] = useState<PresenceParticipant | null>(null);
  const [nodeSettingsChannelId, setNodeSettingsChannelId] = useState<string | null>(null);
  const [pendingMovePassword, setPendingMovePassword] = useState<{
    sourceChannelId: string;
    targetChannelId: string;
    identity: string;
    participantName: string;
    targetChannelName: string;
    errorMessage: string | null;
    submitting: boolean;
  } | null>(null);
  const [searchRevealSignal, setSearchRevealSignal] = useState(0);
  const moreMenuRef = useRef<HTMLDivElement | null>(null);
  const moreTriggerRef = useRef<HTMLButtonElement | null>(null);
  const tabIndicatorInputRef = useRef<WebTabIndicatorInput | null>(null);

  useEffect(() => controller.subscribe(setState), [controller]);

  useEffect(() => {
    const binder = createWebTabStatusBinder();
    const applyTabStatus = (
      viewState: WebAppViewState,
      isLocalSpeaking: boolean,
    ) => {
      const channelName =
        viewState.connectionState.status === "connected"
          ? (viewState.channels.find((c) => c.id === viewState.joinedChannelId)?.name ??
            viewState.joinedRoomName ??
            viewState.connectionState.room_name)
          : null;
      const input: WebTabIndicatorInput = {
        connectionStatus: viewState.connectionState.status,
        isMuted: viewState.isMuted,
        isDeafened: viewState.isDeafened,
        isLocalSpeaking,
        channelName,
        serverName: viewState.serverInfo?.name ?? null,
      };
      tabIndicatorInputRef.current = input;
      binder.update(input);
    };

    let latestViewState = controller.getState();
    let latestLocalSpeaking = controller.getSpeakingState().isLocalSpeaking;
    applyTabStatus(latestViewState, latestLocalSpeaking);

    const unsubscribeState = controller.subscribe((nextState) => {
      latestViewState = nextState;
      applyTabStatus(latestViewState, latestLocalSpeaking);
    });
    const unsubscribeSpeaking = controller.subscribeSpeakingState((speaking) => {
      if (speaking.isLocalSpeaking === latestLocalSpeaking) {
        return;
      }
      latestLocalSpeaking = speaking.isLocalSpeaking;
      applyTabStatus(latestViewState, latestLocalSpeaking);
    });

    return () => {
      unsubscribeState();
      unsubscribeSpeaking();
      tabIndicatorInputRef.current = null;
      binder.dispose();
    };
  }, [controller]);

  useEffect(() => {
    if (state.serverConnected) {
      controller.stopPreconnectStatusPolling();
      return;
    }
    controller.startPreconnectStatusPolling();
    return () => {
      controller.stopPreconnectStatusPolling();
    };
  }, [controller, state.serverConnected]);

  useEffect(() => {
    const syncCapability = () => setLiquidGlassCapability(detectLiquidGlassCapability());
    syncCapability();
    return subscribeLiquidGlassEnvironment(syncCapability);
  }, []);

  useEffect(() => {
    document.documentElement.setAttribute("data-liquid-glass", liquidGlassCapability);
  }, [liquidGlassCapability]);

  useEffect(() => {
    const root = document.documentElement;
    if (state.theme === "system") {
      root.removeAttribute("data-theme");
    } else {
      root.setAttribute("data-theme", state.theme);
    }
  }, [state.theme]);

  useEffect(() => {
    const handleResize = () => {
      setSplitEnabled((prev) => computeSplitViewEnabled(window.innerWidth, prev));
    };
    window.addEventListener("resize", handleResize, PASSIVE_SCROLL_LISTENER_OPTIONS);
    return () => window.removeEventListener("resize", handleResize);
  }, []);

  useEffect(() => {
    if (!moreMenuOpen) return;
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        setMoreMenuOpen(false);
        moreTriggerRef.current?.focus();
      }
    };
    const onOutsidePointer = (e: MouseEvent) => {
      const target = e.target;
      if (target instanceof Node && moreMenuRef.current?.contains(target)) {
        return;
      }
      setMoreMenuOpen(false);
    };
    window.addEventListener("keydown", onKeyDown);
    window.addEventListener("mousedown", onOutsidePointer);
    window.addEventListener("click", onOutsidePointer);
    return () => {
      window.removeEventListener("keydown", onKeyDown);
      window.removeEventListener("mousedown", onOutsidePointer);
      window.removeEventListener("click", onOutsidePointer);
    };
  }, [moreMenuOpen]);

  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if (
        (e.metaKey || e.ctrlKey) &&
        !e.shiftKey &&
        !e.altKey &&
        e.key.toLowerCase() === "f" &&
        state.serverConnected &&
        state.workspacePage === "channels" &&
        !state.preferencesOpen &&
        !statsOpen &&
        !audioModalUser &&
        !movePickerUser &&
        !pendingMovePassword &&
        !state.goLiveModalOpen &&
        !state.accountAuthModalOpen
      ) {
        e.preventDefault();
        if (!splitEnabled) setCompactPane("channels");
        setSearchRevealSignal((prev) => prev + 1);
        return;
      }
      if ((e.metaKey || e.ctrlKey) && e.shiftKey && e.key.toLowerCase() === "m") {
        e.preventDefault();
        void controller.toggleMuted();
        return;
      }
      if ((e.metaKey || e.ctrlKey) && e.shiftKey && e.key.toLowerCase() === "d") {
        e.preventDefault();
        void controller.toggleDeafened();
        return;
      }
      if (
        e.code === "Space" &&
        !e.repeat &&
        !e.isComposing &&
        e.keyCode !== 229 &&
        state.transmitMode === "ptt" &&
        state.connectionState.status === "connected" &&
        !isEditableElement(e.target) &&
        !isQuickLookBlockingSpace(e.target)
      ) {
        e.preventDefault();
        void controller.setPttPressed(true);
      }
    };
    const onKeyUp = (e: KeyboardEvent) => {
      if (e.code === "Space" && state.transmitMode === "ptt") {
        void controller.setPttPressed(false);
      }
    };
    window.addEventListener("keydown", onKeyDown);
    window.addEventListener("keyup", onKeyUp);
    return () => {
      window.removeEventListener("keydown", onKeyDown);
      window.removeEventListener("keyup", onKeyUp);
    };
  }, [
    controller,
    state.transmitMode,
    state.connectionState.status,
    state.serverConnected,
    state.workspacePage,
    state.preferencesOpen,
    state.goLiveModalOpen,
    statsOpen,
    audioModalUser,
    movePickerUser,
    pendingMovePassword,
    splitEnabled,
  ]);

  const handleJoinChannel = useCallback(
    (id: string) => {
      void controller.joinChannel(id);
    },
    [controller],
  );
  const handleMoveParticipant = useCallback(
    async (
      sourceChannelId: string,
      targetChannelId: string,
      identity: string,
      password?: string,
    ) => {
      const result = await controller.moveParticipant(
        sourceChannelId,
        targetChannelId,
        identity,
        password ? { password } : {},
      );
      if (result.passwordRequired) {
        const curState = controller.getState();
        const participant = curState.participants.find((p) => p.identity === identity);
        const target = curState.channels.find((c) => c.id === targetChannelId);
        setPendingMovePassword({
          sourceChannelId,
          targetChannelId,
          identity,
          participantName: participant?.display_name || identity,
          targetChannelName: target?.name || targetChannelId,
          errorMessage: result.invalidPassword
            ? (result.error ?? "Incorrect target channel password.")
            : null,
          submitting: false,
        });
        return;
      }
      if (result.ok || !result.stale) {
        setPendingMovePassword(null);
      }
    },
    [controller],
  );
  const handleSendMessage = useCallback(
    (
      body: string,
      retryId?: string,
      mentions?: { mentionIdentities?: string[]; mentionAll?: boolean },
      replyToId?: string,
    ) => {
      void controller.sendChatMessage(body, retryId, undefined, mentions, replyToId);
    },
    [controller],
  );
  const handleSendDirectMessage = useCallback(
    (
      peerIdentity: string,
      body: string,
      retryId?: string,
      mentionIdentities?: string[],
      replyToId?: string,
    ) => {
      void controller.sendDirectMessage(
        peerIdentity,
        body,
        retryId,
        undefined,
        mentionIdentities,
        replyToId,
      );
    },
    [controller],
  );
  const handleEditMessage = useCallback(
    (
      channelId: string,
      messageId: string,
      body: string,
      mentions?: { mentionIdentities?: string[]; mentionAll?: boolean },
    ) => controller.editChannelMessage(channelId, messageId, body, mentions),
    [controller],
  );
  const handleEditDirectMessage = useCallback(
    (
      peerIdentity: string,
      messageId: string,
      body: string,
      mentionIdentities?: string[],
    ) => controller.editDirectMessage(peerIdentity, messageId, body, mentionIdentities),
    [controller],
  );
  const handleDeleteMessage = useCallback(
    (channelId: string, messageId: string) =>
      controller.deleteChannelMessage(channelId, messageId),
    [controller],
  );
  const handleDeleteDirectMessage = useCallback(
    (peerIdentity: string, messageId: string) =>
      controller.deleteDirectMessage(peerIdentity, messageId),
    [controller],
  );
  const handleToggleReaction = useCallback(
    (channelId: string, messageId: string, emoji: string) =>
      controller.toggleChannelMessageReaction(channelId, messageId, emoji),
    [controller],
  );
  const handleToggleDirectReaction = useCallback(
    (peerIdentity: string, messageId: string, emoji: string) =>
      controller.toggleDirectMessageReaction(peerIdentity, messageId, emoji),
    [controller],
  );
  const handleOpenDirectMessage = useCallback(
    (peerIdentity: string, displayName?: string) => {
      controller.openDirectMessage(peerIdentity, displayName);
      if (!splitEnabled) setCompactPane("chat");
    },
    [controller, splitEnabled],
  );
  const handleCloseDirectMessage = useCallback(() => {
    controller.closeDirectMessage();
  }, [controller]);
  const handleComposerTypingActivity = useCallback(
    (text: string, isDirect: boolean, targetId: string | null) => {
      controller.notifyComposerTypingChanged(text, isDirect, targetId);
    },
    [controller],
  );
  const handleComposerTypingStop = useCallback(
    (reason?: "send" | "empty" | "switch" | "blur" | "idle" | "disconnect") => {
      controller.notifyComposerTypingStopped(reason);
    },
    [controller],
  );
  const handleToggleDirectSection = useCallback(() => {
    controller.toggleDirectSectionCollapsed();
  }, [controller]);
  const handleToggleIgnoreUser = useCallback(
    (identity: string, ignored: boolean) => {
      controller.setUserIgnored(identity, ignored);
    },
    [controller],
  );
  const handleUploadImage = useCallback(
    (channelId: string, file: Blob, filename?: string) => {
      void controller.uploadImageAttachment(channelId, file, filename);
    },
    [controller],
  );
  const handleUploadDirectImage = useCallback(
    (peerIdentity: string, file: Blob, filename?: string) => {
      void controller.uploadDirectImageAttachment(peerIdentity, file, filename);
    },
    [controller],
  );
  const handleRetryAttachment = useCallback(
    (channelId: string, localId: string) => {
      void controller.retryPendingAttachment(channelId, localId);
    },
    [controller],
  );
  const handleRemoveAttachment = useCallback(
    (channelId: string, localId: string) => {
      controller.removePendingAttachment(channelId, localId);
    },
    [controller],
  );
  const handleLoadAttachmentUrl = useCallback(
    (attachmentId: string, variant: AttachmentVariant, options?: { forceRevalidate?: boolean }) =>
      controller.loadAttachmentPreviewUrl(attachmentId, variant, options),
    [controller],
  );
  const handleLoadLiveVideoUrl = useCallback(
    (attachmentId: string) => controller.loadLiveVideoUrl(attachmentId),
    [controller],
  );
  const handleReleaseLiveVideoUrl = useCallback(
    (attachmentId: string) => controller.releaseLiveVideoUrl(attachmentId),
    [controller],
  );
  const handlePrefetchOriginal = useCallback(
    (attachmentId: string) => {
      void controller.prefetchAttachmentOriginal(attachmentId);
    },
    [controller],
  );
  const handleEnqueueOriginal = useCallback(
    (attachmentId: string) => {
      controller.enqueueEagerOriginalDownloads([attachmentId]);
    },
    [controller],
  );
  const handleRetryOriginal = useCallback(
    (attachmentId: string) => {
      controller.retryOriginalDownload(attachmentId);
    },
    [controller],
  );
  const handleGetCachedAttachmentUrl = useCallback(
    (attachmentId: string, variant: AttachmentVariant) =>
      controller.getCachedAttachmentUrl(attachmentId, variant),
    [controller],
  );
  const handleGetPrefetchedDimensions = useCallback(
    (attachmentId: string) => controller.getPrefetchedDimensions(attachmentId),
    [controller],
  );
  const handleDownloadAttachment = useCallback(
    (attachmentId: string) => controller.downloadAttachmentFile(attachmentId),
    [controller],
  );
  const handleReportLatestRead = useCallback(
    (channelId: string) => controller.reportLatestReadForChannel(channelId),
    [controller],
  );
  const handleGetCachedUserAvatarUrl = useCallback(
    (userId: string, knownETag?: string) => controller.getCachedUserAvatarUrl(userId, knownETag),
    [controller],
  );
  const handleLoadUserAvatarUrl = useCallback(
    (userId: string, knownETag?: string) => controller.loadUserAvatarUrl(userId, knownETag),
    [controller],
  );
  const handleNotify = useCallback(
    (tone: "info" | "success" | "error", title: string, detail?: string) => {
      controller.pushToast(tone, title, detail);
    },
    [controller],
  );

  const handleGetLocalMicPreviewState = useCallback(
    () => controller.getLocalMicPreviewState(),
    [controller],
  );
  const handleSubscribeLocalMicPreview = useCallback(
    (listener: (preview: LocalMicPreviewState) => void) =>
      controller.subscribeLocalMicPreview(listener),
    [controller],
  );
  const handleGetSpeakingState = useCallback(
    () => controller.getSpeakingState(),
    [controller],
  );
  const handleSubscribeSpeakingState = useCallback(
    (listener: (speaking: SpeakingStateSnapshot) => void) =>
      controller.subscribeSpeakingState(listener),
    [controller],
  );
  const handleSubscribeServerRtt = useCallback(
    (listener: (rttMs: number | null) => void) =>
      controller.subscribeServerRtt(listener),
    [controller],
  );
  const handleGetChannelSwitchState = useCallback(
    () => controller.getChannelSwitchState(),
    [controller],
  );
  const handleSubscribeChannelSwitch = useCallback(
    (listener: (sw: ChannelSwitchState) => void) =>
      controller.subscribeChannelSwitch(listener),
    [controller],
  );
  const handleRetryChannelSwitch = useCallback(() => {
    void controller.retryChannelSwitch();
  }, [controller]);
  const handleDismissChannelSwitch = useCallback(() => {
    controller.dismissChannelSwitchError();
  }, [controller]);

  const handleCopyInvite = async () => {
    const url = controller.buildCurrentInviteUrl();
    if (!url) return;
    try {
      await navigator.clipboard.writeText(url);
      controller.pushToast("success", "Invite link copied", "Token-free join link ready to share.");
    } catch {
      controller.pushToast("info", "Copy invite link manually", url);
    }
  };

  const renderToasts = () =>
    state.toasts.length > 0 ? (
      <div class="toast-stack" role="region" aria-label="Notifications">
        {state.toasts.map((toast) => (
          <div
            key={toast.id}
            class={`toast-banner ${toast.tone}`}
            role="status"
            data-glass-surface="static-chrome"
            data-glass-role="popover"
          >
            <span class="toast-icon">
              {toast.tone === "error" ? (
                <IconAlert />
              ) : toast.tone === "success" ? (
                <IconCheck />
              ) : (
                <IconInfo />
              )}
            </span>
            <div class="toast-content">
              <strong>{toast.title}</strong>
              {toast.detail && <span>{toast.detail}</span>}
            </div>
            {toast.actionKind === "open_account_auth" && toast.actionLabel && (
              <button
                type="button"
                class="btn-primary toast-action-btn"
                onClick={() => {
                  controller.dismissToast(toast.id);
                  controller.openAccountAuthModal();
                }}
              >
                {toast.actionLabel}
              </button>
            )}
            <button
              type="button"
              class="btn-ghost"
              onClick={() => controller.dismissToast(toast.id)}
              aria-label="Dismiss notification"
            >
              <IconClose />
            </button>
          </div>
        ))}
      </div>
    ) : null;

  if (!state.serverConnected) {
    return (
      <>
        {liquidGlassCapability === "svg-refraction" && <LiquidGlassSvgDefs />}
        <WelcomeView
          state={state}
          onServerUrlChange={(url) => controller.setServerUrl(url)}
          onDisplayNameChange={(name) => controller.setDisplayName(name)}
          onIdentityChange={(id) => controller.setIdentity(id)}
          onAuthModeChange={(mode) => controller.setPreconnectAuthMode(mode)}
          onKeepSignedInChange={(enabled) => controller.setKeepSignedInThisSession(enabled)}
          onCycleTheme={() => controller.setTheme(nextTheme(state.theme))}
          onRefreshStatus={() => {
            void controller.refreshPreconnectStatus({ force: true });
          }}
          onConnect={() => {
            void controller.connectToServer();
          }}
          onConnectAccount={(credentials) => {
            void controller.connectWithAccount(credentials);
          }}
          onSignOutRestoredSession={() => {
            void controller.logoutAuthSession();
          }}
        />
        {state.goLiveModalOpen && (
        <GoLiveModal
          state={state}
          onSelectTab={(tab) => controller.setGoLiveTab(tab)}
          onStartScreenShare={(preset, includeAudio, showCursor) =>
            controller.startScreenShare(preset, includeAudio, showCursor)
          }
          onStopScreenShare={() => controller.stopScreenShare()}
          onCreateWhip={(title, preset, password) =>
            controller.createWhipIngress(title, preset, password)
          }
          onStopWhip={(ingressId) => controller.stopWhipIngress(ingressId)}
          onResetWhip={(title, preset, password) =>
            controller.resetWhipIngress(title, preset, password)
          }
          onClose={() => controller.closeGoLiveModal()}
        />
      )}

      {state.accountAuthModalOpen && (
        <AccountAuthModal
          state={state}
          initialMode={state.accountAuthInitialMode}
          onAuthenticate={(request) => controller.authenticateSession(request)}
          onClose={() => controller.closeAccountAuthModal()}
        />
      )}

      {renderToasts()}
      <UpdatePromptPill
        update={state.update}
        inVoice={false}
        onReload={(confirmedActiveCall) =>
          void controller.reloadForUpdate({ confirmedActiveCall })
        }
        onDismiss={(version) => controller.dismissUpdatePrompt(version)}
      />
      </>
    );
  }

  const inVoice = state.connectionState.status === "connected";
  const joinedChannel = state.joinedChannelId
    ? (state.channels.find((c) => c.id === state.joinedChannelId) ?? null)
    : null;
  const canGoLive = inVoice && joinedChannel?.allow_screen_share !== false;
  const activeChannelId = state.selectedChannelId ?? state.joinedChannelId;
  const activeChannelName = activeChannelId
    ? (state.channels.find((c) => c.id === activeChannelId)?.name ?? activeChannelId)
    : "channel";
  const failedVoice =
    state.connectionState.status === "failed" ? state.connectionState.message : null;

  return (
    <div class="app-shell">
      {liquidGlassCapability === "svg-refraction" && <LiquidGlassSvgDefs />}
      <header
        class="app-toolbar"
        data-glass-surface="static-chrome"
        data-glass-role="toolbar"
      >
        <div class="toolbar-left">
          <span class="toolbar-title">{state.serverInfo?.name ?? "Mumbo Server"}</span>
          <ServerRttBadge
            subscribeServerRtt={handleSubscribeServerRtt}
            initialRttMs={state.serverRttMs}
          />
        </div>

        <div class="toolbar-right">
          <div
            class="toolbar-pill-group"
            role="group"
            aria-label="Audio controls"
            data-glass-surface="static-chrome"
            data-glass-role="toolbar"
          >
            <button
              type="button"
              class={`toolbar-icon-btn${state.isDeafened ? " state-deafened" : ""}`}
              onClick={() => void controller.toggleDeafened()}
              title={state.isDeafened ? "Undeafen (Shift+Cmd/Ctrl+D)" : "Deafen (Shift+Cmd/Ctrl+D)"}
              aria-label={state.isDeafened ? "Undeafen" : "Deafen"}
              aria-pressed={state.isDeafened}
            >
              {state.isDeafened ? <IconSpeakerOff /> : <IconSpeaker />}
            </button>

            <button
              type="button"
              class={`toolbar-icon-btn${
                state.isDeafened ? " state-deafened" : state.isMuted ? " state-muted" : ""
              }`}
              onClick={() => void controller.toggleMuted()}
              title={state.isMuted ? "Unmute (Shift+Cmd/Ctrl+M)" : "Mute (Shift+Cmd/Ctrl+M)"}
              aria-label={state.isMuted ? "Unmute microphone" : "Mute microphone"}
              aria-pressed={state.isMuted}
            >
              {state.isMuted || state.isDeafened ? <IconMicOff /> : <IconMic />}
            </button>

            <button
              type="button"
              class="toolbar-icon-btn state-hangup"
              data-visible={inVoice ? "true" : "false"}
              aria-hidden={!inVoice}
              disabled={!inVoice}
              tabIndex={inVoice ? 0 : -1}
              onClick={() => void controller.leaveChannel()}
              title="Leave voice channel"
              aria-label="Leave voice channel"
            >
              <IconPhoneDown />
            </button>
          </div>

          <div
            class="toolbar-more-wrap"
            ref={moreMenuRef}
          >
            <button
              ref={moreTriggerRef}
              type="button"
              class={`btn-ghost${moreMenuOpen ? " active-accent" : ""}`}
              onClick={() => setMoreMenuOpen((prev) => !prev)}
              title="More"
              aria-label="More actions"
              aria-haspopup="menu"
              aria-expanded={moreMenuOpen}
            >
              <IconMoreHorizontal />
            </button>

            {moreMenuOpen && (
              <div
                class="toolbar-more-menu"
                role="menu"
                aria-label="More actions"
                data-glass-surface="static-chrome"
                data-glass-role="popover"
              >
                <button
                  type="button"
                  role="menuitem"
                  class={`toolbar-more-item${state.isScreenSharing || state.goLiveModalOpen ? " active-accent" : ""}`}
                  disabled={!canGoLive}
                  onClick={() => {
                    setMoreMenuOpen(false);
                    controller.openGoLiveModal();
                  }}
                >
                  <IconBroadcast size={14} />
                  <span>{state.isScreenSharing ? "Manage Live Stream" : "Go Live / Share Screen"}</span>
                </button>
                <div class="toolbar-more-divider" role="separator" />
                <button
                  type="button"
                  role="menuitem"
                  class={`toolbar-more-item${state.workspacePage === "mixer" ? " active-accent" : ""}`}
                  onClick={() => {
                    setMoreMenuOpen(false);
                    controller.toggleMixerPage();
                  }}
                >
                  <IconWaveform size={14} />
                  <span>Audio Mixer</span>
                </button>
                <button
                  type="button"
                  role="menuitem"
                  class={`toolbar-more-item${state.preferencesOpen ? " active-accent" : ""}`}
                  onClick={() => {
                    setMoreMenuOpen(false);
                    controller.openPreferences(state.preferencesTab);
                  }}
                >
                  <IconSettings size={14} />
                  <span>Preferences</span>
                </button>
                <button
                  type="button"
                  role="menuitem"
                  class="toolbar-more-item"
                  onClick={() => {
                    setMoreMenuOpen(false);
                    setStatsOpen(true);
                    if (inVoice) onRefreshQoS();
                  }}
                >
                  <IconStats size={14} />
                  <span>Connection Stats</span>
                </button>
                <button
                  type="button"
                  role="menuitem"
                  class="toolbar-more-item"
                  onClick={() => {
                    setMoreMenuOpen(false);
                    void controller.refreshServerData();
                  }}
                >
                  <IconRefresh size={14} />
                  <span>Refresh</span>
                </button>
                <div class="toolbar-more-divider" role="separator" />
                <button
                  type="button"
                  role="menuitem"
                  class="toolbar-more-item danger"
                  onClick={() => {
                    setMoreMenuOpen(false);
                    void controller.disconnectServer();
                  }}
                >
                  <IconLogOut size={14} />
                  <span>Disconnect from Server</span>
                </button>
              </div>
            )}
          </div>
        </div>
      </header>

      <ChannelSwitchBanner
        getChannelSwitchState={handleGetChannelSwitchState}
        subscribeChannelSwitch={handleSubscribeChannelSwitch}
        channels={state.channels}
        onRetry={handleRetryChannelSwitch}
        onDismiss={handleDismissChannelSwitch}
      />

      <LoopbackBanner
        loopback={state.loopback}
        onStop={() => void controller.stopLoopback()}
      />

      {state.workspacePage === "mixer" ? (
        <AudioMixerPage
          state={state}
          getLocalMicPreviewState={handleGetLocalMicPreviewState}
          subscribeLocalMicPreview={handleSubscribeLocalMicPreview}
          onBackToChannels={() => controller.setWorkspacePage("channels")}
          onOpenAudioPreferences={() => controller.openPreferences("audio")}
          onSelectTrack={(trackId) => controller.selectMixerTrack(trackId)}
          onUpdateTrack={(trackId, partial) => controller.updateMixerTrack(trackId, partial)}
          onResetTracks={() => controller.resetMixerTracks()}
          onUpdateParticipantAudio={(participantId, partial) =>
            controller.setParticipantAudio(participantId, partial)
          }
          onResetParticipantAudio={(participantId) =>
            controller.resetParticipantAudio(participantId)
          }
          onSwitchToServerMixed={() => controller.setDownlinkAudioMode("mixed")}
          onAddRemoteUserFx={(participantId, kind) =>
            controller.addRemoteUserFx(participantId, kind)
          }
          onToggleRemoteUserFx={(participantId, pluginId, enabled) =>
            controller.toggleRemoteUserFx(participantId, pluginId, enabled)
          }
          onRemoveRemoteUserFx={(participantId, pluginId) =>
            controller.removeRemoteUserFx(participantId, pluginId)
          }
        />
      ) : (
        <>
          {!splitEnabled && (
            <nav class="compact-tabs" aria-label="View switcher">
              <button
                type="button"
                class={`compact-tab${compactPane === "channels" ? " active" : ""}`}
                onClick={() => setCompactPane("channels")}
              >
                Channels
              </button>
              <button
                type="button"
                class={`compact-tab${compactPane === "chat" ? " active" : ""}`}
                onClick={() => setCompactPane("chat")}
              >
                Chat
              </button>
            </nav>
          )}

          <main class={`split-body${splitEnabled ? "" : " compact"}`}>
            {(splitEnabled || compactPane === "channels") && (
              <ChannelTreePane
                state={state}
                getSpeakingState={handleGetSpeakingState}
                subscribeSpeakingState={handleSubscribeSpeakingState}
                getChannelSwitchState={handleGetChannelSwitchState}
                subscribeChannelSwitch={handleSubscribeChannelSwitch}
                searchRevealSignal={searchRevealSignal}
                onQueryChange={(q) => controller.setChannelQuery(q)}
                onToggleCollapse={(id) => controller.toggleChannelCollapsed(id)}
                onSelectChannel={(id) => {
                  controller.selectChannel(id);
                  if (!splitEnabled) setCompactPane("chat");
                }}
                onJoinChannel={(id) => {
                  void controller.joinChannel(id);
                  if (!splitEnabled) setCompactPane("chat");
                }}
                onMoveParticipant={(sourceId, targetId, identity) => {
                  void handleMoveParticipant(sourceId, targetId, identity);
                }}
                onRequestMoveParticipant={(participant) => setMovePickerUser(participant)}
                onOpenParticipantAudio={(p) => setAudioModalUser(p)}
                onOpenGoLive={(channelId) => {
                  if (state.joinedChannelId === channelId) {
                    controller.openGoLiveModal();
                  }
                }}
                onWatchLive={(channelId) => {
                  controller.selectChannel(channelId);
                  const first = (state.liveStreamsByChannel[channelId] ?? []).find(
                    (s) => s.status === "live" || s.status === "buffering",
                  );
                  if (first) {
                    void controller.watchStream(first.stream_id);
                  }
                  if (!splitEnabled) setCompactPane("chat");
                }}
                onCopyChannelInvite={(channelId) => {
                  controller.selectChannel(channelId);
                  void handleCopyInvite();
                }}
                onOpenChannelNodes={(channelId) => {
                  setNodeSettingsChannelId(channelId);
                  void controller.refreshMediaNodes();
                }}
                onOpenDirectMessage={handleOpenDirectMessage}
                onToggleDirectSection={handleToggleDirectSection}
                onToggleIgnoreUser={handleToggleIgnoreUser}
                onOpenAccountAuth={() => controller.openAccountAuthModal()}
                onDisconnectServer={() => void controller.disconnectServer()}
                getCachedUserAvatarUrl={handleGetCachedUserAvatarUrl}
                onLoadUserAvatarUrl={handleLoadUserAvatarUrl}
              />
            )}

            {(splitEnabled || compactPane === "chat") && (
              <div class="content-pane-stack">
                {activeChannelId && state.activeDirectPeer === null && (
                  <LiveStageView
                    state={state}
                    channelId={activeChannelId}
                    channelName={activeChannelName}
                    onWatchStream={(streamId) => void controller.watchStream(streamId)}
                    onStopWatching={(streamId) => void controller.stopWatchingStream(streamId)}
                    onSelectStream={(streamId) => controller.selectActiveStageStream(streamId)}
                    onSetStreamAudio={(streamId, vol, muted) =>
                      controller.setStreamAudio(streamId, vol, muted)
                    }
                    onStopScreenShare={() => void controller.stopScreenShare()}
                    onRetrySplitStream={() => void controller.retrySplitStreamConnection()}
                    onAttachVideo={(trackSid, el) => controller.attachVideoTrack(trackSid, el)}
                    onDetachVideo={(trackSid, el) => controller.detachVideoTrack(trackSid, el)}
                    resolveTrackSid={(streamId) => controller.resolveStreamTrackSid(streamId)}
                    onRefreshVideoQoS={() => void controller.refreshVideoQoS()}
                  />
                )}
                <ChatPane
                  state={state}
                  onComposerTypingActivity={handleComposerTypingActivity}
                  onComposerTypingStop={handleComposerTypingStop}
                  onJoinChannel={handleJoinChannel}
                  onOpenGoLive={() => controller.openGoLiveModal()}
                  onWatchStream={(streamId) => void controller.watchStream(streamId)}
                  onSendMessage={handleSendMessage}
                  onSendDirectMessage={handleSendDirectMessage}
                  onEditMessage={handleEditMessage}
                  onEditDirectMessage={handleEditDirectMessage}
                  onDeleteMessage={handleDeleteMessage}
                  onDeleteDirectMessage={handleDeleteDirectMessage}
                  onToggleReaction={handleToggleReaction}
                  onToggleDirectReaction={handleToggleDirectReaction}
                  onOpenDirectMessage={handleOpenDirectMessage}
                  onCloseDirectMessage={handleCloseDirectMessage}
                  onOpenAccountAuth={() => controller.openAccountAuthModal()}
                  onOpenParticipantAudio={(p) => setAudioModalUser(p)}
                  onUploadImage={handleUploadImage}
                  onUploadDirectImage={handleUploadDirectImage}
                  onRetryAttachment={handleRetryAttachment}
                  onRemoveAttachment={handleRemoveAttachment}
                  onLoadAttachmentUrl={handleLoadAttachmentUrl}
                  onLoadLiveVideoUrl={handleLoadLiveVideoUrl}
                  onReleaseLiveVideoUrl={handleReleaseLiveVideoUrl}
                  onPrefetchOriginal={handlePrefetchOriginal}
                  onEnqueueOriginal={handleEnqueueOriginal}
                  onRetryOriginal={handleRetryOriginal}
                  getCachedAttachmentUrl={handleGetCachedAttachmentUrl}
                  getPrefetchedDimensions={handleGetPrefetchedDimensions}
                  onDownloadAttachment={handleDownloadAttachment}
                  onReportLatestRead={handleReportLatestRead}
                  getCachedUserAvatarUrl={handleGetCachedUserAvatarUrl}
                  onLoadUserAvatarUrl={handleLoadUserAvatarUrl}
                  onNotify={handleNotify}
                />
              </div>
            )}
          </main>
        </>
      )}

      {failedVoice && (
        <div class="status-banner" role="alert">
          <IconAlert size={14} />
          <span>Voice unavailable: {failedVoice}</span>
        </div>
      )}

      {state.transmitMode === "ptt" &&
        state.workspacePage === "channels" &&
        !state.preferencesOpen && (
          <FloatingPttButton
            pressed={state.isPttPressed}
            disabled={!inVoice || state.isDeafened}
            onPressChange={(pressed) => void controller.setPttPressed(pressed)}
          />
        )}

      {state.preferencesOpen && (
        <PreferencesModal
          state={state}
          getLocalMicPreviewState={handleGetLocalMicPreviewState}
          subscribeLocalMicPreview={handleSubscribeLocalMicPreview}
          subscribeServerRtt={handleSubscribeServerRtt}
          serverLoopbackDisabledReason={controller.getServerLoopbackDisabledReason()}
          onSelectTab={(tab) => controller.setPreferencesTab(tab)}
          onThemeChange={(theme) => controller.setTheme(theme)}
          onInputDeviceChange={(id) => void controller.setInputDeviceId(id)}
          onOutputDeviceChange={(id) => controller.setOutputDeviceId(id)}
          onInputGainChange={(gain) => controller.setInputGain(gain)}
          onVadThresholdsChange={(lower, upper) => controller.setVadThresholds(lower, upper)}
          onVadSilenceHoldChange={(ms) => controller.setVadSilenceHoldMs(ms)}
          onTransmitModeChange={(mode) => void controller.setTransmitMode(mode)}
          onOutputVolumeChange={(vol) => controller.setOutputVolume(vol)}
          onAudioBitrateChange={(bps) => controller.setAudioBitrateBps(bps)}
          onHiResAudioChange={(enabled) => controller.setHiResAudioEnabled(enabled)}
          onAutoGainControlChange={(enabled) => controller.setAutoGainControlEnabled(enabled)}
          onDownlinkAudioModeChange={(mode) => controller.setDownlinkAudioMode(mode)}
          onNotifyChatMentionChange={(enabled) => controller.setNotifyChatMention(enabled)}
          onLoopbackModeChange={(mode) => void controller.setLoopbackMode(mode)}
          onLoopbackGainChange={(gain) => controller.setLoopbackGain(gain)}
          onLoopbackStop={() => void controller.stopLoopback()}
          onOpenMixer={() => {
            controller.closePreferences();
            controller.setWorkspacePage("mixer");
          }}
          onOpenAccountAuth={() => controller.openAccountAuthModal()}
          onSignOutAccount={() => void controller.logoutAuthSession()}
          onKeepSignedInChange={(enabled) => controller.setKeepSignedInThisSession(enabled)}
          onCheckForUpdates={() => void controller.checkForUpdates()}
          onUpdateChannelChange={(channel) => controller.setUpdateChannel(channel)}
          onCustomManifestUrlApply={(url) => controller.setCustomUpdateManifestUrl(url)}
          onAutoCheckForUpdatesChange={(enabled) => controller.setAutoCheckForUpdates(enabled)}
          onClearDismissedUpdate={() => controller.clearDismissedUpdateVersion()}
          onReloadForUpdate={(confirmedActiveCall) =>
            void controller.reloadForUpdate({ confirmedActiveCall })
          }
          onClose={() => controller.closePreferences()}
        />
      )}

      {statsOpen && (
        <ConnectionStatsModal
          state={state}
          inviteUrl={controller.buildCurrentInviteUrl()}
          onRefreshQoS={onRefreshQoS}
          onCopyInvite={() => void handleCopyInvite()}
          onClose={() => setStatsOpen(false)}
        />
      )}

      {audioModalUser && (
        <ParticipantAudioModal
          participant={audioModalUser}
          preference={state.participantAudio[audioModalUser.identity] ?? { gain: 1, muted: false }}
          audioMix={state.audioMix}
          preferredDownlinkMode={state.audioPrefs.downlinkAudioMode}
          isE2EEChannel={state.e2eeEnabled}
          isConnectedToServer={state.serverConnected}
          serverSupportsAudioMix={Boolean(state.serverInfo?.capabilities?.server_audio_mix)}
          isInVoiceChannel={inVoice}
          canMove={canMoveParticipant({
            participantIdentity: audioModalUser.identity,
            selfIdentity: effectiveLocalIdentityFromState(state),
            sourceChannelId: audioModalUser.channel_id,
            channels: state.channels,
            canModerateParticipants: state.canModerateParticipants,
          })}
          onMoveToChannel={() => setMovePickerUser(audioModalUser)}
          onChange={(partial) => controller.setParticipantAudio(audioModalUser.identity, partial)}
          onSwitchToServerMixed={() => controller.setDownlinkAudioMode("mixed")}
          onReset={() => controller.resetParticipantAudio(audioModalUser.identity)}
          onClose={() => setAudioModalUser(null)}
        />
      )}

      {movePickerUser && (
        <MoveParticipantModal
          participant={movePickerUser}
          selfIdentity={effectiveLocalIdentityFromState(state)}
          channels={state.channels}
          canModerateParticipants={state.canModerateParticipants}
          onSelectTarget={(targetChannelId) => {
            const targetUser = movePickerUser;
            setMovePickerUser(null);
            void handleMoveParticipant(targetUser.channel_id, targetChannelId, targetUser.identity);
          }}
          onClose={() => setMovePickerUser(null)}
        />
      )}

      {pendingMovePassword && (
        <MovePasswordModal
          participantName={pendingMovePassword.participantName}
          targetChannelName={pendingMovePassword.targetChannelName}
          errorMessage={pendingMovePassword.errorMessage}
          submitting={pendingMovePassword.submitting}
          onSubmit={(password) => {
            const current = pendingMovePassword;
            setPendingMovePassword({ ...current, submitting: true, errorMessage: null });
            void handleMoveParticipant(
              current.sourceChannelId,
              current.targetChannelId,
              current.identity,
              password,
            );
          }}
          onClose={() => setPendingMovePassword(null)}
        />
      )}

      {state.goLiveModalOpen && (
        <GoLiveModal
          state={state}
          onSelectTab={(tab) => controller.setGoLiveTab(tab)}
          onStartScreenShare={(preset, includeAudio, showCursor) =>
            controller.startScreenShare(preset, includeAudio, showCursor)
          }
          onStopScreenShare={() => controller.stopScreenShare()}
          onCreateWhip={(title, preset, password) =>
            controller.createWhipIngress(title, preset, password)
          }
          onStopWhip={(ingressId) => controller.stopWhipIngress(ingressId)}
          onResetWhip={(title, preset, password) =>
            controller.resetWhipIngress(title, preset, password)
          }
          onClose={() => controller.closeGoLiveModal()}
        />
      )}

      {nodeSettingsChannelId && (() => {
        const targetChannel = state.channels.find((c) => c.id === nodeSettingsChannelId);
        if (!targetChannel) return null;
        return (
          <ChannelNodeSettingsModal
            channel={targetChannel}
            mediaNodes={state.mediaNodes}
            loading={state.mediaNodesLoading}
            error={state.mediaNodesError}
            onRefresh={() => void controller.refreshMediaNodes()}
            onSave={(voiceNodeId, streamNodeId) =>
              controller.updateChannelMediaNodes(targetChannel.id, voiceNodeId, streamNodeId)
            }
            onClose={() => setNodeSettingsChannelId(null)}
          />
        );
      })()}

      {state.accountAuthModalOpen && (
        <AccountAuthModal
          state={state}
          initialMode={state.accountAuthInitialMode}
          onAuthenticate={(request) => controller.authenticateSession(request)}
          onClose={() => controller.closeAccountAuthModal()}
        />
      )}

      {renderToasts()}
      <UpdatePromptPill
        update={state.update}
        inVoice={inVoice}
        onReload={(confirmedActiveCall) =>
          void controller.reloadForUpdate({ confirmedActiveCall })
        }
        onDismiss={(version) => controller.dismissUpdatePrompt(version)}
      />
    </div>
  );
}
