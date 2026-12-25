import { useEffect, useRef, useState } from "preact/hooks";
import type { ChannelNode, PresenceParticipant } from "../index.ts";
import {
  buildFilteredChannelTree,
  buildParticipantMapByChannel,
  formatAudioProfileBadge,
  getActiveLiveStreams,
  getInitials,
  isChannelFull,
} from "./state.ts";
import type { WebAppViewState } from "./state.ts";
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
} from "./Icons.tsx";

interface ChannelTreePaneProps {
  state: WebAppViewState;
  onQueryChange: (query: string) => void;
  onToggleCollapse: (channelId: string) => void;
  onSelectChannel: (channelId: string) => void;
  onJoinChannel: (channelId: string) => void;
  onOpenParticipantAudio: (participant: PresenceParticipant) => void;
  onOpenGoLive?: (channelId: string) => void;
  onWatchLive?: (channelId: string) => void;
  onCopyChannelInvite?: (channelId: string) => void;
}

export function ChannelTreePane({
  state,
  onQueryChange,
  onToggleCollapse,
  onSelectChannel,
  onJoinChannel,
  onOpenParticipantAudio,
  onOpenGoLive,
  onWatchLive,
  onCopyChannelInvite,
}: ChannelTreePaneProps) {
  const [contextMenu, setContextMenu] = useState<{
    channelId: string;
    x: number;
    y: number;
  } | null>(null);
  const pointerDownPosRef = useRef<{ x: number; y: number; blank: boolean } | null>(null);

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

    return (
      <div key={ch.id} class="channel-branch">
        <div
          class={`channel-row${isCurrent ? " current" : isSelected ? " selected" : ""}${isSwitching ? " switching" : ""}`}
          style={{ paddingLeft: `calc(var(--row-pad-h) + ${depth} * var(--indent-unit))` }}
          onClick={() => onSelectChannel(ch.id)}
          onDblClick={() => onJoinChannel(ch.id)}
          onContextMenu={(e) => {
            e.preventDefault();
            e.stopPropagation();
            setContextMenu({ channelId: ch.id, x: e.clientX, y: e.clientY });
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

              return (
                <div
                  key={`${ch.id}:${member.identity}`}
                  class={`participant-row${isTalking ? " talking" : ""}`}
                  style={{
                    marginLeft: `calc(${depth + 1} * var(--indent-unit) + 6px)`,
                  }}
                  onClick={() => {
                    if (!isSelf) onOpenParticipantAudio(member);
                  }}
                  role="treeitem"
                  aria-label={`${member.display_name || member.identity}${isTalking ? ", speaking" : ""}${member.is_muted ? ", muted" : ""}`}
                >
                  <span class={`participant-avatar${isTalking ? " talking" : ""}`}>
                    {getInitials(member.display_name || member.identity)}
                  </span>
                  <span class="participant-name">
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
          const active = typeof document !== "undefined" ? document.activeElement : null;
          if (active instanceof HTMLElement && (active.tagName === "INPUT" || active.tagName === "TEXTAREA")) {
            active.blur();
          }
        }
      }}
    >
      <div class="pane-search-wrap">
        <span class="pane-search-icon">
          <IconSearch />
        </span>
        <input
          type="search"
          class="pane-search"
          placeholder="Filter channels or users..."
          value={state.channelQuery}
          onInput={(e) => onQueryChange((e.currentTarget as HTMLInputElement).value)}
          aria-label="Filter channels or users"
        />
      </div>

      <div class="channel-list" role="tree" aria-label="Channel tree">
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

      {contextMenu && (() => {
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
    </section>
  );
}
