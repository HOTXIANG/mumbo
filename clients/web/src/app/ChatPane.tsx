import { useEffect, useRef, useState } from "preact/hooks";
import {
  CHAT_AUTO_SCROLL_THRESHOLD_PX,
  groupChatMessages,
  tokenizeSafeMessageLinks,
} from "./state.ts";
import type { WebAppViewState } from "./state.ts";
import { IconHash, IconSend } from "./Icons.tsx";

interface ChatPaneProps {
  state: WebAppViewState;
  onJoinChannel: (channelId: string) => void;
  onSendMessage: (body: string, retryId?: string) => void;
}

export function ChatPane({ state, onJoinChannel, onSendMessage }: ChatPaneProps) {
  const [draft, setDraft] = useState("");
  const scrollRef = useRef<HTMLDivElement | null>(null);
  const pinnedRef = useRef(true);

  const activeChannel = state.channels.find((c) => c.id === state.selectedChannelId) ?? null;
  const activeChannelId = activeChannel?.id ?? state.joinedChannelId;
  const isInVoiceChannel =
    state.connectionState.status === "connected" &&
    activeChannelId !== null &&
    state.joinedChannelId === activeChannelId;

  const entries = activeChannelId ? (state.messagesByChannel[activeChannelId] ?? []) : [];
  const groups = groupChatMessages(entries, state.identity);

  useEffect(() => {
    const el = scrollRef.current;
    if (!el || !pinnedRef.current) return;
    el.scrollTop = el.scrollHeight;
  }, [entries.length, activeChannelId]);

  const handleScroll = () => {
    const el = scrollRef.current;
    if (!el) return;
    const distance = el.scrollHeight - el.scrollTop - el.clientHeight;
    pinnedRef.current = distance <= CHAT_AUTO_SCROLL_THRESHOLD_PX;
  };

  const submitDraft = () => {
    const text = draft.trim();
    if (!text || !isInVoiceChannel) return;
    onSendMessage(text);
    setDraft("");
    pinnedRef.current = true;
  };

  return (
    <section class="chat-pane" aria-label="Room chat">
      <header class="chat-header">
        <div class="chat-header-title">
          <strong>
            {activeChannel ? (
              <>
                <IconHash size={13} /> {activeChannel.name}
              </>
            ) : (
              "Select a channel"
            )}
          </strong>
          <span>
            {activeChannel?.description ||
              (isInVoiceChannel
                ? `Connected to ${state.joinedRoomName ?? activeChannel?.room_name ?? ""}`
                : "Join this channel to talk and exchange room messages.")}
          </span>
        </div>

        {activeChannel && !isInVoiceChannel && (
          <button
            type="button"
            class="btn-primary"
            onClick={() => onJoinChannel(activeChannel.id)}
          >
            Join Voice
          </button>
        )}
      </header>

      <div class="chat-scroll" ref={scrollRef} onScroll={handleScroll}>
        {groups.length === 0 ? (
          <div class="chat-empty">
            <strong>No messages yet</strong>
            <span>
              {isInVoiceChannel
                ? "Messages are sent via LiveKit text streams (mumbo.text.chat)."
                : "Join the channel to start chatting in real time."}
            </span>
          </div>
        ) : (
          groups.map((group) => {
            if (group.kind === "system") {
              const item = group.items[0];
              return (
                <div key={group.key} class="chat-system-pill">
                  {item.entry.body}
                </div>
              );
            }

            return (
              <div
                key={group.key}
                class={`chat-group ${group.isSelf ? "self" : "peer"}`}
              >
                <div class="chat-sender">
                  <span>{group.senderName}</span>
                </div>
                {group.items.map(({ entry, showTimestamp, timeLabel }) => (
                  <div key={entry.id}>
                    <div
                      class={`chat-bubble${entry.status === "failed" ? " failed" : ""}`}
                    >
                      {tokenizeSafeMessageLinks(entry.body).map((seg, idx) =>
                        seg.type === "link" ? (
                          <a
                            key={idx}
                            href={seg.value}
                            target="_blank"
                            rel="noopener noreferrer"
                          >
                            {seg.value}
                          </a>
                        ) : (
                          <span key={idx}>{seg.value}</span>
                        ),
                      )}
                    </div>
                    {(showTimestamp || entry.status !== "sent") && (
                      <div class="chat-meta">
                        {entry.status === "pending" && <span>Sending...</span>}
                        {entry.status === "failed" && (
                          <>
                            <span class="tone-bad">
                              {entry.errorMessage || "Not sent"}
                            </span>
                            <button
                              type="button"
                              class="chat-retry-btn"
                              onClick={() => onSendMessage(entry.body, entry.id)}
                            >
                              Retry
                            </button>
                          </>
                        )}
                        {showTimestamp && <span>{timeLabel}</span>}
                      </div>
                    )}
                  </div>
                ))}
              </div>
            );
          })
        )}
      </div>

      <div class="chat-composer">
        <textarea
          class="chat-input"
          rows={1}
          value={draft}
          disabled={!isInVoiceChannel}
          placeholder={
            isInVoiceChannel
              ? `Message #${activeChannel?.name ?? "channel"}...`
              : "Join channel to send messages..."
          }
          onInput={(e) => setDraft((e.currentTarget as HTMLTextAreaElement).value)}
          onKeyDown={(e) => {
            if (e.key === "Enter" && !e.shiftKey && !e.metaKey && !e.ctrlKey) {
              e.preventDefault();
              submitDraft();
            }
          }}
        />
        <button
          type="button"
          class="send-btn"
          disabled={!isInVoiceChannel || draft.trim().length === 0}
          onClick={submitDraft}
          aria-label="Send message"
        >
          <IconSend />
        </button>
      </div>
    </section>
  );
}
