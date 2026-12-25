import { useEffect, useRef, useState } from "preact/hooks";
import type { ChannelNode, PresenceParticipant } from "../index.ts";
import {
  INITIAL_SIDEBAR_SEARCH_STATE,
  SIDEBAR_SEARCH_REVEAL_THRESHOLD_PX,
  buildFilteredChannelTree,
  buildParticipantMapByChannel,
  canMoveParticipant,
  formatAudioProfileBadge,
  getActiveLiveStreams,
  isChannelFull,
  reduceSidebarSearchState,
  resolveParticipantDragMove,
  sanitizeAvatarUrl,
} from "./state.ts";
import type { SidebarSearchState, WebAppViewState } from "./state.ts";
import {
  formatUnreadBadgeCount,
  isBlankAreaDomTarget,
  shouldBlurOnBlankAreaClick,
} from "./imessage.ts";
import {
  IconBroadcast,
  IconChevronDown,
  IconChevronRight,
  IconHash,
  IconLink,
  IconLock,
  IconMicOff,
  IconPhone,
  IconPlay,
  IconSearch,
  IconSliders,
  IconSpeakerOff,
  IconUser,
} from "./Icons.tsx";

const DRAG_PARTICIPANT_MIME = "application/x-mumbo-participant";

interface DraggedParticipant {
  sourceChannelId: string;
  identity: string;
  isSelf: boolean;
}

interface ChannelTreePaneProps {
  state: WebAppViewState;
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
}

export function ChannelTreePane({
  state,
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
}: ChannelTreePaneProps) {
  const [contextMenu, setContextMenu] = useState<
    | { kind: "channel"; channelId: string; x: number; y: number }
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

  const clearDragState = () => {
    draggingRef.current = null;
    setDraggingParticipant(null);
    setDropHover(null);
  };

  const handleWheelReveal = (e: WheelEvent) => {
    const listEl = channelListRef.current;
    if (!listEl || listEl.scrollTop > 0) {
      wheelPullAccumRef.current = 0;
      return;
    }
    if (e.deltaY < 0) {
      wheelPullAccumRef.current += Math.abs(e.deltaY);
      if (wheelPullResetTimerRef.current !== null) {
        clearTimeout(wheelPullResetTimerRef.current);
      }
      wheelPullResetTimerRef.current = setTimeout(() => {
        wheelPullAccumRef.current = 0;
        wheelPullResetTimerRef.current = null;
      }, 450);
      if (wheelPullAccumRef.current >= SIDEBAR_SEARCH_REVEAL_THRESHOLD_PX) {
        const offset = wheelPullAccumRef.current;
        wheelPullAccumRef.current = 0;
        setSearchState((prev) => reduceSidebarSearchState(prev, { type: "pull", offsetPx: offset }));
      }
    } else if (e.deltaY > 0) {
      wheelPullAccumRef.current = 0;
    }
  };

  const handleTouchStart = (e: TouchEvent) => {
    const listEl = channelListRef.current;
    if (!listEl || listEl.scrollTop > 0 || e.touches.length !== 1) {
      touchStartYRef.current = null;
      return;
    }
    touchStartYRef.current = e.touches[0].clientY;
  };

  const handleTouchMove = (e: TouchEvent) => {
    if (touchStartYRef.current === null || e.touches.length !== 1) return;
    const listEl = channelListRef.current;
    if (!listEl || listEl.scrollTop > 0) {
      touchStartYRef.current = null;
      return;
    }
    const deltaY = e.touches[0].clientY - touchStartYRef.current;
    if (deltaY >= SIDEBAR_SEARCH_REVEAL_THRESHOLD_PX) {
      touchStartYRef.current = null;
      setSearchState((prev) => reduceSidebarSearchState(prev, { type: "pull", offsetPx: deltaY }));
    }
  };

  const handleTouchEnd = () => {
    touchStartYRef.current = null;
  };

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

  const participantMap = buildParticipantMapByChannel(state.participants);
  const tree = buildFilteredChannelTree(
    state.channels,
    state.participants,
    state.channelQuery,
  );
  const collapsed = new Set(state.collapsedChannelIds);
  const speaking = new Set(state.activeSpeakerIds);
  const hasQuery = state.channelQuery.trim().length > 0;
  const isSwitchActive =
    state.channelSwitch.phase === "requesting_token" ||
    state.channelSwitch.phase === "connecting_media" ||
    state.channelSwitch.phase === "finalizing";
  const switchingTargetId = isSwitchActive ? state.channelSwitch.targetChannelId : null;

  const renderNode = (node: ChannelNode, depth: number) => {
    const ch = node.channel;
    const members = participantMap[ch.id] ?? [];
    const hasChildren = node.children.length > 0 || members.length > 0;
    const isExpanded = hasQuery || !collapsed.has(ch.id);
    const isSelected = state.selectedChannelId === ch.id;
    const isCurrent = state.joinedChannelId === ch.id;
    const isSwitching = switchingTargetId === ch.id;
    const full = isChannelFull(ch, members.length);
    const profileBadge = formatAudioProfileBadge(ch.audio_profile);
    const activeStreams = getActiveLiveStreams(state.liveStreamsByChannel[ch.id]);
    const liveCount = activeStreams.length;
    const unreadCount = state.unreadCountByChannel[ch.id] ?? 0;
    const unreadBadge = formatUnreadBadgeCount(unreadCount);
    const countLabel = ch.max_users > 0 ? `${members.length}/${ch.max_users}` : `${members.length}`;
    const isDropTarget = dropHover?.channelId === ch.id && dropHover.allowed;
    const isDropDenied = dropHover?.channelId === ch.id && !dropHover.allowed;

    return (
      <div key={ch.id} class="channel-branch">
        <div
          class={`channel-row${isCurrent ? " current" : isSelected ? " selected" : ""}${isSwitching ? " switching" : ""}${isDropTarget ? " drop-target" : isDropDenied ? " drop-denied" : ""}`}
          style={{ paddingLeft: `calc(var(--row-pad-h) + ${depth} * var(--indent-unit))` }}
          onClick={() => onSelectChannel(ch.id)}
          onDblClick={() => onJoinChannel(ch.id)}
          onContextMenu={(e) => {
            e.preventDefault();
            e.stopPropagation();
            setContextMenu({ kind: "channel", channelId: ch.id, x: e.clientX, y: e.clientY });
          }}
          onDragOver={(e) => {
            const drag = draggingRef.current ?? draggingParticipant;
            if (!drag) return;
            const resolution = resolveParticipantDragMove({
              sourceChannelId: drag.sourceChannelId,
              targetChannelId: ch.id,
              identity: drag.identity,
              selfIdentity: state.identity,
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
            if (related instanceof Node && e.currentTarget.contains(related)) return;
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
              selfIdentity: state.identity,
              channels: state.channels,
              canModerateParticipants: state.canModerateParticipants,
            });
            if (!resolution.allowed) return;
            onMoveParticipant?.(drag.sourceChannelId, ch.id, drag.identity);
          }}
          role="treeitem"
          aria-expanded={hasChildren ? isExpanded : undefined}
          aria-selected={isSelected}
          tabIndex={0}
          onKeyDown={(e) => {
            if (e.key === "Enter") {
              onJoinChannel(ch.id);
            } else if (e.key === " ") {
              e.preventDefault();
              onSelectChannel(ch.id);
            } else if (e.key === "ArrowLeft" && hasChildren && isExpanded) {
              e.preventDefault();
              onToggleCollapse(ch.id);
            } else if (e.key === "ArrowRight" && hasChildren && !isExpanded) {
              e.preventDefault();
              onToggleCollapse(ch.id);
            }
          }}
        >
          <button
            type="button"
            class={`chevron-btn${hasChildren ? "" : " hidden"}`}
            aria-label={isExpanded ? `Collapse ${ch.name}` : `Expand ${ch.name}`}
            onClick={(e) => {
              e.stopPropagation();
              onToggleCollapse(ch.id);
            }}
          >
            {isExpanded ? <IconChevronDown /> : <IconChevronRight />}
          </button>

          <IconHash size={12} />
          <span class="channel-name" title={ch.description || ch.name}>
            {ch.name}
          </span>

          {isSwitching && (
            <span class="channel-row-spinner" aria-hidden="true" />
          )}

          {ch.e2ee_enabled && (
            <span class="channel-badge e2ee" title={`E2EE: ${ch.e2ee_mode ?? "enabled"}`}>
              <IconLock />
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

          {unreadBadge && (
            <span
              class="channel-unread-badge"
              aria-label={`${unreadCount} unread messages`}
              title={`${unreadCount} unread messages`}
            >
              {unreadBadge}
            </span>
          )}

          <span class={`channel-count${full ? " full" : ""}`}>{countLabel}</span>

          {isSelected && !isCurrent && !isSwitching && (
            <button
              type="button"
              class="channel-join-btn"
              disabled={full && !isCurrent}
              onClick={(e) => {
                e.stopPropagation();
                onJoinChannel(ch.id);
              }}
            >
              Join
            </button>
          )}
        </div>

        {isExpanded && members.length > 0 && (
          <div class="channel-members">
            {members.map((member) => {
              const isSelf = member.identity === state.identity;
              const isTalking = isSelf
                ? state.isLocalSpeaking
                : speaking.has(member.identity);
              const localMix = state.participantAudio[member.identity];
              const gainPct = Math.round((localMix?.gain ?? 1) * 100);
              const showGain = !isSelf && gainPct !== 100;
              const isLocalMuted = !isSelf && localMix?.muted === true;
              const canDragMove = canMoveParticipant({
                participantIdentity: member.identity,
                selfIdentity: state.identity,
                sourceChannelId: ch.id,
                channels: state.channels,
                canModerateParticipants: state.canModerateParticipants,
              });
              const safeAvatarUrl = sanitizeAvatarUrl(member.avatar_url);
              const avatarKey = safeAvatarUrl ? `${member.identity}:${safeAvatarUrl}` : "";
              const hasRenderableAvatar = Boolean(safeAvatarUrl && !failedAvatars[avatarKey]);
              const isDraggingThis =
                draggingParticipant?.identity === member.identity &&
                draggingParticipant?.sourceChannelId === ch.id;

              return (
                <div
                  key={`${ch.id}:${member.identity}`}
                  class={`participant-row${isDraggingThis ? " dragging" : ""}`}
                  style={{
                    marginLeft: `calc(${depth + 1} * var(--indent-unit) + 6px)`,
                  }}
                  draggable={canDragMove}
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
                  role="treeitem"
                  aria-label={`${member.display_name || member.identity}${isTalking ? ", speaking" : ""}${member.is_muted ? ", muted" : ""}${canDragMove ? ", draggable to move channel" : ""}`}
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
                        onError={() => {
                          setFailedAvatars((prev) => ({ ...prev, [avatarKey]: true }));
                        }}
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
                    {member.display_name || member.identity}
                    {isSelf ? " (you)" : ""}
                  </span>
                  <span class="participant-flags">
                    {showGain && <span class="gain-pill">{gainPct}%</span>}
                    {isLocalMuted && (
                      <span class="tone-bad" title="Locally muted">
                        <IconSpeakerOff size={11} />
                      </span>
                    )}
                    {member.is_muted && (
                      <span class="tone-orange" title="Muted">
                        <IconMicOff size={11} />
                      </span>
                    )}
                    {!isSelf && <IconSliders size={11} />}
                  </span>
                </div>
              );
            })}
          </div>
        )}

        {isExpanded && node.children.map((child) => renderNode(child, depth + 1))}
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

      <div
        ref={channelListRef}
        class="channel-list"
        role="tree"
        aria-label="Channel tree"
        onWheel={handleWheelReveal}
        onTouchStart={handleTouchStart}
        onTouchMove={handleTouchMove}
        onTouchEnd={handleTouchEnd}
        onTouchCancel={handleTouchEnd}
      >
        {tree.length === 0 ? (
          <div class="chat-empty">
            <p>{hasQuery ? "No matching channels." : "No channels available."}</p>
          </div>
        ) : (
          tree.map((node) => renderNode(node, 0))
        )}
      </div>

      <footer class="channels-footer">
        <span>
          {state.participants.length} online · SSE: {state.eventStreamState}
        </span>
        {state.e2eeEnabled && <span class="tone-good">E2EE On</span>}
      </footer>

      {contextMenu?.kind === "channel" && (() => {
        const ch = state.channels.find((c) => c.id === contextMenu.channelId);
        if (!ch) return null;
        const isCurrentChannel = state.joinedChannelId === ch.id;
        const activeCount = getActiveLiveStreams(state.liveStreamsByChannel[ch.id]).length;
        const canGoLive = isCurrentChannel && ch.allow_screen_share !== false && Boolean(onOpenGoLive);
        return (
          <div
            class="channel-context-menu"
            role="menu"
            aria-label={`Actions for ${ch.name}`}
            style={{ top: `${contextMenu.y}px`, left: `${contextMenu.x}px` }}
            onClick={(e) => e.stopPropagation()}
          >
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
            {activeCount > 0 && onWatchLive && (
              <button
                type="button"
                role="menuitem"
                class="toolbar-more-item"
                onClick={() => {
                  setContextMenu(null);
                  onWatchLive(ch.id);
                }}
              >
                <IconPlay size={12} />
                <span>Watch Live{activeCount > 1 ? ` (${activeCount})` : ""}</span>
              </button>
            )}
            {onCopyChannelInvite && (
              <>
                <div class="toolbar-more-divider" role="separator" />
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
        const isSelf = target.identity === state.identity;
        const displayName = target.display_name || target.identity;
        const canMoveAny = canMoveParticipant({
          participantIdentity: target.identity,
          selfIdentity: state.identity,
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
          </div>
        );
      })()}
    </section>
  );
}
