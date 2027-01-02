import { Component } from "preact";
import { useEffect, useMemo, useRef, useState } from "preact/hooks";
import type { ChannelNode, PresenceParticipant } from "../index.ts";
import {
  DIRECT_MESSAGE_UI_STYLE,
  INITIAL_SIDEBAR_SEARCH_STATE,
  PASSIVE_SCROLL_LISTENER_OPTIONS,
  SIDEBAR_SEARCH_DISMISS_THRESHOLD_PX,
  SIDEBAR_SEARCH_REVEAL_THRESHOLD_PX,
  SIDEBAR_SEARCH_WHEEL_IDLE_RESET_MS,
  SIDEBAR_SEARCH_WHEEL_REVEAL_THRESHOLD_PX,
  areChannelRowPropsEqual,
  areParticipantRowPropsEqual,
  buildFilteredChannelTree,
  buildParticipantMapByChannel,
  canMoveParticipant,
  classifyChannelPresentationKind,
  detectPreferredLocale,
  effectiveLocalIdentityFromState,
  formatAudioProfileBadge,
  formatRelativeDirectTime,
  getActiveLiveStreams,
  getActiveSwitchingChannelId,
  getChannelRowPresentation,
  getDirectMessageLabels,
  getMentionLabels,
  isInternalUserId,
  isSignedInToAccount,
  preferredDisplayLabel,
  preferredHandle,
  reduceSidebarSearchState,
  resolveChannelRowAction,
  resolveParticipantDragMove,
  sanitizeAvatarUrl,
  sumDirectUnreadCount,
} from "./state.ts";
import type {
  ChannelPresentationInput,
  ChannelRowAction,
  ChannelRowComparable,
  ChannelSwitchState,
  ParticipantRowComparable,
  SidebarSearchState,
  SpeakingStateSnapshot,
  WebAppViewState,
} from "./state.ts";
import {
  formatUnreadBadgeCount,
  isBlankAreaDomTarget,
  shouldBlurOnBlankAreaClick,
} from "./imessage.ts";
import { ReaderAvatar } from "./ReadReceiptComponents.tsx";
import { ScrollEdgeOverlays, useScrollEdges } from "./useScrollEdges.tsx";
import {
  IconBan,
  IconBroadcast,
  IconChevronRight,
  IconHash,
  IconLink,
  IconLock,
  IconLogOut,
  IconMessage,
  IconMicOff,
  IconPhone,
  IconPlay,
  IconPlus,
  IconSearch,
  IconShieldCheck,
  IconSliders,
  IconSpeakerOff,
  IconUser,
} from "./Icons.tsx";

const DRAG_PARTICIPANT_MIME = "application/x-mumbo-participant";

function InlineIconFolder({ size = 13, filled = false }: { size?: number; filled?: boolean }) {
  return (
    <svg
      width={size}
      height={size}
      viewBox="0 0 24 24"
      fill={filled ? "currentColor" : "none"}
      stroke="currentColor"
      stroke-width="1.9"
      stroke-linecap="round"
      stroke-linejoin="round"
      aria-hidden="true"
    >
      <path d="M3 6.5a2 2 0 0 1 2-2h4.2l2 2.2H19a2 2 0 0 1 2 2v8.8a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V6.5Z" />
    </svg>
  );
}

function InlineIconLockSlash({ size = 12 }: { size?: number }) {
  return (
    <svg
      width={size}
      height={size}
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      stroke-width="1.9"
      stroke-linecap="round"
      stroke-linejoin="round"
      aria-hidden="true"
    >
      <line x1="3" y1="3" x2="21" y2="21" />
      <path d="M7.5 11H17a2 2 0 0 1 2 2v5.5a2 2 0 0 1-.4 1.2" />
      <path d="M15.5 20.5H7a2 2 0 0 1-2-2V13a2 2 0 0 1 1.6-1.95" />
      <path d="M8.5 8.5V7a3.5 3.5 0 0 1 6.7-1.4" />
    </svg>
  );
}

interface DraggedParticipant {
  sourceChannelId: string;
  identity: string;
  isSelf: boolean;
}

interface ChannelRowProps extends ChannelRowComparable {
  unreadMentionsAria: string;
  onSelect: () => void;
  onJoin: () => void;
  onToggleCollapse: () => void;
  onContextMenu: (e: MouseEvent) => void;
  onDragOver: (e: DragEvent) => void;
  onDragLeave: (e: DragEvent) => void;
  onDrop: (e: DragEvent) => void;
}

class ChannelRow extends Component<ChannelRowProps> {
  shouldComponentUpdate(nextProps: Readonly<ChannelRowProps>): boolean {
    return !areChannelRowPropsEqual(this.props, nextProps);
  }

  render() {
    const {
      name,
      description,
      maxUsers,
      memberCount,
      e2eeEnabled,
      e2eeMode,
      audioProfile,
      presentationKind = "channel",
      depth,
      hasChildren,
      isExpanded,
      isSelected,
      isCurrent,
      isSwitching,
      liveCount,
      unreadCount,
      mentionUnreadCount,
      isDropTarget,
      isDropDenied,
      unreadMentionsAria,
      onSelect,
      onJoin,
      onToggleCollapse,
      onContextMenu,
      onDragOver,
      onDragLeave,
      onDrop,
    } = this.props;
    const presentation = getChannelRowPresentation(presentationKind, isExpanded);
    const kindClass =
      presentationKind === "categoryFolder"
        ? " kind-category-folder"
        : presentationKind === "restrictedChannel"
          ? " kind-restricted"
          : presentationKind === "passwordChannel"
            ? " kind-password"
            : "";
    const full = maxUsers > 0 && memberCount >= maxUsers;
    const profileBadge = formatAudioProfileBadge(audioProfile);
    const unreadBadge = formatUnreadBadgeCount(unreadCount);
    const countLabel = maxUsers > 0 ? `${memberCount}/${maxUsers}` : `${memberCount}`;
    const showCountBadge = !(presentation.isCategoryFolder && memberCount === 0 && maxUsers === 0);
    const rowTitle =
      presentationKind === "categoryFolder"
        ? `Category folder — click to ${isExpanded ? "collapse" : "expand"}`
        : presentationKind === "restrictedChannel"
          ? "Restricted: enter permission denied"
          : undefined;
    const dispatchRowAction = (action: ChannelRowAction) => {
      if (action === "select") onSelect();
      else if (action === "join") onJoin();
      else if (action === "toggle_collapse") onToggleCollapse();
    };

    return (
      <div
        class={`channel-row${kindClass}${isCurrent ? " current" : isSelected ? " selected" : ""}${isSwitching ? " switching" : ""}${isDropTarget ? " drop-target" : isDropDenied ? " drop-denied" : ""}`}
        style={{ paddingLeft: `calc(var(--row-pad-h) + ${depth} * var(--indent-unit))` }}
        title={rowTitle}
        onClick={() => dispatchRowAction(resolveChannelRowAction(presentationKind, "click"))}
        onDblClick={() => dispatchRowAction(resolveChannelRowAction(presentationKind, "dblclick"))}
        onContextMenu={onContextMenu}
        onDragOver={onDragOver}
        onDragLeave={onDragLeave}
        onDrop={onDrop}
        role="treeitem"
        aria-expanded={hasChildren ? isExpanded : undefined}
        aria-selected={isSelected}
        tabIndex={0}
        onKeyDown={(e) => {
          if (e.key === "Enter") {
            dispatchRowAction(resolveChannelRowAction(presentationKind, "enter"));
          } else if (e.key === " ") {
            e.preventDefault();
            dispatchRowAction(resolveChannelRowAction(presentationKind, "space"));
          } else if (e.key === "ArrowLeft" && hasChildren && isExpanded) {
            e.preventDefault();
            onToggleCollapse();
          } else if (e.key === "ArrowRight" && hasChildren && !isExpanded) {
            e.preventDefault();
            onToggleCollapse();
          }
        }}
      >
        <button
          type="button"
          class={`chevron-btn${hasChildren ? "" : " hidden"}${isExpanded ? " expanded" : ""}`}
          aria-label={isExpanded ? `Collapse ${name}` : `Expand ${name}`}
          onClick={(e) => {
            e.stopPropagation();
            onToggleCollapse();
          }}
        >
          <IconChevronRight />
        </button>

        {presentation.leadingIcon === "hash" ? (
          <span class="channel-kind-icon channel" aria-hidden="true">
            <IconHash size={12} />
          </span>
        ) : presentation.leadingIcon === "folder" || presentation.leadingIcon === "folder-fill" ? (
          <span
            class="channel-kind-icon category-folder"
            role="img"
            aria-label={presentation.leadingIconLabel}
            title={presentation.leadingIconLabel}
          >
            <InlineIconFolder size={13} filled={presentation.leadingIcon === "folder-fill"} />
          </span>
        ) : (
          <span
            class="channel-kind-icon restricted"
            role="img"
            aria-label={presentation.leadingIconLabel}
            title="Restricted: enter permission denied"
          >
            <InlineIconLockSlash size={12} />
          </span>
        )}
        <span class="channel-name" title={description || name}>
          {name}
        </span>

        {isSwitching && (
          <span class="channel-row-spinner" aria-hidden="true" />
        )}

        {e2eeEnabled && (
          <span class="channel-badge e2ee" title={`E2EE: ${e2eeMode ?? "enabled"}`}>
            <IconLock />
          </span>
        )}
        {presentation.showsTrailingPasswordBadge && (
          <span
            class="channel-badge password"
            role="img"
            aria-label="Password required"
            title="Password required to join"
          >
            <IconLock size={10} />
          </span>
        )}
        {liveCount > 0 && (
          <span
            class="live-badge-pill channel-live-badge"
            aria-label={liveCount === 1 ? "1 live stream active" : `${liveCount} live streams active`}
            title={liveCount === 1 ? "1 live stream active" : `${liveCount} live streams active`}
          >
            <span class="live-badge-dot" aria-hidden="true" />
            {liveCount > 1 ? `LIVE ${liveCount}` : "LIVE"}
          </span>
        )}
        {profileBadge && <span class="channel-badge">{profileBadge}</span>}

        {mentionUnreadCount > 0 && (
          <span
            class="channel-mention-badge"
            aria-label={unreadMentionsAria}
            title={unreadMentionsAria}
          >
            @
          </span>
        )}

        {unreadBadge && (
          <span
            class="channel-unread-badge"
            aria-label={`${unreadCount} unread messages`}
            title={`${unreadCount} unread messages`}
          >
            {unreadBadge}
          </span>
        )}

        {showCountBadge && (
          <span class={`channel-count${full ? " full" : ""}`}>{countLabel}</span>
        )}

        {presentation.showsJoinAction && isSelected && !isCurrent && !isSwitching && (
          <button
            type="button"
            class="channel-join-btn"
            disabled={full && !isCurrent}
            onClick={(e) => {
              e.stopPropagation();
              onJoin();
            }}
          >
            Join
          </button>
        )}
      </div>
    );
  }
}

interface ParticipantRowProps extends ParticipantRowComparable {
  onDragStart: (e: DragEvent) => void;
  onDragEnd: () => void;
  onClick: () => void;
  onContextMenu: (e: MouseEvent) => void;
  onAvatarError: (avatarKey: string) => void;
}

class ParticipantRow extends Component<ParticipantRowProps> {
  shouldComponentUpdate(nextProps: Readonly<ParticipantRowProps>): boolean {
    return !areParticipantRowPropsEqual(this.props, nextProps);
  }

  render() {
    const {
      identity,
      displayName,
      isSelf,
      isMuted,
      avatarUrl,
      isTalking,
      audioPref,
      canDragMove,
      hasFailedAvatar,
      isDraggingThis,
      depth,
      onDragStart,
      onDragEnd,
      onClick,
      onContextMenu,
      onAvatarError,
    } = this.props;
    const gainPct = Math.round((audioPref?.gain ?? 1) * 100);
    const showGain = !isSelf && gainPct !== 100;
    const isLocalMuted = !isSelf && audioPref?.muted === true;
    const safeAvatarUrl = sanitizeAvatarUrl(avatarUrl);
    const avatarKey = safeAvatarUrl ? `${identity}:${safeAvatarUrl}` : "";
    const hasRenderableAvatar = Boolean(safeAvatarUrl && !hasFailedAvatar);

    return (
      <div
        class={`participant-row${isSelf ? " self" : ""}${isDraggingThis ? " dragging" : ""}`}
        style={{
          marginLeft: `calc(${depth + 1} * var(--indent-unit) + 6px)`,
        }}
        draggable={canDragMove}
        onDragStart={onDragStart}
        onDragEnd={onDragEnd}
        onClick={onClick}
        onContextMenu={onContextMenu}
        role="treeitem"
        aria-label={`${displayName}${isTalking ? ", speaking" : ""}${isMuted ? ", muted" : ""}${canDragMove ? ", draggable to move channel" : ""}`}
      >
        {hasRenderableAvatar && safeAvatarUrl ? (
          <span
            class={`participant-avatar has-image${isTalking ? " talking" : ""}`}
            aria-hidden="true"
          >
            <img
              src={safeAvatarUrl}
              alt=""
              draggable={false}
              onError={() => onAvatarError(avatarKey)}
            />
          </span>
        ) : (
          <span
            class={`participant-avatar bare${isTalking ? " talking" : ""}`}
            aria-hidden="true"
          >
            <IconUser size={15} />
          </span>
        )}
        <span class={`participant-name${isTalking ? " talking" : ""}`}>
          {displayName}
          {isSelf ? " (you)" : ""}
        </span>
        <span class="participant-flags">
          {showGain && <span class="gain-pill">{gainPct}%</span>}
          {isLocalMuted && (
            <span class="tone-bad" title="Locally muted">
              <IconSpeakerOff size={11} />
            </span>
          )}
          {isMuted && (
            <span class="tone-orange" title="Muted">
              <IconMicOff size={11} />
            </span>
          )}
          {!isSelf && <IconSliders size={11} />}
        </span>
      </div>
    );
  }
}

interface SubscribedChannelRowProps extends Omit<ChannelRowProps, "isSwitching"> {
  getChannelSwitchState?: () => ChannelSwitchState;
  subscribeChannelSwitch?: (listener: (sw: ChannelSwitchState) => void) => () => void;
}

function SubscribedChannelRow({
  getChannelSwitchState,
  subscribeChannelSwitch,
  ...rowProps
}: SubscribedChannelRowProps) {
  const { channelId } = rowProps;
  const [isSwitchingTarget, setIsSwitchingTarget] = useState<boolean>(() =>
    getChannelSwitchState
      ? getActiveSwitchingChannelId(getChannelSwitchState()) === channelId
      : false,
  );

  useEffect(() => {
    if (!subscribeChannelSwitch) return;
    return subscribeChannelSwitch((sw) => {
      const next = getActiveSwitchingChannelId(sw) === channelId;
      setIsSwitchingTarget((prev) => (prev === next ? prev : next));
    });
  }, [subscribeChannelSwitch, channelId]);

  const effectiveIsSwitching = subscribeChannelSwitch ? isSwitchingTarget : false;
  return <ChannelRow {...rowProps} isSwitching={effectiveIsSwitching} />;
}

interface ChannelTreePaneProps {
  state: WebAppViewState;
  getSpeakingState?: () => SpeakingStateSnapshot;
  subscribeSpeakingState?: (listener: (speaking: SpeakingStateSnapshot) => void) => () => void;
  getChannelSwitchState?: () => ChannelSwitchState;
  subscribeChannelSwitch?: (listener: (sw: ChannelSwitchState) => void) => () => void;
  searchRevealSignal?: number;
  onQueryChange: (query: string) => void;
  onToggleCollapse: (channelId: string) => void;
  onSelectChannel: (channelId: string) => void;
  onJoinChannel: (channelId: string) => void;
  onMoveParticipant?: (
    sourceChannelId: string,
    targetChannelId: string,
    identity: string,
  ) => void;
  onRequestMoveParticipant?: (participant: PresenceParticipant) => void;
  onOpenParticipantAudio: (participant: PresenceParticipant) => void;
  onOpenGoLive?: (channelId: string) => void;
  onWatchLive?: (channelId: string) => void;
  onCopyChannelInvite?: (channelId: string) => void;
  onOpenChannelNodes?: (channelId: string) => void;
  onOpenDirectMessage?: (peerIdentity: string, displayName?: string) => void;
  onToggleDirectSection?: () => void;
  onToggleIgnoreUser?: (identity: string, ignored: boolean) => void;
  onOpenAccountAuth?: () => void;
  onDisconnectServer?: () => void;
  getCachedUserAvatarUrl?: (userId: string, knownETag?: string) => string | null;
  onLoadUserAvatarUrl?: (userId: string, knownETag?: string) => Promise<string | null>;
}

export function ChannelTreePane({
  state,
  getSpeakingState,
  subscribeSpeakingState,
  getChannelSwitchState,
  subscribeChannelSwitch,
  searchRevealSignal = 0,
  onQueryChange,
  onToggleCollapse,
  onSelectChannel,
  onJoinChannel,
  onMoveParticipant,
  onRequestMoveParticipant,
  onOpenParticipantAudio,
  onOpenGoLive,
  onWatchLive,
  onCopyChannelInvite,
  onOpenChannelNodes,
  onOpenDirectMessage,
  onToggleDirectSection,
  onToggleIgnoreUser,
  onOpenAccountAuth,
  onDisconnectServer,
  getCachedUserAvatarUrl,
  onLoadUserAvatarUrl,
}: ChannelTreePaneProps) {
  const [liveSpeakingState, setLiveSpeakingState] = useState<SpeakingStateSnapshot>(() =>
    getSpeakingState
      ? getSpeakingState()
      : {
          activeSpeakerIds: state.activeSpeakerIds,
          isLocalSpeaking: state.isLocalSpeaking,
          localGateOpen: state.localGateOpen,
        },
  );
  const activeSpeaking: SpeakingStateSnapshot = subscribeSpeakingState
    ? liveSpeakingState
    : {
        activeSpeakerIds: state.activeSpeakerIds,
        isLocalSpeaking: state.isLocalSpeaking,
        localGateOpen: state.localGateOpen,
      };

  useEffect(() => {
    if (!subscribeSpeakingState) return;
    return subscribeSpeakingState(setLiveSpeakingState);
  }, [subscribeSpeakingState]);

  const [contextMenu, setContextMenu] = useState<
    | { kind: "channel"; channelId: string; hasSubChannels: boolean; x: number; y: number }
    | { kind: "participant"; participant: PresenceParticipant; x: number; y: number }
    | null
  >(null);
  const [searchState, setSearchState] = useState<SidebarSearchState>(() => ({
    ...INITIAL_SIDEBAR_SEARCH_STATE,
    query: state.channelQuery,
    shouldShowBar: state.channelQuery.trim().length > 0,
    revealed: state.channelQuery.trim().length > 0,
  }));
  const [draggingParticipant, setDraggingParticipant] = useState<DraggedParticipant | null>(null);
  const [dropHover, setDropHover] = useState<{
    channelId: string;
    allowed: boolean;
  } | null>(null);
  const [failedAvatars, setFailedAvatars] = useState<Record<string, true>>({});
  const [dmPickerOpen, setDmPickerOpen] = useState(false);
  const [dmPickerQuery, setDmPickerQuery] = useState("");
  const [dmPickerAnchor, setDmPickerAnchor] = useState<{ top: number; left: number } | null>(null);

  const dmPickerRef = useRef<HTMLDivElement | null>(null);
  const dmPickerSearchRef = useRef<HTMLInputElement | null>(null);
  const dmPlusBtnRef = useRef<HTMLButtonElement | null>(null);
  const pointerDownPosRef = useRef<{ x: number; y: number; blank: boolean } | null>(null);
  const searchInputRef = useRef<HTMLInputElement | null>(null);
  const channelListRef = useRef<HTMLDivElement | null>(null);
  const wheelPullAccumRef = useRef(0);
  const wheelPullResetTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);
  const touchStartYRef = useRef<number | null>(null);
  const lastRevealSignalRef = useRef(searchRevealSignal);
  const draggingRef = useRef<DraggedParticipant | null>(null);

  useEffect(() => {
    setSearchState((prev) => {
      if (prev.query === state.channelQuery) return prev;
      return reduceSidebarSearchState(prev, { type: "query_change", query: state.channelQuery });
    });
  }, [state.channelQuery]);

  useEffect(() => {
    if (searchRevealSignal <= lastRevealSignalRef.current) return;
    lastRevealSignalRef.current = searchRevealSignal;
    setSearchState((prev) => reduceSidebarSearchState(prev, { type: "shortcut_focus" }));
    requestAnimationFrame(() => {
      searchInputRef.current?.focus();
      searchInputRef.current?.select();
    });
  }, [searchRevealSignal]);

  useEffect(() => {
    return () => {
      if (wheelPullResetTimerRef.current !== null) {
        clearTimeout(wheelPullResetTimerRef.current);
      }
    };
  }, []);

  useEffect(() => {
    if (!contextMenu) return;
    const close = () => setContextMenu(null);
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === "Escape") close();
    };
    window.addEventListener("click", close);
    window.addEventListener("keydown", onKeyDown);
    return () => {
      window.removeEventListener("click", close);
      window.removeEventListener("keydown", onKeyDown);
    };
  }, [contextMenu]);

  useEffect(() => {
    if (!dmPickerOpen) return;
    requestAnimationFrame(() => {
      dmPickerSearchRef.current?.focus({ preventScroll: true });
    });
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        e.preventDefault();
        e.stopPropagation();
        setDmPickerOpen(false);
        dmPlusBtnRef.current?.focus({ preventScroll: true });
      }
    };
    const onPointerDown = (e: MouseEvent) => {
      const target = e.target;
      if (
        target instanceof Node &&
        (dmPickerRef.current?.contains(target) || dmPlusBtnRef.current?.contains(target))
      ) {
        return;
      }
      setDmPickerOpen(false);
    };
    window.addEventListener("keydown", onKeyDown, true);
    window.addEventListener("mousedown", onPointerDown, true);
    return () => {
      window.removeEventListener("keydown", onKeyDown, true);
      window.removeEventListener("mousedown", onPointerDown, true);
    };
  }, [dmPickerOpen]);

  const clearDragState = () => {
    draggingRef.current = null;
    setDraggingParticipant(null);
    setDropHover(null);
  };

  useEffect(() => {
    const listEl = channelListRef.current;
    if (!listEl) return;

    const handleWheelReveal = (e: WheelEvent) => {
      if (listEl.scrollTop > 0) {
        wheelPullAccumRef.current = 0;
        return;
      }
      const nowMs = typeof performance !== "undefined" ? performance.now() : Date.now();
      if (e.deltaY === 0) return;

      const resetTimer = () => {
        if (wheelPullResetTimerRef.current !== null) {
          clearTimeout(wheelPullResetTimerRef.current);
        }
        wheelPullResetTimerRef.current = setTimeout(() => {
          wheelPullAccumRef.current = 0;
          wheelPullResetTimerRef.current = null;
        }, SIDEBAR_SEARCH_WHEEL_IDLE_RESET_MS);
      };

      if (e.deltaY < 0) {
        // Direction reversal resets accumulator before accumulating pull-down reveal.
        if (wheelPullAccumRef.current < 0) wheelPullAccumRef.current = 0;
        wheelPullAccumRef.current += Math.abs(e.deltaY);
        resetTimer();
        if (wheelPullAccumRef.current >= SIDEBAR_SEARCH_WHEEL_REVEAL_THRESHOLD_PX) {
          const offset = Math.max(wheelPullAccumRef.current, SIDEBAR_SEARCH_WHEEL_REVEAL_THRESHOLD_PX);
          wheelPullAccumRef.current = 0;
          setSearchState((prev) =>
            reduceSidebarSearchState(prev, { type: "pull", offsetPx: offset, nowMs }),
          );
        }
      } else if (e.deltaY > 0) {
        // Pull-up-to-hide when search bar is revealed and query is empty.
        if (wheelPullAccumRef.current > 0) wheelPullAccumRef.current = 0;
        wheelPullAccumRef.current -= Math.abs(e.deltaY);
        resetTimer();
        if (Math.abs(wheelPullAccumRef.current) >= SIDEBAR_SEARCH_DISMISS_THRESHOLD_PX) {
          const offset = wheelPullAccumRef.current;
          wheelPullAccumRef.current = 0;
          setSearchState((prev) =>
            reduceSidebarSearchState(prev, { type: "pull_dismiss", offsetPx: offset, nowMs }),
          );
        }
      }
    };

    const handleTouchStart = (e: TouchEvent) => {
      if (listEl.scrollTop > 0 || e.touches.length !== 1) {
        touchStartYRef.current = null;
        return;
      }
      touchStartYRef.current = e.touches[0].clientY;
    };

    const handleTouchMove = (e: TouchEvent) => {
      if (touchStartYRef.current === null || e.touches.length !== 1) return;
      if (listEl.scrollTop > 0) {
        touchStartYRef.current = null;
        return;
      }
      const deltaY = e.touches[0].clientY - touchStartYRef.current;
      const nowMs = typeof performance !== "undefined" ? performance.now() : Date.now();
      if (deltaY >= SIDEBAR_SEARCH_REVEAL_THRESHOLD_PX) {
        touchStartYRef.current = null;
        setSearchState((prev) =>
          reduceSidebarSearchState(prev, { type: "pull", offsetPx: deltaY, nowMs }),
        );
      } else if (deltaY <= -SIDEBAR_SEARCH_DISMISS_THRESHOLD_PX) {
        touchStartYRef.current = null;
        setSearchState((prev) =>
          reduceSidebarSearchState(prev, { type: "pull_dismiss", offsetPx: deltaY, nowMs }),
        );
      }
    };

    const handleTouchEnd = () => {
      touchStartYRef.current = null;
    };

    listEl.addEventListener("wheel", handleWheelReveal, PASSIVE_SCROLL_LISTENER_OPTIONS);
    listEl.addEventListener("touchstart", handleTouchStart, PASSIVE_SCROLL_LISTENER_OPTIONS);
    listEl.addEventListener("touchmove", handleTouchMove, PASSIVE_SCROLL_LISTENER_OPTIONS);
    listEl.addEventListener("touchend", handleTouchEnd, PASSIVE_SCROLL_LISTENER_OPTIONS);
    listEl.addEventListener("touchcancel", handleTouchEnd, PASSIVE_SCROLL_LISTENER_OPTIONS);
    return () => {
      listEl.removeEventListener("wheel", handleWheelReveal);
      listEl.removeEventListener("touchstart", handleTouchStart);
      listEl.removeEventListener("touchmove", handleTouchMove);
      listEl.removeEventListener("touchend", handleTouchEnd);
      listEl.removeEventListener("touchcancel", handleTouchEnd);
    };
  }, []);

  const readActiveDrag = (e: DragEvent): DraggedParticipant | null => {
    if (draggingRef.current) return draggingRef.current;
    if (draggingParticipant) return draggingParticipant;
    try {
      const raw = e.dataTransfer?.getData(DRAG_PARTICIPANT_MIME);
      if (!raw) return null;
      const parsed = JSON.parse(raw) as Partial<DraggedParticipant>;
      if (
        typeof parsed.sourceChannelId === "string" &&
        typeof parsed.identity === "string" &&
        parsed.sourceChannelId &&
        parsed.identity
      ) {
        return {
          sourceChannelId: parsed.sourceChannelId,
          identity: parsed.identity,
          isSelf: Boolean(parsed.isSelf),
        };
      }
    } catch {
      return null;
    }
    return null;
  };

  const locale = detectPreferredLocale();
  const selfIdentity = effectiveLocalIdentityFromState(state);
  const signedInAccount = isSignedInToAccount(state.accountSummary) ? state.accountSummary : null;
  const mentionLabels = useMemo(() => getMentionLabels(locale), [locale]);
  const dmLabels = useMemo(() => getDirectMessageLabels(locale), [locale]);
  const participantMap = useMemo(
    () => buildParticipantMapByChannel(state.participants),
    [state.participants],
  );
  const onlineParticipantById = useMemo(() => {
    const map = new Map<string, PresenceParticipant>();
    for (const p of state.participants) {
      map.set(p.identity, p);
    }
    return map;
  }, [state.participants]);
  const ignoredSet = useMemo(() => new Set(state.ignoredIdentities), [state.ignoredIdentities]);
  const tree = useMemo(
    () => buildFilteredChannelTree(state.channels, state.participants, state.channelQuery),
    [state.channels, state.participants, state.channelQuery],
  );
  const collapsed = useMemo(
    () => new Set(state.collapsedChannelIds),
    [state.collapsedChannelIds],
  );
  const speaking = useMemo(
    () => new Set(activeSpeaking.activeSpeakerIds),
    [activeSpeaking.activeSpeakerIds],
  );
  const hasQuery = state.channelQuery.trim().length > 0;
  const totalDmUnread = useMemo(
    () => sumDirectUnreadCount(state.directConversations, state.unreadCountByPeer),
    [state.directConversations, state.unreadCountByPeer],
  );
  const totalDmUnreadBadge = formatUnreadBadgeCount(totalDmUnread);
  const { edges: channelListEdges } = useScrollEdges(channelListRef, {
    hasContent: tree.length > 0 || state.directConversations.length > 0,
    deps: [tree.length, state.participants.length, state.directConversations.length, state.directSectionCollapsed, state.collapsedChannelIds.length],
  });

  // Build searchable candidate list for "+ New Direct Message" picker (excluding self).
  const pickerUsers = useMemo(() => {
    const seen = new Map<
      string,
      {
        identity: string;
        displayName: string;
        isOnline: boolean;
        isIgnored: boolean;
        hasAvatar?: boolean;
        avatarETag?: string;
        avatarUrl?: string;
      }
    >();
    const selfId = selfIdentity.trim();
    for (const p of state.participants) {
      const id = p.identity.trim();
      if (!id || id === selfId) continue;
      seen.set(id, {
        identity: id,
        displayName: preferredDisplayLabel({
          displayName: p.display_name,
          userId: id,
          isGuest: !isInternalUserId(id),
        }),
        isOnline: true,
        isIgnored: ignoredSet.has(id),
        ...(p.avatar_url ? { avatarUrl: p.avatar_url } : {}),
      });
    }
    for (const conv of state.directConversations) {
      const id = conv.peer_identity.trim();
      if (!id || id === selfId) continue;
      const existing = seen.get(id);
      if (existing) {
        if (conv.peer_has_avatar !== undefined) existing.hasAvatar = conv.peer_has_avatar;
        if (conv.peer_avatar_etag) existing.avatarETag = conv.peer_avatar_etag;
        if (
          conv.peer_display_name &&
          !isInternalUserId(conv.peer_display_name) &&
          (existing.displayName === id ||
            existing.displayName === "Member" ||
            isInternalUserId(existing.displayName))
        ) {
          existing.displayName = conv.peer_display_name.trim();
        }
      } else {
        seen.set(id, {
          identity: id,
          displayName: preferredDisplayLabel({
            displayName: conv.peer_display_name,
            userId: id,
            isGuest: !isInternalUserId(id),
          }),
          isOnline: onlineParticipantById.has(id),
          isIgnored: ignoredSet.has(id),
          hasAvatar: conv.peer_has_avatar,
          avatarETag: conv.peer_avatar_etag,
        });
      }
    }
    const q = dmPickerQuery.trim().toLowerCase();
    return Array.from(seen.values())
      .filter((u) => {
        if (!q) return true;
        return u.displayName.toLowerCase().includes(q) || u.identity.toLowerCase().includes(q);
      })
      .sort((a, b) => {
        if (a.isOnline !== b.isOnline) return a.isOnline ? -1 : 1;
        const an = a.displayName.toLowerCase();
        const bn = b.displayName.toLowerCase();
        if (an !== bn) return an < bn ? -1 : 1;
        return a.identity < b.identity ? -1 : 1;
      });
  }, [selfIdentity, state.participants, state.directConversations, ignoredSet, onlineParticipantById, dmPickerQuery]);

  const renderNode = (node: ChannelNode, depth: number) => {
    const ch = node.channel;
    const members = participantMap[ch.id] ?? [];
    const hasSubChannels = node.children.length > 0;
    const hasChildren = hasSubChannels || members.length > 0;
    const presentationKind = classifyChannelPresentationKind(
      ch as ChannelPresentationInput,
      hasSubChannels,
    );
    const isExpanded = hasQuery || !collapsed.has(ch.id);
    const isSelected = state.activeDirectPeer === null && state.selectedChannelId === ch.id;
    const isCurrent = state.joinedChannelId === ch.id;
    const activeStreams = getActiveLiveStreams(state.liveStreamsByChannel[ch.id]);
    const liveCount = activeStreams.length;
    const unreadCount = state.unreadCountByChannel[ch.id] ?? 0;
    const mentionUnreadCount = state.mentionUnreadCountByChannel[ch.id] ?? 0;
    const isDropTarget = dropHover?.channelId === ch.id && dropHover.allowed;
    const isDropDenied = dropHover?.channelId === ch.id && !dropHover.allowed;

    return (
      <div key={ch.id} class="channel-branch">
        <SubscribedChannelRow
          channelId={ch.id}
          name={ch.name}
          description={ch.description}
          maxUsers={ch.max_users}
          memberCount={members.length}
          e2eeEnabled={Boolean(ch.e2ee_enabled)}
          e2eeMode={ch.e2ee_mode}
          audioProfile={ch.audio_profile}
          presentationKind={presentationKind}
          depth={depth}
          hasChildren={hasChildren}
          isExpanded={isExpanded}
          isSelected={isSelected}
          isCurrent={isCurrent}
          getChannelSwitchState={getChannelSwitchState}
          subscribeChannelSwitch={subscribeChannelSwitch}
          liveCount={liveCount}
          unreadCount={unreadCount}
          mentionUnreadCount={mentionUnreadCount}
          isDropTarget={isDropTarget}
          isDropDenied={isDropDenied}
          unreadMentionsAria={mentionLabels.unreadMentionsAria(mentionUnreadCount)}
          onSelect={() => onSelectChannel(ch.id)}
          onJoin={() => onJoinChannel(ch.id)}
          onToggleCollapse={() => onToggleCollapse(ch.id)}
          onContextMenu={(e) => {
            e.preventDefault();
            e.stopPropagation();
            setContextMenu({
              kind: "channel",
              channelId: ch.id,
              hasSubChannels,
              x: e.clientX,
              y: e.clientY,
            });
          }}
          onDragOver={(e) => {
            const drag = draggingRef.current ?? draggingParticipant;
            if (!drag) return;
            const resolution = resolveParticipantDragMove({
              sourceChannelId: drag.sourceChannelId,
              targetChannelId: ch.id,
              identity: drag.identity,
              selfIdentity,
              channels: state.channels,
              canModerateParticipants: state.canModerateParticipants,
            });
            e.preventDefault();
            if (e.dataTransfer) {
              e.dataTransfer.dropEffect = resolution.allowed ? "move" : "none";
            }
            if (
              !dropHover ||
              dropHover.channelId !== ch.id ||
              dropHover.allowed !== resolution.allowed
            ) {
              setDropHover({ channelId: ch.id, allowed: resolution.allowed });
            }
          }}
          onDragLeave={(e) => {
            const related = e.relatedTarget;
            if (related instanceof Node && (e.currentTarget as HTMLElement).contains(related)) return;
            if (dropHover?.channelId === ch.id) {
              setDropHover(null);
            }
          }}
          onDrop={(e) => {
            const drag = readActiveDrag(e);
            clearDragState();
            if (!drag) return;
            e.preventDefault();
            const resolution = resolveParticipantDragMove({
              sourceChannelId: drag.sourceChannelId,
              targetChannelId: ch.id,
              identity: drag.identity,
              selfIdentity,
              channels: state.channels,
              canModerateParticipants: state.canModerateParticipants,
            });
            if (!resolution.allowed) return;
            onMoveParticipant?.(drag.sourceChannelId, ch.id, drag.identity);
          }}
        />

        {isExpanded && members.length > 0 && (
          <div class="channel-members">
            {members.map((member) => {
              const isSelf = member.identity === selfIdentity;
              const isTalking = isSelf
                ? activeSpeaking.isLocalSpeaking
                : speaking.has(member.identity);
              const localMix = state.participantAudio[member.identity];
              const canDragMove = canMoveParticipant({
                participantIdentity: member.identity,
                selfIdentity,
                sourceChannelId: ch.id,
                channels: state.channels,
                canModerateParticipants: state.canModerateParticipants,
              });
              const safeAvatarUrl = sanitizeAvatarUrl(member.avatar_url);
              const avatarKey = safeAvatarUrl ? `${member.identity}:${safeAvatarUrl}` : "";
              const hasFailedAvatar = Boolean(avatarKey && failedAvatars[avatarKey]);
              const isDraggingThis =
                draggingParticipant?.identity === member.identity &&
                draggingParticipant?.sourceChannelId === ch.id;

              return (
                <ParticipantRow
                  key={`${ch.id}:${member.identity}`}
                  channelId={ch.id}
                  identity={member.identity}
                  displayName={member.display_name || member.identity}
                  isSelf={isSelf}
                  isMuted={Boolean(member.is_muted)}
                  avatarUrl={member.avatar_url}
                  isTalking={isTalking}
                  audioPref={localMix}
                  canDragMove={canDragMove}
                  hasFailedAvatar={hasFailedAvatar}
                  isDraggingThis={isDraggingThis}
                  depth={depth}
                  onDragStart={(e) => {
                    if (!canDragMove) {
                      e.preventDefault();
                      return;
                    }
                    const payload: DraggedParticipant = {
                      sourceChannelId: ch.id,
                      identity: member.identity,
                      isSelf,
                    };
                    draggingRef.current = payload;
                    setDraggingParticipant(payload);
                    if (e.dataTransfer) {
                      e.dataTransfer.effectAllowed = "move";
                      e.dataTransfer.setData(DRAG_PARTICIPANT_MIME, JSON.stringify(payload));
                      e.dataTransfer.setData("text/plain", member.display_name || member.identity);
                    }
                  }}
                  onDragEnd={clearDragState}
                  onClick={() => {
                    if (!isSelf) onOpenParticipantAudio(member);
                  }}
                  onContextMenu={(e) => {
                    if (!canDragMove && isSelf) return;
                    e.preventDefault();
                    e.stopPropagation();
                    setContextMenu({
                      kind: "participant",
                      participant: member,
                      x: e.clientX,
                      y: e.clientY,
                    });
                  }}
                  onAvatarError={(key) => {
                    setFailedAvatars((prev) => ({ ...prev, [key]: true }));
                  }}
                />
              );
            })}
          </div>
        )}

        {isExpanded && node.children.length > 0 && (
          <div class="channel-children">
            {node.children.map((child) => renderNode(child, depth + 1))}
          </div>
        )}
      </div>
    );
  };

  return (
    <section
      class="channels-pane"
      aria-label="Channels"
      onPointerDown={(e) => {
        pointerDownPosRef.current = {
          x: e.clientX,
          y: e.clientY,
          blank: isBlankAreaDomTarget(e.target),
        };
      }}
      onClick={(e) => {
        const down = pointerDownPosRef.current;
        pointerDownPosRef.current = null;
        const selectionText = typeof window !== "undefined" ? (window.getSelection()?.toString() ?? "") : "";
        const dragDistancePx = down
          ? Math.hypot(e.clientX - down.x, e.clientY - down.y)
          : 0;
        if (
          shouldBlurOnBlankAreaClick({
            isElement: e.target instanceof Element,
            matchesInteractiveSelector: !isBlankAreaDomTarget(e.target),
            hasActiveTextSelection: selectionText.length > 0,
            dragDistancePx,
          }) &&
          (!down || down.blank)
        ) {
          setSearchState((prev) => reduceSidebarSearchState(prev, { type: "blank_tap" }));
          const active = typeof document !== "undefined" ? document.activeElement : null;
          if (active instanceof HTMLElement && (active.tagName === "INPUT" || active.tagName === "TEXTAREA")) {
            active.blur();
          }
        }
      }}
    >
      <div
        class={`pane-search-shell${searchState.shouldShowBar ? " revealed" : ""}`}
        aria-hidden={!searchState.shouldShowBar}
      >
        <div class="pane-search-wrap">
          <span class="pane-search-icon" aria-hidden="true">
            <IconSearch />
          </span>
          <input
            ref={searchInputRef}
            type="search"
            class="pane-search"
            placeholder="Filter channels or users"
            value={state.channelQuery}
            tabIndex={searchState.shouldShowBar ? 0 : -1}
            onFocus={() => {
              setSearchState((prev) => reduceSidebarSearchState(prev, { type: "focus" }));
            }}
            onBlur={() => {
              setSearchState((prev) => reduceSidebarSearchState(prev, { type: "blur" }));
            }}
            onInput={(e) => {
              const nextValue = (e.currentTarget as HTMLInputElement).value;
              setSearchState((prev) =>
                reduceSidebarSearchState(prev, { type: "query_change", query: nextValue }),
              );
              onQueryChange(nextValue);
            }}
            onKeyDown={(e) => {
              if (e.key === "Escape") {
                e.preventDefault();
                e.stopPropagation();
                setSearchState((prev) => reduceSidebarSearchState(prev, { type: "escape" }));
                onQueryChange("");
                e.currentTarget.blur();
              }
            }}
            aria-label="Filter channels or users"
          />
        </div>
      </div>

      {/* No horizontal divider beneath revealed search bar when no hidden-channels bar is present (#707 / #711). */}
      <div class="scroll-edge-host channel-list-scroll-host">
        <div
          ref={channelListRef}
          class="channel-list"
          role="tree"
          aria-label="Channel tree"
        >
        {tree.length === 0 ? (
          <div class="chat-empty">
            <p>{hasQuery ? "No matching channels." : "No channels available."}</p>
          </div>
        ) : (
          tree.map((node) => renderNode(node, 0))
        )}

        <section class="dm-section" aria-label={dmLabels.sectionTitle}>
          <div class="dm-section-header">
            <button
              type="button"
              class="dm-section-toggle"
              aria-expanded={!state.directSectionCollapsed}
              aria-label={dmLabels.sectionTitle}
              title={
                state.directSectionCollapsed
                  ? dmLabels.expandSection
                  : dmLabels.collapseSection
              }
              onClick={() => onToggleDirectSection?.()}
            >
              <span
                class={`dm-section-chevron${!state.directSectionCollapsed ? " expanded" : ""}`}
                aria-hidden="true"
              >
                <IconChevronRight size={11} />
              </span>
              <span class="dm-section-title">{dmLabels.sectionTitle}</span>
            </button>

            <div class="dm-section-trailing">
              {state.directSectionCollapsed && totalDmUnreadBadge && (
                <span
                  class="dm-unread-badge"
                  aria-label={dmLabels.unreadDirectAria(totalDmUnread)}
                  title={dmLabels.unreadDirectAria(totalDmUnread)}
                >
                  {totalDmUnreadBadge}
                </span>
              )}
              <button
                ref={dmPlusBtnRef}
                type="button"
                class="dm-new-btn"
                aria-label={dmLabels.newDirectMessage}
                title={dmLabels.newDirectMessage}
                aria-haspopup="dialog"
                aria-expanded={dmPickerOpen}
                onClick={(e) => {
                  e.stopPropagation();
                  const rect = e.currentTarget.getBoundingClientRect();
                  const vw = typeof window !== "undefined" ? window.innerWidth : 1024;
                  const vh = typeof window !== "undefined" ? window.innerHeight : 768;
                  const left = Math.max(
                    8,
                    Math.min(vw - DIRECT_MESSAGE_UI_STYLE.pickerWidth - 8, rect.left),
                  );
                  const top = Math.max(
                    8,
                    Math.min(vh - DIRECT_MESSAGE_UI_STYLE.pickerMaxHeight - 8, rect.bottom + 6),
                  );
                  setDmPickerAnchor({ top: Math.round(top), left: Math.round(left) });
                  setDmPickerQuery("");
                  setDmPickerOpen((prev) => !prev);
                }}
              >
                <IconPlus size={14} />
              </button>
            </div>
          </div>

          {!state.directSectionCollapsed && (
            <div class="dm-list" role="listbox" aria-label={dmLabels.sectionTitle}>
              {state.directConversations.length === 0 ? (
                <div class="dm-empty-hint">{dmLabels.emptyInbox}</div>
              ) : (
                state.directConversations.map((conv) => {
                  const isActiveDm = state.activeDirectPeer === conv.peer_identity;
                  const livePeer = onlineParticipantById.get(conv.peer_identity);
                  const isOnline = Boolean(livePeer);
                  const peerName = preferredDisplayLabel({
                    displayName:
                      (!isInternalUserId(conv.peer_display_name) ? conv.peer_display_name : "") ||
                      (!isInternalUserId(livePeer?.display_name) ? livePeer?.display_name : ""),
                    userId: conv.peer_identity,
                    isGuest: !isInternalUserId(conv.peer_identity),
                  });
                  const unreadCount = Math.max(
                    0,
                    isActiveDm
                      ? 0
                      : (state.unreadCountByPeer[conv.peer_identity] ?? conv.unread_count),
                  );
                  const unreadBadge = formatUnreadBadgeCount(unreadCount);
                  const rawPreview =
                    conv.last_message_preview === "[Image]"
                      ? dmLabels.imagePreviewFallback
                      : conv.last_message_preview;
                  const previewText =
                    conv.last_message_sender_identity === selfIdentity
                      ? dmLabels.youPrefix(rawPreview)
                      : rawPreview;
                  const relTime = formatRelativeDirectTime(conv.last_message_at);
                  const rowAriaParts = [
                    peerName,
                    isOnline ? dmLabels.online : dmLabels.offline,
                    previewText,
                  ];
                  if (unreadCount > 0) {
                    rowAriaParts.push(dmLabels.unreadDirectAria(unreadCount));
                  }

                  return (
                    <button
                      key={conv.peer_identity}
                      type="button"
                      role="option"
                      aria-selected={isActiveDm}
                      aria-label={rowAriaParts.filter(Boolean).join(", ")}
                      class={`dm-row${isActiveDm ? " selected" : ""}`}
                      onClick={() => onOpenDirectMessage?.(conv.peer_identity, peerName)}
                    >
                      <span class="dm-avatar-wrap">
                        <ReaderAvatar
                          identity={conv.peer_identity}
                          displayName={peerName}
                          size={DIRECT_MESSAGE_UI_STYLE.rowAvatarSize}
                          hasAvatar={conv.peer_has_avatar}
                          avatarETag={conv.peer_avatar_etag}
                          presenceAvatarUrl={livePeer?.avatar_url}
                          getCachedUserAvatarUrl={getCachedUserAvatarUrl}
                          onLoadUserAvatarUrl={onLoadUserAvatarUrl}
                        />
                        {isOnline && <span class="dm-online-dot" aria-hidden="true" />}
                      </span>
                      <span class="dm-row-body">
                        <span class="dm-row-top">
                          <span class="dm-row-name">{peerName}</span>
                          {relTime && <span class="dm-row-time">{relTime}</span>}
                        </span>
                        <span class="dm-row-bottom">
                          <span class="dm-row-preview">{previewText}</span>
                          {unreadBadge && (
                            <span class="dm-unread-badge" aria-hidden="true">
                              {unreadBadge}
                            </span>
                          )}
                        </span>
                      </span>
                    </button>
                  );
                })
              )}
            </div>
          )}
        </section>
        </div>
        <ScrollEdgeOverlays edges={channelListEdges} />
      </div>

      {dmPickerOpen && (
        <div
          ref={dmPickerRef}
          class="dm-picker-popover"
          role="dialog"
          aria-modal="false"
          aria-label={dmLabels.newDirectMessage}
          style={{
            top: `${dmPickerAnchor?.top ?? 80}px`,
            left: `${dmPickerAnchor?.left ?? 16}px`,
            width: `${DIRECT_MESSAGE_UI_STYLE.pickerWidth}px`,
            maxHeight: `${DIRECT_MESSAGE_UI_STYLE.pickerMaxHeight}px`,
          }}
          onClick={(e) => e.stopPropagation()}
        >
          <div class="dm-picker-header">
            <h3 class="dm-picker-title">{dmLabels.newDirectMessage}</h3>
            <div class="dm-picker-search-wrap">
              <span class="dm-picker-search-icon" aria-hidden="true">
                <IconSearch size={13} />
              </span>
              <input
                ref={dmPickerSearchRef}
                type="search"
                class="dm-picker-search"
                placeholder={dmLabels.searchPeoplePlaceholder}
                aria-label={dmLabels.searchPeoplePlaceholder}
                value={dmPickerQuery}
                onInput={(e) => setDmPickerQuery((e.currentTarget as HTMLInputElement).value)}
              />
            </div>
          </div>

          <div class="dm-picker-scroll">
            {pickerUsers.length === 0 ? (
              <div class="dm-picker-empty">{dmLabels.noMatchingPeople}</div>
            ) : (
              pickerUsers.map((user) => (
                <button
                  key={user.identity}
                  type="button"
                  class="dm-picker-row"
                  onClick={() => {
                    setDmPickerOpen(false);
                    setDmPickerQuery("");
                    onOpenDirectMessage?.(user.identity, user.displayName);
                  }}
                >
                  <span class="dm-avatar-wrap">
                    <ReaderAvatar
                      identity={user.identity}
                      displayName={user.displayName}
                      size={DIRECT_MESSAGE_UI_STYLE.pickerAvatarSize}
                      hasAvatar={user.hasAvatar}
                      avatarETag={user.avatarETag}
                      presenceAvatarUrl={user.avatarUrl}
                      getCachedUserAvatarUrl={getCachedUserAvatarUrl}
                      onLoadUserAvatarUrl={onLoadUserAvatarUrl}
                    />
                    {user.isOnline && <span class="dm-online-dot" aria-hidden="true" />}
                  </span>
                  <span class="dm-picker-row-text">
                    <span class="dm-picker-name">{user.displayName}</span>
                    {(() => {
                      const handle = preferredHandle(undefined, user.identity);
                      return handle ? <span class="dm-picker-handle">@{handle}</span> : null;
                    })()}
                  </span>
                  {user.isIgnored && (
                    <span class="dm-ignored-pill">{dmLabels.ignored}</span>
                  )}
                </button>
              ))
            )}
          </div>
        </div>
      )}

      <footer class="channels-footer">
        <div class="channels-footer-account">
          {signedInAccount ? (() => {
            const footerSignedInLabel = preferredDisplayLabel({
              displayName: signedInAccount.display_name,
              username: signedInAccount.username,
              isGuest: false,
            });
            const footerSignedInHandle = preferredHandle(signedInAccount.username);
            return (
              <span
                class="account-badge-signed-in"
                title={footerSignedInHandle ? `@${footerSignedInHandle}` : footerSignedInLabel}
              >
                <IconShieldCheck size={12} />
                <span class="account-footer-name">{footerSignedInLabel}</span>
              </span>
            );
          })() : (() => {
            const footerGuestLabel = preferredDisplayLabel({
              displayName: state.displayName,
              userId: selfIdentity,
              isGuest: true,
            });
            return (
              <span class="account-badge-guest" title={footerGuestLabel}>
                <IconUser size={12} />
                <span class="account-footer-name">{footerGuestLabel}</span>
              </span>
            );
          })()}
          <div class="channels-footer-actions">
            {!signedInAccount && onOpenAccountAuth && (
              <button
                type="button"
                class="btn-signin-mini"
                onClick={onOpenAccountAuth}
                aria-label="Sign In"
              >
                Sign In
              </button>
            )}
            {onDisconnectServer && (
              <button
                type="button"
                class="btn-leave-server-mini"
                onClick={onDisconnectServer}
                aria-label="Leave Server"
                title="Disconnect from Server"
              >
                <IconLogOut size={12} />
              </button>
            )}
          </div>
        </div>
        <div class="channels-footer-meta">
          <span>
            {state.participants.length} online · SSE: {state.eventStreamState}
          </span>
          {state.e2eeEnabled && <span class="tone-good">E2EE On</span>}
        </div>
      </footer>

      {contextMenu?.kind === "channel" && (() => {
        const ch = state.channels.find((c) => c.id === contextMenu.channelId);
        if (!ch) return null;
        const presentationKind = classifyChannelPresentationKind(
          ch as ChannelPresentationInput,
          contextMenu.hasSubChannels,
        );
        const presentation = getChannelRowPresentation(presentationKind);
        const isCurrentChannel = state.joinedChannelId === ch.id;
        const activeCount = getActiveLiveStreams(state.liveStreamsByChannel[ch.id]).length;
        const canGoLive = isCurrentChannel && ch.allow_screen_share !== false && Boolean(onOpenGoLive);
        const showWatchLive = activeCount > 0 && Boolean(onWatchLive);
        const canEditNodes = state.canModerateParticipants && Boolean(onOpenChannelNodes);
        const hasPrimaryActions = presentation.showsJoinAction || canGoLive || showWatchLive;
        if (!hasPrimaryActions && !onCopyChannelInvite && !canEditNodes) return null;
        return (
          <div
            class="channel-context-menu"
            role="menu"
            aria-label={`Actions for ${ch.name}`}
            style={{ top: `${contextMenu.y}px`, left: `${contextMenu.x}px` }}
            onClick={(e) => e.stopPropagation()}
          >
            {presentation.showsJoinAction && (
              <button
                type="button"
                role="menuitem"
                class="toolbar-more-item"
                onClick={() => {
                  setContextMenu(null);
                  onJoinChannel(ch.id);
                }}
              >
                <IconPhone size={13} />
                <span>{isCurrentChannel ? "Rejoin Channel" : "Join Channel"}</span>
              </button>
            )}
            {canGoLive && (
              <button
                type="button"
                role="menuitem"
                class="toolbar-more-item"
                onClick={() => {
                  setContextMenu(null);
                  onOpenGoLive?.(ch.id);
                }}
              >
                <IconBroadcast size={13} />
                <span>Go Live…</span>
              </button>
            )}
            {showWatchLive && (
              <button
                type="button"
                role="menuitem"
                class="toolbar-more-item"
                onClick={() => {
                  setContextMenu(null);
                  onWatchLive?.(ch.id);
                }}
              >
                <IconPlay size={12} />
                <span>Watch Live{activeCount > 1 ? ` (${activeCount})` : ""}</span>
              </button>
            )}
            {canEditNodes && (
              <>
                <div class="toolbar-more-divider" role="separator" />
                <button
                  type="button"
                  role="menuitem"
                  class="toolbar-more-item"
                  onClick={() => {
                    setContextMenu(null);
                    onOpenChannelNodes?.(ch.id);
                  }}
                >
                  <IconSliders size={13} />
                  <span>Media Nodes…</span>
                </button>
              </>
            )}
            {onCopyChannelInvite && (
              <>
                {hasPrimaryActions && <div class="toolbar-more-divider" role="separator" />}
                <button
                  type="button"
                  role="menuitem"
                  class="toolbar-more-item"
                  onClick={() => {
                    setContextMenu(null);
                    onCopyChannelInvite(ch.id);
                  }}
                >
                  <IconLink size={13} />
                  <span>Copy Channel Invite Link</span>
                </button>
              </>
            )}
          </div>
        );
      })()}

      {contextMenu?.kind === "participant" && (() => {
        const target = contextMenu.participant;
        const isSelf = target.identity === selfIdentity;
        const displayName = target.display_name || target.identity;
        const canMoveAny = canMoveParticipant({
          participantIdentity: target.identity,
          selfIdentity,
          sourceChannelId: target.channel_id,
          channels: state.channels,
          canModerateParticipants: state.canModerateParticipants,
        });
        return (
          <div
            class="channel-context-menu"
            role="menu"
            aria-label={`Actions for ${displayName}`}
            style={{ top: `${contextMenu.y}px`, left: `${contextMenu.x}px` }}
            onClick={(e) => e.stopPropagation()}
          >
            {!isSelf && onOpenDirectMessage && (
              <button
                type="button"
                role="menuitem"
                class="toolbar-more-item"
                onClick={() => {
                  setContextMenu(null);
                  onOpenDirectMessage(target.identity, displayName);
                }}
              >
                <IconMessage size={13} />
                <span>{mentionLabels.directMessageAction}</span>
              </button>
            )}
            {canMoveAny && onRequestMoveParticipant && (
              <button
                type="button"
                role="menuitem"
                class="toolbar-more-item"
                aria-label={`Move ${displayName} to channel`}
                onClick={() => {
                  setContextMenu(null);
                  onRequestMoveParticipant(target);
                }}
              >
                <IconPhone size={13} />
                <span>Move to Channel…</span>
              </button>
            )}
            {!isSelf && (
              <button
                type="button"
                role="menuitem"
                class="toolbar-more-item"
                onClick={() => {
                  setContextMenu(null);
                  onOpenParticipantAudio(target);
                }}
              >
                <IconSliders size={13} />
                <span>Audio Settings…</span>
              </button>
            )}
            {!isSelf && onToggleIgnoreUser && (
              <>
                <div class="toolbar-more-divider" role="separator" />
                <button
                  type="button"
                  role="menuitem"
                  class="toolbar-more-item"
                  onClick={() => {
                    setContextMenu(null);
                    onToggleIgnoreUser(target.identity, !ignoredSet.has(target.identity));
                  }}
                >
                  <IconBan size={13} />
                  <span>
                    {ignoredSet.has(target.identity)
                      ? dmLabels.unignoreUser
                      : dmLabels.ignoreUser}
                  </span>
                </button>
              </>
            )}
          </div>
        );
      })()}
    </section>
  );
}
