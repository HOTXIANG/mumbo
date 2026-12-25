import type { ChannelNode, PresenceParticipant } from "../index.ts";
import {
  buildFilteredChannelTree,
  buildParticipantMapByChannel,
  formatAudioProfileBadge,
  getInitials,
  isChannelFull,
} from "./state.ts";
import type { WebAppViewState } from "./state.ts";
import {
  IconChevronDown,
  IconChevronRight,
  IconHash,
  IconLock,
  IconMicOff,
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
}

export function ChannelTreePane({
  state,
  onQueryChange,
  onToggleCollapse,
  onSelectChannel,
  onJoinChannel,
  onOpenParticipantAudio,
}: ChannelTreePaneProps) {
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
    const countLabel = ch.max_users > 0 ? `${members.length}/${ch.max_users}` : `${members.length}`;

    return (
      <div key={ch.id} class="channel-branch">
        <div
          class={`channel-row${isCurrent ? " current" : isSelected ? " selected" : ""}${isSwitching ? " switching" : ""}`}
          style={{ paddingLeft: `calc(var(--row-pad-h) + ${depth} * var(--indent-unit))` }}
          onClick={() => onSelectChannel(ch.id)}
          onDblClick={() => onJoinChannel(ch.id)}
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
          {profileBadge && <span class="channel-badge">{profileBadge}</span>}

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
    <section class="channels-pane" aria-label="Channels">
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
    </section>
  );
}
