import { useCallback, useEffect, useRef, useState } from "preact/hooks";
import {
  ATTACHMENT_UPLOAD_LIMITS,
  isAllowedAttachmentMimeType,
  sanitizeUploadFilename,
} from "../attachments.ts";
import type { AttachmentVariant } from "../attachments.ts";
import {
  CHAT_AUTO_SCROLL_THRESHOLD_PX,
  canSendComposerDraft,
  collectChannelGalleryAttachmentIds,
  getActiveLiveStreams,
  getInitials,
  groupChatMessages,
  hasInFlightPendingAttachments,
  tokenizeSafeMessageLinks,
} from "./state.ts";
import type { ToastTone, WebAppViewState } from "./state.ts";
import {
  clampTimestampSwipeOffset,
  classifyClipboardPaste,
  getBubbleCornerRadii,
  isBlankAreaDomTarget,
  shouldBlurOnBlankAreaClick,
  shouldTrackTimestampSwipe,
} from "./imessage.ts";
import type { RectLike } from "./imessage.ts";
import { ImageGalleryModal } from "./ImageGalleryModal.tsx";
import { PhotoStackView } from "./PhotoStackView.tsx";
import type { PhotoOpenPayload } from "./PhotoStackView.tsx";
import {
  IconAlert,
  IconArrowDown,
  IconBroadcast,
  IconClose,
  IconHash,
  IconImagePlus,
  IconPlay,
  IconRefresh,
  IconSend,
} from "./Icons.tsx";

interface ChatPaneProps {
  state: WebAppViewState;
  typingNames?: readonly string[];
  onJoinChannel: (channelId: string) => void;
  onOpenGoLive?: () => void;
  onWatchStream?: (streamId: string) => void;
  onSendMessage: (body: string, retryId?: string) => void;
  onUploadImage?: (channelId: string, file: Blob, filename?: string) => void;
  onRetryAttachment?: (channelId: string, localId: string) => void;
  onRemoveAttachment?: (channelId: string, localId: string) => void;
  onLoadAttachmentUrl?: (
    attachmentId: string,
    variant: AttachmentVariant,
    options?: { forceRevalidate?: boolean },
  ) => Promise<string | null>;
  onDownloadAttachment?: (
    attachmentId: string,
  ) => Promise<{ blob: Blob; filename: string; mimeType: string } | null>;
  onNotify?: (tone: ToastTone, title: string, detail?: string) => void;
}

interface GalleryState {
  attachmentIds: string[];
  initialIndex: number;
  originRect: RectLike | null;
}

/**
 * Curved 7×11 Bézier tail matching docs/ui-reference/imessage-chat/README.md §2.
 * Drawn as right-edge outgoing tail; incoming flips horizontally via CSS scaleX(-1).
 */
function BubbleTail({ isSelf }: { isSelf: boolean }) {
  return (
    <svg
      class={`chat-bubble-tail${isSelf ? " self" : " peer"}`}
      width="9"
      height="12"
      viewBox="0 0 9 12"
      aria-hidden="true"
    >
      <path
        class="chat-bubble-tail-fill"
        d="M0 0 H2 V0.5 C2 5.9 5.36 9.46 9 11 C5.36 11.85 2.28 10.65 0.4 8.9 L0 11.5 Z"
      />
      <path
        class="chat-bubble-tail-stroke"
        d="M2 0.5 C2 5.9 5.36 9.46 9 11 C5.36 11.85 2.28 10.65 0.4 8.9"
        fill="none"
      />
    </svg>
  );
}

function TypingIndicatorBubble({ names }: { names: readonly string[] }) {
  const label =
    names.length === 1
      ? `${names[0]} is typing`
      : names.length > 1
        ? `${names.join(", ")} are typing`
        : "Typing";

  return (
    <div class="chat-group peer chat-typing-group" role="status" aria-live="polite" aria-label={label}>
      <div class="chat-item peer has-tail">
        <div class="chat-typing-bubble">
          <span class="chat-typing-dots" aria-hidden="true">
            <span class="chat-typing-dot" style={{ animationDelay: "0s" }} />
            <span class="chat-typing-dot" style={{ animationDelay: "0.16s" }} />
            <span class="chat-typing-dot" style={{ animationDelay: "0.32s" }} />
          </span>
          <span class="chat-typing-reduced-label">Typing…</span>
          <BubbleTail isSelf={false} />
        </div>
      </div>
    </div>
  );
}

const FILE_ACCEPT = ATTACHMENT_UPLOAD_LIMITS.allowedMimeTypes.join(",");

function formatPasteHint(): string {
  const isMac =
    typeof navigator !== "undefined" &&
    /mac|iphone|ipad|ipod/i.test(navigator.platform || navigator.userAgent || "");
  return isMac ? "Cmd+V" : "Ctrl+V";
}

export function ChatPane({
  state,
  typingNames,
  onJoinChannel,
  onOpenGoLive,
  onWatchStream,
  onSendMessage,
  onUploadImage,
  onRetryAttachment,
  onRemoveAttachment,
  onLoadAttachmentUrl,
  onDownloadAttachment,
  onNotify,
}: ChatPaneProps) {
  const [draft, setDraft] = useState("");
  const [isDragOver, setIsDragOver] = useState(false);
  const [intakeError, setIntakeError] = useState<string | null>(null);
  const [galleryState, setGalleryState] = useState<GalleryState | null>(null);
  const [isLockedToBottom, setIsLockedToBottom] = useState(true);
  const [unseenCount, setUnseenCount] = useState(0);
  const [swipeOffsetX, setSwipeOffsetX] = useState(0);

  const scrollRef = useRef<HTMLDivElement | null>(null);
  const fileInputRef = useRef<HTMLInputElement | null>(null);
  const pinnedRef = useRef(true);
  const prevEntriesLenRef = useRef(0);
  const prevChannelIdRef = useRef<string | null>(null);
  const dragDepthRef = useRef(0);
  const stackDraggingRef = useRef(false);
  const swipeStartRef = useRef<{ x: number; y: number; active: boolean } | null>(null);
  const blankDownRef = useRef<{ x: number; y: number; blank: boolean } | null>(null);
  const lastGalleryTriggerRef = useRef<HTMLElement | null>(null);

  const activeChannel = state.channels.find((c) => c.id === state.selectedChannelId) ?? null;
  const activeChannelId = activeChannel?.id ?? state.joinedChannelId;
  const isInVoiceChannel =
    state.connectionState.status === "connected" &&
    activeChannelId !== null &&
    state.joinedChannelId === activeChannelId;

  const entries = activeChannelId ? (state.messagesByChannel[activeChannelId] ?? []) : [];
  const groups = groupChatMessages(entries, state.identity);
  const pendingAttachments = activeChannelId
    ? (state.pendingAttachmentsByChannel[activeChannelId] ?? [])
    : [];
  const inFlightUploads = hasInFlightPendingAttachments(pendingAttachments);
  const canSend = isInVoiceChannel && canSendComposerDraft(draft, pendingAttachments);
  const channelGalleryIds = collectChannelGalleryAttachmentIds(entries);

  const activeTypingNames = (
    typingNames ??
    (activeChannelId ? (state.typingParticipantsByChannel?.[activeChannelId] ?? []) : [])
  ).filter((name) => name.trim().length > 0 && name !== state.identity);

  useEffect(() => {
    const el = scrollRef.current;
    const channelChanged = prevChannelIdRef.current !== activeChannelId;
    prevChannelIdRef.current = activeChannelId;

    if (channelChanged) {
      prevEntriesLenRef.current = entries.length;
      pinnedRef.current = true;
      setIsLockedToBottom(true);
      setUnseenCount(0);
      setSwipeOffsetX(0);
      if (el) el.scrollTop = el.scrollHeight;
      return;
    }

    const added = Math.max(0, entries.length - prevEntriesLenRef.current);
    prevEntriesLenRef.current = entries.length;

    if (pinnedRef.current) {
      if (el) el.scrollTop = el.scrollHeight;
      if (unseenCount !== 0) setUnseenCount(0);
    } else if (added > 0) {
      setUnseenCount((prev) => prev + added);
    }
  }, [entries.length, activeChannelId, pendingAttachments.length, unseenCount]);

  useEffect(() => {
    setIntakeError(null);
    setGalleryState(null);
  }, [activeChannelId]);

  const handleScroll = () => {
    const el = scrollRef.current;
    if (!el) return;
    const distance = el.scrollHeight - el.scrollTop - el.clientHeight;
    const locked = distance <= CHAT_AUTO_SCROLL_THRESHOLD_PX;
    pinnedRef.current = locked;
    setIsLockedToBottom(locked);
    if (locked) {
      setUnseenCount(0);
    }
  };

  const scrollToBottom = useCallback(() => {
    const el = scrollRef.current;
    if (!el) return;
    const reduced =
      typeof window !== "undefined" &&
      typeof window.matchMedia === "function" &&
      window.matchMedia("(prefers-reduced-motion: reduce)").matches;
    if (typeof el.scrollTo === "function") {
      el.scrollTo({ top: el.scrollHeight, behavior: reduced ? "auto" : "smooth" });
    } else {
      el.scrollTop = el.scrollHeight;
    }
    pinnedRef.current = true;
    setIsLockedToBottom(true);
    setUnseenCount(0);
  }, []);

  const intakeFiles = useCallback(
    (files: readonly File[]) => {
      if (!files.length) return;
      if (!isInVoiceChannel || !activeChannelId || !onUploadImage) {
        setIntakeError("Join the channel before attaching images.");
        return;
      }

      const maxCount = ATTACHMENT_UPLOAD_LIMITS.maxAttachmentsPerMessage;
      let available = Math.max(0, maxCount - pendingAttachments.length);
      const errors: string[] = [];

      for (const file of files) {
        if (!isAllowedAttachmentMimeType(file.type)) {
          errors.push(
            `Unsupported file type (${file.type || "unknown"}). Use PNG, JPEG, WebP, or GIF.`,
          );
          continue;
        }
        if (available <= 0) {
          errors.push(`Maximum of ${maxCount} images per message reached.`);
          break;
        }
        available -= 1;
        const safeName = sanitizeUploadFilename(file.name || "pasted-image.png");
        onUploadImage(activeChannelId, file, safeName);
      }

      if (errors.length > 0) {
        const message = errors[0];
        setIntakeError(message);
        onNotify?.("error", "Attachment skipped", message);
      } else {
        setIntakeError(null);
      }
    },
    [activeChannelId, isInVoiceChannel, onNotify, onUploadImage, pendingAttachments.length],
  );

  const handleFileChange = (e: Event) => {
    const input = e.currentTarget as HTMLInputElement;
    const files = input.files ? Array.from(input.files) : [];
    input.value = "";
    intakeFiles(files);
  };

  const handlePaste = (e: ClipboardEvent) => {
    if (!e.clipboardData) return;
    const classified = classifyClipboardPaste(e.clipboardData);

    // If clipboard contains images, queue them (deduped across items/files).
    if (classified.imageFiles.length > 0) {
      if (classified.shouldPreventDefault) {
        e.preventDefault();
      }
      intakeFiles(classified.imageFiles);
      return;
    }

    // Never swallow plain text or mixed text + non-image files.
    if (classified.nonImageFiles.length > 0 && !classified.hasPlainText) {
      const firstType = classified.nonImageFiles[0]?.type || "unknown";
      setIntakeError(
        `Unsupported file type (${firstType}). Paste PNG, JPEG, WebP, or GIF images.`,
      );
    }
  };

  const hasDraggedFiles = (dt: DataTransfer | null): boolean => {
    if (!dt) return false;
    return Array.from(dt.types).includes("Files");
  };

  const handleDragEnter = (e: DragEvent) => {
    if (!hasDraggedFiles(e.dataTransfer)) return;
    e.preventDefault();
    dragDepthRef.current += 1;
    if (isInVoiceChannel && onUploadImage) {
      setIsDragOver(true);
    }
  };

  const handleDragOver = (e: DragEvent) => {
    if (!hasDraggedFiles(e.dataTransfer)) return;
    e.preventDefault();
    if (e.dataTransfer) {
      e.dataTransfer.dropEffect = isInVoiceChannel && onUploadImage ? "copy" : "none";
    }
  };

  const handleDragLeave = (e: DragEvent) => {
    if (!hasDraggedFiles(e.dataTransfer)) return;
    dragDepthRef.current = Math.max(0, dragDepthRef.current - 1);
    if (dragDepthRef.current === 0) {
      setIsDragOver(false);
    }
  };

  const handleDrop = (e: DragEvent) => {
    if (!hasDraggedFiles(e.dataTransfer)) return;
    e.preventDefault();
    dragDepthRef.current = 0;
    setIsDragOver(false);
    const files = e.dataTransfer?.files ? Array.from(e.dataTransfer.files) : [];
    intakeFiles(files);
  };

  const submitDraft = () => {
    if (!canSend) return;
    const text = draft.trim();
    onSendMessage(text);
    setDraft("");
    setIntakeError(null);
    pinnedRef.current = true;
    setIsLockedToBottom(true);
    setUnseenCount(0);
  };

  const handleOpenGallery = useCallback(
    (payload: PhotoOpenPayload) => {
      lastGalleryTriggerRef.current = payload.triggerElement;
      const ids =
        payload.groupIds && payload.groupIds.length > 0
          ? [...payload.groupIds]
          : channelGalleryIds.length > 0
            ? channelGalleryIds
            : [payload.attachmentId];
      const idx = Math.max(0, ids.indexOf(payload.attachmentId));
      setGalleryState({
        attachmentIds: ids,
        initialIndex: idx,
        originRect: payload.originRect,
      });
    },
    [channelGalleryIds],
  );

  const handleCloseGallery = useCallback(() => {
    setGalleryState(null);
  }, []);

  const handleRestoreGalleryFocus = useCallback(() => {
    const el = lastGalleryTriggerRef.current;
    if (el && el.isConnected) {
      el.focus({ preventScroll: true });
    }
  }, []);

  const handleStackDragChange = useCallback((dragging: boolean) => {
    stackDraggingRef.current = dragging;
    if (dragging) {
      swipeStartRef.current = null;
      setSwipeOffsetX(0);
    }
  }, []);

  const handlePanePointerDown = (e: PointerEvent) => {
    blankDownRef.current = {
      x: e.clientX,
      y: e.clientY,
      blank: isBlankAreaDomTarget(e.target),
    };
  };

  const handlePaneClick = (e: MouseEvent) => {
    const down = blankDownRef.current;
    blankDownRef.current = null;
    const selectionText =
      typeof window !== "undefined" ? (window.getSelection()?.toString() ?? "") : "";
    const dragDistancePx = down ? Math.hypot(e.clientX - down.x, e.clientY - down.y) : 0;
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
      if (
        active instanceof HTMLElement &&
        (active.tagName === "TEXTAREA" || active.tagName === "INPUT")
      ) {
        active.blur();
      }
    }
  };

  const handleScrollPointerDown = (e: PointerEvent) => {
    if (e.pointerType !== "touch" && e.pointerType !== "pen") return;
    if (stackDraggingRef.current) return;
    swipeStartRef.current = { x: e.clientX, y: e.clientY, active: false };
  };

  const handleScrollPointerMove = (e: PointerEvent) => {
    const swipe = swipeStartRef.current;
    if (!swipe) return;
    const dx = e.clientX - swipe.x;
    const dy = e.clientY - swipe.y;
    if (swipe.active || shouldTrackTimestampSwipe(dx, dy, stackDraggingRef.current)) {
      swipe.active = true;
      setSwipeOffsetX(clampTimestampSwipeOffset(dx));
    }
  };

  const handleScrollPointerEnd = () => {
    swipeStartRef.current = null;
    if (swipeOffsetX !== 0) {
      setSwipeOffsetX(0);
    }
  };

  const activeStreams = activeChannelId
    ? getActiveLiveStreams(state.liveStreamsByChannel[activeChannelId])
    : [];
  const hasUnwatchedLive = activeStreams.some(
    (s) => !state.subscribedStreamIds.includes(s.stream_id),
  );
  const canGoLiveHere =
    isInVoiceChannel &&
    activeChannel?.allow_screen_share !== false &&
    Boolean(onOpenGoLive);
  const pasteHint = formatPasteHint();

  return (
    <section
      class={`chat-pane${isDragOver ? " drag-over" : ""}${pendingAttachments.length > 0 ? " has-pending" : ""}${intakeError ? " has-intake-error" : ""}`}
      aria-label="Room chat"
      onPointerDown={handlePanePointerDown}
      onClick={handlePaneClick}
      onDragEnter={handleDragEnter}
      onDragOver={handleDragOver}
      onDragLeave={handleDragLeave}
      onDrop={handleDrop}
    >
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

        <div class="chat-header-actions">
          {hasUnwatchedLive && onWatchStream && activeStreams[0] && (
            <button
              type="button"
              class="chat-watch-live-btn"
              onClick={() => {
                const target = activeStreams.find(
                  (s) => !state.subscribedStreamIds.includes(s.stream_id),
                );
                if (target) onWatchStream(target.stream_id);
              }}
              aria-label="Watch live stream"
            >
              <IconPlay size={11} />
              <span>Watch Live</span>
            </button>
          )}
          {canGoLiveHere && (
            <button
              type="button"
              class={`chat-golive-btn${state.isScreenSharing ? " active" : ""}`}
              onClick={onOpenGoLive}
              aria-label={state.isScreenSharing ? "Manage live stream" : "Go Live"}
            >
              <IconBroadcast size={13} />
              <span>{state.isScreenSharing ? "Live" : "Go Live"}</span>
            </button>
          )}
          {activeChannel && !isInVoiceChannel && (
            <button
              type="button"
              class="btn-primary"
              onClick={() => onJoinChannel(activeChannel.id)}
            >
              Join Voice
            </button>
          )}
        </div>
      </header>

      <div
        class={`chat-scroll${swipeOffsetX < 0 ? " revealing-timestamps" : ""}`}
        ref={scrollRef}
        onScroll={handleScroll}
        onPointerDown={handleScrollPointerDown}
        onPointerMove={handleScrollPointerMove}
        onPointerUp={handleScrollPointerEnd}
        onPointerCancel={handleScrollPointerEnd}
      >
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

            const variantClass =
              group.items[0]?.entry.variant === "friend"
                ? " friend"
                : group.items[0]?.entry.variant === "pm"
                  ? " pm"
                  : "";
            const showSenderHeader = !group.isSelf || Boolean(variantClass);

            return (
              <div key={group.key} class="chat-group-block">
                {group.timeSeparatorLabel && (
                  <div class="chat-time-separator" role="separator">
                    <span>{group.timeSeparatorLabel}</span>
                  </div>
                )}

                <div
                  class={`chat-group ${group.isSelf ? "self" : "peer"}`}
                  style={
                    swipeOffsetX < 0
                      ? { transform: `translate3d(${swipeOffsetX}px, 0, 0)` }
                      : undefined
                  }
                >
                  {showSenderHeader && (
                    <div class={`chat-sender${variantClass}`}>
                      <span
                        class={`chat-sender-avatar${group.isSelf ? " self" : ""}`}
                        aria-hidden="true"
                      >
                        {getInitials(group.senderName)}
                      </span>
                      <span class="chat-sender-name">{group.senderName}</span>
                      {group.items.length > 0 && (
                        <span class="chat-sender-time">{group.items[0].timeLabel}</span>
                      )}
                    </div>
                  )}

                  {group.items.map(
                    ({ entry, timeLabel, position, effectiveShowsTail, isLatestSentOutgoing }) => {
                      const radii = getBubbleCornerRadii(position, group.isSelf, false);
                      const bubbleStyle = {
                        borderStartStartRadius: `${radii.topLeft}px`,
                        borderStartEndRadius: `${radii.topRight}px`,
                        borderEndEndRadius: `${radii.bottomRight}px`,
                        borderEndStartRadius: `${radii.bottomLeft}px`,
                      };
                      const itemVariant =
                        entry.variant === "friend"
                          ? " friend"
                          : entry.variant === "pm"
                            ? " pm"
                            : "";
                      const hasBody = entry.body.length > 0;
                      const hasAttachments = Boolean(
                        entry.attachmentIds && entry.attachmentIds.length > 0,
                      );
                      const showDeliveryCaption =
                        entry.status === "pending" ||
                        entry.status === "failed" ||
                        isLatestSentOutgoing;

                      return (
                        <div
                          key={entry.id}
                          class={`chat-item ${group.isSelf ? "self" : "peer"} pos-${position}${effectiveShowsTail ? " has-tail" : ""}`}
                        >
                          <div class="chat-item-row">
                            {hasBody && (
                              <div
                                class={`chat-bubble pos-${position}${itemVariant}${entry.status === "failed" ? " failed" : ""}${effectiveShowsTail ? " has-tail" : ""}`}
                                style={bubbleStyle}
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
                                {effectiveShowsTail && <BubbleTail isSelf={group.isSelf} />}
                              </div>
                            )}

                            {timeLabel && (
                              <span class="chat-hover-time" aria-hidden="true">
                                {timeLabel}
                              </span>
                            )}
                          </div>

                          {hasAttachments && entry.attachmentIds && (
                            <PhotoStackView
                              attachmentIds={entry.attachmentIds}
                              metadataById={state.attachmentsById}
                              isSelf={group.isSelf}
                              onLoadAttachmentUrl={onLoadAttachmentUrl}
                              onOpen={handleOpenGallery}
                              onStackDragChange={handleStackDragChange}
                            />
                          )}

                          {showDeliveryCaption && (
                            <div class={`chat-meta ${group.isSelf ? "self" : "peer"}`}>
                              {entry.status === "pending" && (
                                <span class="chat-delivery-sending">
                                  <span class="chat-spinner mini" aria-hidden="true" />
                                  <span>Sending…</span>
                                </span>
                              )}
                              {isLatestSentOutgoing && entry.status === "sent" && (
                                <span class="chat-delivery-sent">Delivered</span>
                              )}
                              {entry.status === "failed" && (
                                <>
                                  <span class="chat-failed-label">
                                    <IconAlert size={11} />
                                    <span>{entry.errorMessage || "Not sent"}</span>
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
                            </div>
                          )}
                        </div>
                      );
                    },
                  )}
                </div>
              </div>
            );
          })
        )}

        {activeTypingNames.length > 0 && <TypingIndicatorBubble names={activeTypingNames} />}
      </div>

      {!isLockedToBottom && entries.length > 0 && (
        <button
          type="button"
          class="chat-scroll-to-bottom"
          onClick={scrollToBottom}
          aria-label={
            unseenCount > 0
              ? `Scroll to latest messages (${unseenCount} new)`
              : "Scroll to latest messages"
          }
          title="Jump to latest"
        >
          <IconArrowDown size={16} />
          {unseenCount > 0 && (
            <span class="chat-scroll-badge" aria-hidden="true">
              {unseenCount > 99 ? "99+" : unseenCount}
            </span>
          )}
        </button>
      )}

      {isDragOver && (
        <div class="chat-drop-overlay" aria-hidden="true">
          <div class="chat-drop-overlay-card">
            <IconImagePlus size={28} />
            <strong>Drop images to attach</strong>
            <span>
              PNG, JPEG, WebP, or GIF (up to {ATTACHMENT_UPLOAD_LIMITS.maxAttachmentsPerMessage} per
              message)
            </span>
          </div>
        </div>
      )}

      <div class="chat-composer-dock">
        {intakeError && (
          <div class="chat-intake-error" role="alert">
            <IconAlert size={13} />
            <span>{intakeError}</span>
            <button
              type="button"
              class="chat-intake-dismiss"
              onClick={() => setIntakeError(null)}
              aria-label="Dismiss attachment error"
            >
              <IconClose size={12} />
            </button>
          </div>
        )}

        {pendingAttachments.length > 0 && activeChannelId && (
          <div class="chat-pending-strip" role="region" aria-label="Pending image attachments">
            {pendingAttachments.map((item) => (
              <div key={item.localId} class={`chat-pending-card ${item.status}`}>
                {item.previewUrl ? (
                  <img src={item.previewUrl} alt={item.filename} class="chat-pending-img" />
                ) : (
                  <div class="chat-pending-placeholder">
                    <IconImagePlus size={18} />
                  </div>
                )}

                {(item.status === "compressing" || item.status === "uploading") && (
                  <div class="chat-pending-overlay">
                    <span class="chat-spinner light" aria-hidden="true" />
                    <span>{item.status === "compressing" ? "Optimizing…" : "Uploading…"}</span>
                    <div class="chat-pending-progress">
                      <div
                        class="chat-pending-progress-fill"
                        style={{ width: `${Math.round(Math.max(0.08, item.progress) * 100)}%` }}
                      />
                    </div>
                  </div>
                )}

                {item.status === "failed" && (
                  <div class="chat-pending-overlay failed">
                    <span class="chat-pending-error" title={item.errorMessage || "Upload failed"}>
                      Failed
                    </span>
                    {onRetryAttachment && (
                      <button
                        type="button"
                        class="chat-pending-retry"
                        onClick={() => onRetryAttachment(activeChannelId, item.localId)}
                        aria-label={`Retry uploading ${item.filename}`}
                      >
                        <IconRefresh size={11} /> Retry
                      </button>
                    )}
                  </div>
                )}

                {onRemoveAttachment && (
                  <button
                    type="button"
                    class="chat-pending-remove"
                    onClick={() => onRemoveAttachment(activeChannelId, item.localId)}
                    aria-label={`Remove ${item.filename}`}
                    title="Remove attachment"
                  >
                    <IconClose size={11} />
                  </button>
                )}
              </div>
            ))}
            <span
              class={`chat-pending-count${
                pendingAttachments.length >= ATTACHMENT_UPLOAD_LIMITS.maxAttachmentsPerMessage
                  ? " full"
                  : ""
              }`}
            >
              {pendingAttachments.length}/{ATTACHMENT_UPLOAD_LIMITS.maxAttachmentsPerMessage}
            </span>
          </div>
        )}

        <div class="chat-composer">
          <input
            ref={fileInputRef}
            type="file"
            accept={FILE_ACCEPT}
            multiple
            hidden
            onChange={handleFileChange}
          />
          {onUploadImage && (
            <button
              type="button"
              class="chat-attach-btn"
              disabled={
                !isInVoiceChannel ||
                pendingAttachments.length >= ATTACHMENT_UPLOAD_LIMITS.maxAttachmentsPerMessage
              }
              onClick={() => fileInputRef.current?.click()}
              aria-label="Attach images"
              title={
                pendingAttachments.length >= ATTACHMENT_UPLOAD_LIMITS.maxAttachmentsPerMessage
                  ? `Attachment limit reached (${ATTACHMENT_UPLOAD_LIMITS.maxAttachmentsPerMessage})`
                  : `Attach images (PNG, JPEG, WebP, GIF · or paste with ${pasteHint})`
              }
            >
              <IconImagePlus size={16} />
            </button>
          )}
          <textarea
            class="chat-input"
            rows={1}
            value={draft}
            disabled={!isInVoiceChannel}
            placeholder={
              isInVoiceChannel
                ? inFlightUploads
                  ? "Uploading images…"
                  : `Message #${activeChannel?.name ?? "channel"} (Shift+Return for newline)`
                : "Join channel to send messages..."
            }
            onInput={(e) => setDraft((e.currentTarget as HTMLTextAreaElement).value)}
            onPaste={handlePaste}
            onKeyDown={(e) => {
              if (e.isComposing || e.keyCode === 229) return;
              if (e.key === "Enter" && !e.shiftKey && !e.metaKey && !e.ctrlKey) {
                e.preventDefault();
                submitDraft();
              }
            }}
          />
          <button
            type="button"
            class="send-btn"
            disabled={!canSend}
            onClick={submitDraft}
            aria-label="Send message"
            title={inFlightUploads ? "Waiting for uploads to finish" : "Send message"}
          >
            <IconSend />
          </button>
        </div>
      </div>

      {galleryState && galleryState.attachmentIds.length > 0 && onLoadAttachmentUrl && (
        <ImageGalleryModal
          attachmentIds={galleryState.attachmentIds}
          initialIndex={galleryState.initialIndex}
          metadataById={state.attachmentsById}
          originRect={galleryState.originRect}
          onRequestRestoreFocus={handleRestoreGalleryFocus}
          onLoadAttachmentUrl={onLoadAttachmentUrl}
          onDownloadAttachment={onDownloadAttachment}
          onNotify={onNotify}
          onClose={handleCloseGallery}
        />
      )}
    </section>
  );
}
