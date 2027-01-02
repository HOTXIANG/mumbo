import { Component } from "preact";
import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from "preact/hooks";
import {
  ATTACHMENT_UPLOAD_LIMITS,
  IDLE_ORIGINAL_DOWNLOAD_STATE,
  evaluateQuickLookOpenGate,
  isAllowedAttachmentMimeType,
  isValidReactionEmoji,
  sanitizeUploadFilename,
} from "../attachments.ts";
import type { AttachmentVariant } from "../attachments.ts";
import {
  DIRECT_MESSAGES_REQUIRE_ACCOUNT_MESSAGE,
} from "../index.ts";
import {
  CHAT_AUTO_FOLD_IDLE_DELAY_MS,
  CHAT_AUTO_FOLD_MESSAGE_WINDOW,
  CHAT_AUTO_SCROLL_THRESHOLD_PX,
  DIRECT_MESSAGE_UI_STYLE,
  MENTION_UI_STYLE,
  MESSAGE_EDIT_UI_STYLE,
  PASSIVE_SCROLL_LISTENER_OPTIONS,
  READ_RECEIPT_UI_STYLE,
  areChatGroupRowPropsEqual,
  centeringLeavesBottom,
  buildHistorySenderNames,
  clearMessageTokenCache,
  clearRememberedImageSizes,
  buildMentionCandidates,
  buildReaderInspectorModel,
  canSendComposerDraft,
  collectChannelGalleryAttachmentIds,
  computeScrollDistanceFromBottom,
  computeWatermarkReadersByMessage,
  createRafCoalescer,
  detectPreferredLocale,
  effectiveLocalIdentityFromState,
  extractActiveMentionQuery,
  extractMentionsFromBody,
  filterMentionCandidates,
  formatReadReceiptCaption,
  formatReadTimestampHHmm,
  formatReaderSummary,
  foldTimelineEntries,
  getActiveLiveStreams,
  getConcentricSenderPillMetrics,
  getDirectMessageLabels,
  getInitials,
  getMentionLabels,
  getMessageActionsLabels,
  getMessageEditLabels,
  getReadReceiptLabels,
  groupChatMessages,
  hasInFlightPendingAttachments,
  isInternalUserId,
  isMessageDeletableByUser,
  isMessageEditableByUser,
  isMessageMentioningUser,
  isUnchangedMessageEdit,
  preferredDisplayLabel,
  readersForMessage,
  resolveComposerQuickEditKeyAction,
  resolveLatestEditableMessage,
  resolveReaderDisplayName,
  resolveScrollToBottomState,
  resolveUnifiedMessageContextMenu,
  shouldScheduleAutoFold,
  shouldShowChatSenderHeader,
  shouldShowGuestDirectMessageBanner,
  messageTokenCache,
  resolveTypingDisplayName,
  tokenizeMessageWithCache,
} from "./state.ts";
import type {
  ActiveMentionQuery,
  ChatGroupRowComparable,
  ChatMessageEntry,
  MentionCandidate,
  MessageActionsLabels,
  MessageDeleteResult,
  MessageEditLabels,
  MessageEditResult,
  MessageReactionResult,
  ToastTone,
  TypingParticipantEntry,
  UnifiedMessageContextMenuPhotoInput,
  WebAppViewState,
} from "./state.ts";
import type { PresenceParticipant } from "../index.ts";
import {
  TYPING_UI_TOKENS,
  clampContextMenuPosition,
  clampTimestampSwipeOffset,
  classifyClipboardPaste,
  clipRectToViewport,
  createThumbnailFrameRegistry,
  extractBubbleSelectedText,
  formatTypingSummary,
  getBubbleCornerRadii,
  isBlankAreaDomTarget,
  resolveEffectiveBubbleSelectedText,
  resolveMessageCopyAction,
  resolveMessageTails,
  shouldAllowTimelineSwipeStart,
  shouldBlurOnBlankAreaClick,
  shouldShowInlineSendButton,
  shouldTrackTimestampSwipe,
  sliceTypingAvatarStack,
  validateSendFileSelection,
} from "./imessage.ts";
import type {
  RectLike,
  ThumbnailFrameRegistry,
  ThumbnailFrameResult,
  TypingStopReason,
} from "./imessage.ts";
import {
  classifyEmojiOnlyMessage,
  normalizeEmojiOnlyDisplay,
} from "./emoji-only.ts";
import { ScrollEdgeOverlays, useScrollEdges } from "./useScrollEdges.tsx";
import { ImageGalleryModal } from "./ImageGalleryModal.tsx";
import { PhotoStackView } from "./PhotoStackView.tsx";
import type { PhotoContextMenuRequest, PhotoOpenPayload } from "./PhotoStackView.tsx";
import {
  ReaderAvatar,
  ReaderAvatarStack,
  ReaderInspectorPopover,
} from "./ReadReceiptComponents.tsx";
import {
  IconAlert,
  IconArrowDown,
  IconBroadcast,
  IconChevronLeft,
  IconClockHistory,
  IconClose,
  IconCopy,
  IconEdit,
  IconEye,
  IconGrid,
  IconImagePlus,
  IconLock,
  IconMessage,
  IconMessageCheck,
  IconPaperclip,
  IconPlay,
  IconPlus,
  IconRefresh,
  IconReply,
  IconSend,
  IconSliders,
  IconSmilePlus,
  IconStack,
  IconTrash,
  IconUser,
} from "./Icons.tsx";

interface ChatPaneProps {
  state: WebAppViewState;
  typingNames?: readonly string[];
  onComposerTypingActivity?: (text: string, isDirect: boolean, targetId: string | null) => void;
  onComposerTypingStop?: (reason?: TypingStopReason) => void;
  onJoinChannel?: (channelId: string) => void;
  onOpenGoLive?: () => void;
  onWatchStream?: (streamId: string) => void;
  onSendMessage: (
    body: string,
    retryId?: string,
    mentions?: { mentionIdentities?: string[]; mentionAll?: boolean },
    replyToId?: string,
  ) => void;
  onSendDirectMessage?: (
    peerIdentity: string,
    body: string,
    retryId?: string,
    mentionIdentities?: string[],
    replyToId?: string,
  ) => void;
  onEditMessage?: (
    channelId: string,
    messageId: string,
    body: string,
    mentions?: { mentionIdentities?: string[]; mentionAll?: boolean },
  ) => Promise<MessageEditResult>;
  onEditDirectMessage?: (
    peerIdentity: string,
    messageId: string,
    body: string,
    mentionIdentities?: string[],
  ) => Promise<MessageEditResult>;
  onDeleteMessage?: (channelId: string, messageId: string) => Promise<MessageDeleteResult>;
  onDeleteDirectMessage?: (peerIdentity: string, messageId: string) => Promise<MessageDeleteResult>;
  onToggleReaction?: (
    channelId: string,
    messageId: string,
    emoji: string,
  ) => Promise<MessageReactionResult>;
  onToggleDirectReaction?: (
    peerIdentity: string,
    messageId: string,
    emoji: string,
  ) => Promise<MessageReactionResult>;
  onOpenDirectMessage?: (peerIdentity: string, displayName?: string) => void;
  onCloseDirectMessage?: () => void;
  onOpenAccountAuth?: () => void;
  onOpenParticipantAudio?: (participant: PresenceParticipant) => void;
  onUploadImage?: (channelId: string, file: Blob, filename?: string) => void;
  onUploadDirectImage?: (peerIdentity: string, file: Blob, filename?: string) => void;
  onRetryAttachment?: (channelId: string, localId: string) => void;
  onRemoveAttachment?: (channelId: string, localId: string) => void;
  onLoadAttachmentUrl?: (
    attachmentId: string,
    variant: AttachmentVariant,
    options?: { forceRevalidate?: boolean },
  ) => Promise<string | null>;
  onLoadLiveVideoUrl?: (attachmentId: string) => Promise<string | null>;
  onReleaseLiveVideoUrl?: (attachmentId: string) => void;
  onPrefetchOriginal?: (attachmentId: string) => void;
  onEnqueueOriginal?: (attachmentId: string) => void;
  onRetryOriginal?: (attachmentId: string) => void;
  getCachedAttachmentUrl?: (attachmentId: string, variant: AttachmentVariant) => string | null;
  getPrefetchedDimensions?: (attachmentId: string) => { width: number; height: number } | null;
  onDownloadAttachment?: (
    attachmentId: string,
  ) => Promise<{ blob: Blob; filename: string; mimeType: string } | null>;
  onReportLatestRead?: (channelId: string) => void;
  getCachedUserAvatarUrl?: (userId: string, knownETag?: string) => string | null;
  onLoadUserAvatarUrl?: (userId: string, knownETag?: string) => Promise<string | null>;
  onNotify?: (tone: ToastTone, title: string, detail?: string) => void;
}

interface GalleryState {
  attachmentIds: string[];
  initialIndex: number;
  originRect: RectLike | null;
  originFillsBounds: boolean;
}

interface AnchorRect {
  top: number;
  left: number;
  bottom: number;
  right: number;
}

interface MessageContextMenuPhotoState extends UnifiedMessageContextMenuPhotoInput {
  onCopyImage: () => void;
  onOpenQuickLook: () => void;
  onToggleLayout?: () => void;
}

interface MessageContextMenuState {
  messageId: string;
  x: number;
  y: number;
  anchorRect: AnchorRect;
  selectedText: string;
  photo?: MessageContextMenuPhotoState | null;
}

interface ReplyingMessageState {
  id: string;
  senderName: string;
  preview: string;
  isDirect: boolean;
  targetId: string;
}

interface ReactionPickerState {
  messageId: string;
  x: number;
  y: number;
}

interface ConfirmDeleteState {
  messageId: string;
  isDirect: boolean;
  targetId: string;
}

const EXTENDED_REACTION_EMOJIS = Object.freeze([
  "👍", "👎", "❤️", "🔥", "😂", "🎉", "😮", "😢",
  "🙏", "👏", "🤔", "😍", "🥳", "😎", "🤯", "💯",
  "👀", "✨", "🚀", "🙌", "🤝", "🎵", "🎮", "☕️",
] as const);

async function copyTextToClipboard(text: string): Promise<boolean> {
  if (
    typeof navigator !== "undefined" &&
    typeof navigator.clipboard?.writeText === "function"
  ) {
    try {
      await navigator.clipboard.writeText(text);
      return true;
    } catch {
      // Fall through to execCommand fallback below.
    }
  }
  if (typeof document === "undefined" || !document.body) {
    return false;
  }
  const selection = typeof window !== "undefined" ? window.getSelection() : null;
  const savedRanges: Range[] = [];
  if (selection && selection.rangeCount > 0) {
    for (let i = 0; i < selection.rangeCount; i += 1) {
      try {
        savedRanges.push(selection.getRangeAt(i).cloneRange());
      } catch {
        // Ignore non-clonable ranges.
      }
    }
  }
  const activeEl =
    document.activeElement instanceof HTMLElement ? document.activeElement : null;
  const textarea = document.createElement("textarea");
  textarea.value = text;
  textarea.setAttribute("readonly", "");
  textarea.style.position = "fixed";
  textarea.style.top = "-9999px";
  textarea.style.left = "-9999px";
  textarea.style.opacity = "0";
  try {
    document.body.appendChild(textarea);
    textarea.focus({ preventScroll: true });
    textarea.select();
    if (typeof textarea.setSelectionRange === "function") {
      textarea.setSelectionRange(0, text.length);
    }
    return typeof document.execCommand === "function"
      ? document.execCommand("copy")
      : false;
  } catch {
    return false;
  } finally {
    textarea.remove();
    if (selection && savedRanges.length > 0) {
      try {
        selection.removeAllRanges();
        for (const range of savedRanges) {
          selection.addRange(range);
        }
      } catch {
        // Ignore restore failures if nodes detached.
      }
    }
    if (activeEl && activeEl.isConnected) {
      try {
        activeEl.focus({ preventScroll: true });
      } catch {
        // Ignore focus restore failures.
      }
    }
  }
}

interface SenderContextMenuState {
  identity: string;
  displayName: string;
  x: number;
  y: number;
}

interface ProfilePopoverState {
  identity: string;
  displayName: string;
  anchorRect: AnchorRect;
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

interface EditingMessageState {
  id: string;
  originalBody: string;
  isDirect: boolean;
  targetId: string;
}

interface ChatGroupRowProps extends ChatGroupRowComparable {
  activeDirectPeer: string | null;
  receiptLabels: ReturnType<typeof getReadReceiptLabels>;
  editLabels: MessageEditLabels;
  actionLabels: MessageActionsLabels;
  messageById: Readonly<Record<string, ChatMessageEntry | undefined>>;
  canReact: boolean;
  canOpenDirectMessage: boolean;
  onProfilePopoverOpen: (state: ProfilePopoverState) => void;
  onSenderContextMenuOpen: (state: SenderContextMenuState) => void;
  onMsgContextMenuOpen: (state: MessageContextMenuState, trigger: HTMLElement) => void;
  onPhotoContextMenuOpen: (request: PhotoContextMenuRequest) => void;
  onToggleReaction?: (messageId: string, emoji: string) => void;
  onOpenReactionPicker?: (messageId: string, anchorRect: AnchorRect) => void;
  onJumpToMessage?: (messageId: string) => void;
  onOpenReaderInspector: (messageId: string, anchorEl: HTMLElement | null) => void;
  onRetryMessage: (entry: ChatMessageEntry) => void;
  onLoadAttachmentUrl?: ChatPaneProps["onLoadAttachmentUrl"];
  onLoadLiveVideoUrl?: ChatPaneProps["onLoadLiveVideoUrl"];
  onReleaseLiveVideoUrl?: ChatPaneProps["onReleaseLiveVideoUrl"];
  onPrefetchOriginal?: ChatPaneProps["onPrefetchOriginal"];
  onEnqueueOriginal?: ChatPaneProps["onEnqueueOriginal"];
  onRetryOriginal?: ChatPaneProps["onRetryOriginal"];
  onDownloadAttachment?: ChatPaneProps["onDownloadAttachment"];
  onNotify?: ChatPaneProps["onNotify"];
  onOpenGallery: (payload: PhotoOpenPayload) => void;
  thumbnailFrameRegistry?: ThumbnailFrameRegistry | null;
  onStackDragChange: (dragging: boolean) => void;
  onStackInteractionLockChange: (locked: boolean) => void;
  getCachedUserAvatarUrl?: ChatPaneProps["getCachedUserAvatarUrl"];
  onLoadUserAvatarUrl?: ChatPaneProps["onLoadUserAvatarUrl"];
}

class ChatGroupRow extends Component<ChatGroupRowProps> {
  shouldComponentUpdate(nextProps: Readonly<ChatGroupRowProps>): boolean {
    if (this.props.canReact !== nextProps.canReact) return true;
    if (!areChatGroupRowPropsEqual(this.props, nextProps)) return true;
    for (const item of nextProps.group.items) {
      const replyId = item.entry.replyToId;
      if (replyId && this.props.messageById[replyId] !== nextProps.messageById[replyId]) {
        return true;
      }
    }
    return false;
  }

  private renderContent(entry: ChatMessageEntry) {
    const {
      isDirectMode,
      selfIdentity,
      displayNameByIdentity,
      onProfilePopoverOpen,
    } = this.props;
    const cached = tokenizeMessageWithCache(
      messageTokenCache,
      entry.body,
      entry.mentionIdentities,
      isDirectMode || entry.variant === "pm" ? false : entry.mentionAll,
      displayNameByIdentity,
    );
    return cached.mentionTokens.map((tok, tIdx) => {
      if (tok.kind === "mention_all") {
        return (
          <span key={`m-${tIdx}`} class="mention-pill all">
            {tok.label ?? tok.raw}
          </span>
        );
      }
      if (tok.kind === "mention_user" && tok.identity) {
        const isSelfMention = Boolean(selfIdentity && tok.identity === selfIdentity);
        const targetId = tok.identity;
        const targetName = displayNameByIdentity[targetId] ?? targetId;
        return (
          <button
            key={`m-${tIdx}`}
            type="button"
            class={`mention-pill user${isSelfMention ? " self" : ""}`}
            onClick={(e) => {
              e.stopPropagation();
              const rect = e.currentTarget.getBoundingClientRect();
              onProfilePopoverOpen({
                identity: targetId,
                displayName: targetName,
                anchorRect: {
                  top: rect.top,
                  left: rect.left,
                  bottom: rect.bottom,
                  right: rect.right,
                },
              });
            }}
          >
            {tok.label ?? tok.raw}
          </button>
        );
      }
      const linkSegments = cached.linkSegmentsByTokenIndex[tIdx] ?? [];
      return linkSegments.map((seg, sIdx) =>
        seg.type === "link" ? (
          <a key={`t-${tIdx}-${sIdx}`} href={seg.value} target="_blank" rel="noopener noreferrer">
            {seg.value}
          </a>
        ) : (
          <span key={`t-${tIdx}-${sIdx}`}>{seg.value}</span>
        ),
      );
    });
  }

  render() {
    const {
      group,
      isDirectMode,
      selfIdentity,
      locale,
      cacheEpoch,
      retentionSeconds,
      isVoiceCallActive,
      isDeafened,
      ignoredIdentities,
      presenceAvatarUrlByIdentity,
      attachmentsById,
      originalDownloadStatesById,
      watermarksByMessageId,
      channelReadCursors,
      directPeerReceiptsByPeer,
      socialAliasesByIdentity,
      participants,
      historySenderNames,
      receiptLabels,
      editLabels,
      actionLabels,
      messageById,
      canReact,
      canOpenDirectMessage,
      onProfilePopoverOpen,
      onSenderContextMenuOpen,
      onMsgContextMenuOpen,
      onPhotoContextMenuOpen,
      onToggleReaction,
      onOpenReactionPicker,
      onJumpToMessage,
      onOpenReaderInspector,
      onRetryMessage,
      onLoadAttachmentUrl,
      onLoadLiveVideoUrl,
      onReleaseLiveVideoUrl,
      onPrefetchOriginal,
      onEnqueueOriginal,
      onRetryOriginal,
      onDownloadAttachment,
      onNotify,
      onOpenGallery,
      thumbnailFrameRegistry,
      onStackDragChange,
      onStackInteractionLockChange,
      getCachedUserAvatarUrl,
      onLoadUserAvatarUrl,
    } = this.props;

    if (group.kind === "system") {
      const item = group.items[0];
      return <div class="chat-system-pill">{item.entry.body}</div>;
    }

    const variantClass =
      group.items[0]?.entry.variant === "friend"
        ? " friend"
        : group.items[0]?.entry.variant === "pm"
          ? " pm"
          : "";
    const showSenderHeader = shouldShowChatSenderHeader(group, isDirectMode);

    return (
      <div class="chat-group-block">
        {group.timeSeparatorLabel && (
          <div class="chat-time-separator" role="separator">
            <span>{group.timeSeparatorLabel}</span>
          </div>
        )}

        <div class={`chat-group ${group.isSelf ? "self" : "peer"}`}>
          {showSenderHeader && (() => {
            const pillMetrics = getConcentricSenderPillMetrics(24, 3, 0);
            const canDmSender = !group.isSelf && canOpenDirectMessage;
            return (
              <button
                type="button"
                class={`chat-sender chat-sender-btn${variantClass}${group.isSelf ? " is-self" : ""}`}
                style={{
                  "--sender-pill-h": `${pillMetrics.height}px`,
                  "--sender-pill-pad": `${pillMetrics.innerPadding}px`,
                  "--sender-avatar-d": `${pillMetrics.avatarDiameter}px`,
                } as Record<string, string>}
                aria-haspopup="dialog"
                aria-label={`View profile for ${group.senderName}`}
                onClick={(e) => {
                  e.stopPropagation();
                  const rect = (e.currentTarget as HTMLElement).getBoundingClientRect();
                  onProfilePopoverOpen({
                    identity: group.senderId,
                    displayName: group.senderName,
                    anchorRect: {
                      top: rect.top,
                      left: rect.left,
                      bottom: rect.bottom,
                      right: rect.right,
                    },
                  });
                }}
                onContextMenu={(e) => {
                  if (!canDmSender) return;
                  e.preventDefault();
                  e.stopPropagation();
                  onSenderContextMenuOpen({
                    identity: group.senderId,
                    displayName: group.senderName,
                    x: e.clientX,
                    y: e.clientY,
                  });
                }}
              >
                <span
                  class={`chat-sender-avatar${group.isSelf ? " self" : ""}`}
                  aria-hidden="true"
                >
                  {getInitials(group.senderName)}
                </span>
                <span class="chat-sender-name">{group.senderName}</span>
              </button>
            );
          })()}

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
              const emojiKind = hasBody
                ? classifyEmojiOnlyMessage(entry.body, {
                    isDeleted: Boolean(entry.deletedAt),
                    hasAttachments,
                    isFailed: entry.status === "failed",
                  })
                : "standard";
              const isEmojiOnly = emojiKind !== "standard";
              const dmPeerId =
                entry.senderId === selfIdentity
                  ? (entry.recipientIdentity ?? "")
                  : entry.senderId;
              const dmPeerReceipt =
                entry.variant === "pm" && dmPeerId
                  ? directPeerReceiptsByPeer[dmPeerId]
                  : null;
              const receipt = formatReadReceiptCaption({
                scope: entry.variant === "pm" ? "direct" : "channel",
                status: entry.status,
                isLatestSentOutgoing,
                messageId: entry.id,
                messageSeq: entry.seq,
                selfIdentity,
                channelCursors: channelReadCursors,
                peerReceipt: dmPeerReceipt,
                errorMessage: entry.errorMessage,
              });
              const watermarkReaders =
                entry.variant === "pm" ? [] : (watermarksByMessageId[entry.id] ?? []);
              const messageReaders =
                entry.variant !== "pm" && receipt.kind === "read"
                  ? readersForMessage({
                      cursors: channelReadCursors,
                      messageId: entry.id,
                      messageSeq: entry.seq,
                      excludingIdentity: selfIdentity || entry.senderId,
                      socialAliases: socialAliasesByIdentity,
                      presenceParticipants: participants,
                      historySenderNames,
                    })
                  : [];
              const inlineReaderSummary =
                entry.variant !== "pm" && receipt.kind === "read"
                  ? formatReaderSummary(messageReaders, locale)
                  : "";
              const isChannelReadSummary =
                entry.variant !== "pm" &&
                receipt.kind === "read" &&
                watermarkReaders.length > 0 &&
                inlineReaderSummary.length > 0;
              const showWatermarkStackOnly =
                watermarkReaders.length > 0 && !isChannelReadSummary;
              const showDeliveryCaption = receipt.kind !== "none";
              const isDeleted = Boolean(entry.deletedAt);
              const canInspectMessage = entry.kind === "chat" && entry.status === "sent" && !isDeleted;
              const handleBubbleContextMenu = (e: MouseEvent) => {
                if (!canInspectMessage) return;
                e.preventDefault();
                e.stopPropagation();
                const target = e.currentTarget as HTMLElement;
                const rect = target.getBoundingClientRect();
                const selectedText = extractBubbleSelectedText(
                  typeof window !== "undefined" ? window.getSelection() : null,
                  target,
                );
                const copyActionKind = resolveMessageCopyAction({
                  body: entry.body,
                  deletedAt: entry.deletedAt,
                  selectedText,
                  locale,
                }).kind;
                const menuW = 244;
                const menuH = copyActionKind !== "none" ? 268 : 228;
                const vw = typeof window !== "undefined" ? window.innerWidth : 1024;
                const vh = typeof window !== "undefined" ? window.innerHeight : 768;
                const pos = clampContextMenuPosition(e.clientX, e.clientY, menuW, menuH, vw, vh);
                onMsgContextMenuOpen(
                  {
                    messageId: entry.id,
                    x: pos.left,
                    y: pos.top,
                    anchorRect: {
                      top: rect.top,
                      left: rect.left,
                      bottom: rect.bottom,
                      right: rect.right,
                    },
                    selectedText,
                  },
                  target,
                );
              };
              const dmPeerDisplayName =
                entry.variant === "pm" && dmPeerReceipt
                  ? resolveReaderDisplayName({
                      identity: dmPeerReceipt.identity,
                      cursorDisplayName: dmPeerReceipt.display_name,
                      socialAliases: socialAliasesByIdentity,
                      presenceParticipants: participants,
                      historySenderNames,
                    })
                  : "";
              const dmReadTimestamp =
                entry.variant === "pm" && dmPeerReceipt
                  ? formatReadTimestampHHmm(dmPeerReceipt.updated_at)
                  : null;
              const dmReadLabel = dmReadTimestamp
                ? receiptLabels.dmReadWithTime(dmReadTimestamp)
                : receiptLabels.dmRead;

              const isMentionHighlighted =
                !group.isSelf &&
                !isDirectMode &&
                entry.variant !== "pm" &&
                isMessageMentioningUser(entry, selfIdentity, {
                  ignoredIdentities: ignoredIdentities,
                });
              const replyTarget = !isDeleted && entry.replyToId ? messageById[entry.replyToId] : undefined;
              const replySenderName = replyTarget
                ? (this.props.displayNameByIdentity[replyTarget.senderId] ?? replyTarget.senderName)
                : "";
              const replyPreviewText = replyTarget
                ? replyTarget.deletedAt
                  ? actionLabels.originalDeletedText
                  : replyTarget.body.trim() ||
                    (replyTarget.attachmentIds?.length
                      ? `[${replyTarget.attachmentIds.length > 1 ? `${replyTarget.attachmentIds.length} images` : "Image"}]`
                      : actionLabels.originalUnavailableText)
                : actionLabels.originalUnavailableText;
              const replyIsUnavailable = !replyTarget || Boolean(replyTarget.deletedAt);

              return (
                <div
                  key={entry.id}
                  data-message-id={entry.id}
                  class={`chat-item ${group.isSelf ? "self" : "peer"} pos-${position}${effectiveShowsTail && !isEmojiOnly && !isDeleted ? " has-tail" : ""}${isEmojiOnly && !isDeleted ? " has-emoji-only" : ""}`}
                >
                  {!isDeleted && entry.replyToId && (
                    <button
                      type="button"
                      class={`chat-reply-quote${replyIsUnavailable ? " unavailable" : ""}`}
                      aria-label={
                        replySenderName
                          ? `Reply to ${replySenderName}: ${replyPreviewText}`
                          : replyPreviewText
                      }
                      onContextMenu={handleBubbleContextMenu}
                      onClick={(e) => {
                        e.stopPropagation();
                        if (entry.replyToId) onJumpToMessage?.(entry.replyToId);
                      }}
                    >
                      <span class="chat-reply-quote-bar" aria-hidden="true" />
                      <span class="chat-reply-quote-body">
                        {replySenderName && !replyTarget?.deletedAt && (
                          <span class="chat-reply-quote-sender">{replySenderName}</span>
                        )}
                        <span class="chat-reply-quote-text">{replyPreviewText}</span>
                      </span>
                    </button>
                  )}

                  {!isDeleted && hasAttachments && entry.attachmentIds && (
                    <PhotoStackView
                      messageId={entry.id}
                      attachmentIds={entry.attachmentIds}
                      metadataById={attachmentsById as Record<string, typeof attachmentsById[string]>}
                      originalDownloadStatesById={originalDownloadStatesById}
                      cacheEpoch={cacheEpoch}
                      isSelf={group.isSelf}
                      showsSingleTail={resolveMessageTails(position, hasBody).showsImageTail}
                      retentionSeconds={retentionSeconds}
                      isVoiceCallActive={isVoiceCallActive}
                      isDeafened={isDeafened}
                      locale={locale}
                      thumbnailFrameRegistry={thumbnailFrameRegistry}
                      onLoadAttachmentUrl={onLoadAttachmentUrl}
                      onLoadLiveVideoUrl={onLoadLiveVideoUrl}
                      onReleaseLiveVideoUrl={onReleaseLiveVideoUrl}
                      onPrefetchOriginal={onPrefetchOriginal}
                      onEnqueueOriginal={onEnqueueOriginal}
                      onRetryOriginal={onRetryOriginal}
                      onDownloadAttachment={onDownloadAttachment}
                      onNotify={onNotify}
                      onOpen={onOpenGallery}
                      onPhotoContextMenu={canInspectMessage ? onPhotoContextMenuOpen : undefined}
                      onStackDragChange={onStackDragChange}
                      onStackInteractionLockChange={onStackInteractionLockChange}
                    />
                  )}

                  <div class="chat-item-row">
                    {isDeleted ? (
                      <div class="chat-bubble deleted" style={bubbleStyle}>
                        {actionLabels.deletedTombstoneText}
                      </div>
                    ) : (
                      hasBody &&
                      (isEmojiOnly ? (
                        <div
                          class={`chat-bubble chat-emoji-only ${emojiKind}`}
                          aria-label={entry.body}
                          onContextMenu={handleBubbleContextMenu}
                          onCopy={(e) => {
                            const sel =
                              typeof window !== "undefined" ? window.getSelection() : null;
                            if (!sel || sel.isCollapsed || !e.clipboardData) return;
                            const target = e.currentTarget as HTMLElement;
                            const anchorInside = sel.anchorNode
                              ? target.contains(sel.anchorNode)
                              : false;
                            const focusInside = sel.focusNode
                              ? target.contains(sel.focusNode)
                              : false;
                            if (anchorInside && focusInside) {
                              e.preventDefault();
                              e.clipboardData.setData("text/plain", entry.body);
                            }
                          }}
                        >
                          {normalizeEmojiOnlyDisplay(entry.body)}
                          {Boolean(entry.editedAt) && !entry.deletedAt && (
                            <span class="chat-edited-badge">{editLabels.editedBadge}</span>
                          )}
                        </div>
                      ) : (
                        <div
                          class={`chat-bubble pos-${position}${itemVariant}${isMentionHighlighted ? " mention-highlighted" : ""}${entry.status === "failed" ? " failed" : ""}${effectiveShowsTail ? " has-tail" : ""}`}
                          style={bubbleStyle}
                          onContextMenu={handleBubbleContextMenu}
                        >
                          {isMentionHighlighted && (
                            <span class="chat-mention-accent-bar" aria-hidden="true" />
                          )}
                          {this.renderContent(entry)}
                          {Boolean(entry.editedAt) && !entry.deletedAt && (
                            <span class="chat-edited-badge">{editLabels.editedBadge}</span>
                          )}
                          {effectiveShowsTail && <BubbleTail isSelf={group.isSelf} />}
                        </div>
                      ))
                    )}

                    {timeLabel && (
                      <span class="chat-hover-time" aria-hidden="true">
                        {timeLabel}
                      </span>
                    )}
                  </div>

                  {!isDeleted && entry.reactions && entry.reactions.length > 0 && (
                    <div
                      class={`chat-reactions-row ${group.isSelf ? "self" : "peer"}`}
                      role="group"
                      aria-label="Message reactions"
                      onContextMenu={handleBubbleContextMenu}
                    >
                      {entry.reactions.map((reaction) => (
                        <button
                          key={reaction.emoji}
                          type="button"
                          class={`chat-reaction-pill${reaction.reacted_by_me ? " active" : ""}`}
                          aria-pressed={reaction.reacted_by_me}
                          aria-label={`${reaction.emoji}, ${reaction.count} ${reaction.count === 1 ? "reaction" : "reactions"}${reaction.reacted_by_me ? ", reacted by you" : ""}`}
                          disabled={!canReact}
                          onClick={(e) => {
                            e.stopPropagation();
                            onToggleReaction?.(entry.id, reaction.emoji);
                          }}
                        >
                          <span class="chat-reaction-emoji" aria-hidden="true">
                            {reaction.emoji}
                          </span>
                          <span class="chat-reaction-count">{reaction.count}</span>
                        </button>
                      ))}
                      {canReact && onOpenReactionPicker && (
                        <button
                          type="button"
                          class="chat-reaction-add-btn"
                          aria-label={actionLabels.addReactionLabel}
                          title={actionLabels.addReactionLabel}
                          onClick={(e) => {
                            e.stopPropagation();
                            const r = (e.currentTarget as HTMLElement).getBoundingClientRect();
                            onOpenReactionPicker(entry.id, {
                              top: r.top,
                              left: r.left,
                              bottom: r.bottom,
                              right: r.right,
                            });
                          }}
                        >
                          <IconSmilePlus size={12} />
                        </button>
                      )}
                    </div>
                  )}

                  {showWatermarkStackOnly && (
                    <div class={`chat-meta chat-watermark-row ${group.isSelf ? "self" : "peer"}`}>
                      <ReaderAvatarStack
                        readers={watermarkReaders}
                        locale={locale}
                        presenceAvatarUrlByIdentity={presenceAvatarUrlByIdentity}
                        onOpen={(anchorEl) => onOpenReaderInspector(entry.id, anchorEl)}
                        getCachedUserAvatarUrl={getCachedUserAvatarUrl}
                        onLoadUserAvatarUrl={onLoadUserAvatarUrl}
                      />
                    </div>
                  )}

                  {showDeliveryCaption && (
                    <div class={`chat-meta ${group.isSelf ? "self" : "peer"}`}>
                      {receipt.kind === "sending" && (
                        <span class="chat-delivery-sending">
                          <span class="chat-spinner mini" aria-hidden="true" />
                          <span>{receipt.text}</span>
                        </span>
                      )}
                      {receipt.kind === "read" && entry.variant === "pm" && dmPeerReceipt && (
                        <button
                          type="button"
                          class="chat-dm-receipt-btn"
                          aria-label={`${dmPeerDisplayName}, ${dmReadLabel}`}
                          title={receiptLabels.showsWhoReadHint}
                          onClick={(e) => {
                            e.stopPropagation();
                            onOpenReaderInspector(entry.id, e.currentTarget);
                          }}
                        >
                          <ReaderAvatar
                            identity={dmPeerReceipt.identity}
                            displayName={dmPeerDisplayName}
                            size={READ_RECEIPT_UI_STYLE.miniAvatarSize}
                            hasAvatar={dmPeerReceipt.has_avatar}
                            avatarETag={dmPeerReceipt.avatar_etag}
                            presenceAvatarUrl={presenceAvatarUrlByIdentity[dmPeerReceipt.identity]}
                            getCachedUserAvatarUrl={getCachedUserAvatarUrl}
                            onLoadUserAvatarUrl={onLoadUserAvatarUrl}
                          />
                          <span class="chat-delivery-read chat-dm-read-text">
                            {dmReadLabel}
                          </span>
                        </button>
                      )}
                      {receipt.kind === "read" && entry.variant !== "pm" && isChannelReadSummary && (
                        <ReaderAvatarStack
                          readers={watermarkReaders}
                          locale={locale}
                          inlineSummary={inlineReaderSummary}
                          presenceAvatarUrlByIdentity={presenceAvatarUrlByIdentity}
                          onOpen={(anchorEl) => onOpenReaderInspector(entry.id, anchorEl)}
                          getCachedUserAvatarUrl={getCachedUserAvatarUrl}
                          onLoadUserAvatarUrl={onLoadUserAvatarUrl}
                        />
                      )}
                      {receipt.kind === "read" && entry.variant !== "pm" && !isChannelReadSummary && (
                        <button
                          type="button"
                          class="chat-receipt-btn"
                          aria-label={inlineReaderSummary || receipt.text}
                          title={receiptLabels.showsWhoReadHint}
                          onClick={(e) => {
                            e.stopPropagation();
                            onOpenReaderInspector(entry.id, e.currentTarget);
                          }}
                        >
                          <span class="chat-delivery-read">
                            {inlineReaderSummary || receipt.text}
                          </span>
                        </button>
                      )}
                      {receipt.kind === "delivered" && (
                        <span class="chat-delivery-sent">{receipt.text}</span>
                      )}
                      {receipt.kind === "failed" && (
                        <>
                          <span class="chat-failed-label">
                            <IconAlert size={11} />
                            <span>{receipt.text}</span>
                          </span>
                          <button
                            type="button"
                            class="chat-retry-btn"
                            onClick={() => onRetryMessage(entry)}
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
  }
}

function TypingIndicatorBubble({
  participants,
  locale,
  presenceAvatarUrlByIdentity,
  getCachedUserAvatarUrl,
  onLoadUserAvatarUrl,
}: {
  participants: readonly TypingParticipantEntry[];
  locale: string;
  presenceAvatarUrlByIdentity: Readonly<Record<string, string | undefined>>;
  getCachedUserAvatarUrl?: (userId: string, knownETag?: string) => string | null;
  onLoadUserAvatarUrl?: (userId: string, knownETag?: string) => Promise<string | null>;
}) {
  const names = participants.map((p) => p.displayName.trim() || p.identity);
  const caption = formatTypingSummary(names, locale);
  const { visible } = sliceTypingAvatarStack(
    participants,
    TYPING_UI_TOKENS.maxVisibleMiniAvatars,
  );

  return (
    <div
      class="chat-group peer chat-typing-group"
      role="status"
      aria-live="polite"
      aria-label={caption || (locale.toLowerCase().startsWith("zh") ? "正在输入…" : "Typing…")}
    >
      <div class="chat-item peer has-tail">
        <div class="chat-typing-bubble">
          {visible.length > 0 && (
            <span class="chat-typing-avatar-stack" aria-hidden="true">
              {visible.map((participant, idx) => (
                <span
                  key={participant.identity}
                  class="chat-typing-avatar-slot"
                  style={{
                    marginLeft:
                      idx === 0 ? "0px" : `${TYPING_UI_TOKENS.miniAvatarOverlapPx}px`,
                    zIndex: visible.length - idx,
                  }}
                >
                  <ReaderAvatar
                    identity={participant.identity}
                    displayName={participant.displayName}
                    size={TYPING_UI_TOKENS.miniAvatarSizePx}
                    hasAvatar={participant.hasAvatar}
                    avatarETag={participant.avatarETag}
                    presenceAvatarUrl={presenceAvatarUrlByIdentity[participant.identity]}
                    withRing
                    getCachedUserAvatarUrl={getCachedUserAvatarUrl}
                    onLoadUserAvatarUrl={onLoadUserAvatarUrl}
                  />
                </span>
              ))}
            </span>
          )}
          <span class="chat-typing-dots" aria-hidden="true">
            <span class="chat-typing-dot" style={{ animationDelay: "0s" }} />
            <span class="chat-typing-dot" style={{ animationDelay: "0.16s" }} />
            <span class="chat-typing-dot" style={{ animationDelay: "0.32s" }} />
          </span>
          {caption && (
            <span class="chat-typing-caption" aria-hidden="true">
              {caption}
            </span>
          )}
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
  onComposerTypingActivity,
  onComposerTypingStop,
  onOpenGoLive,
  onWatchStream,
  onSendMessage,
  onSendDirectMessage,
  onEditMessage,
  onEditDirectMessage,
  onDeleteMessage,
  onDeleteDirectMessage,
  onToggleReaction,
  onToggleDirectReaction,
  onOpenDirectMessage,
  onCloseDirectMessage,
  onOpenAccountAuth,
  onOpenParticipantAudio,
  onUploadImage,
  onUploadDirectImage,
  onRetryAttachment,
  onRemoveAttachment,
  onLoadAttachmentUrl,
  onLoadLiveVideoUrl,
  onReleaseLiveVideoUrl,
  onPrefetchOriginal,
  onEnqueueOriginal,
  onRetryOriginal,
  getCachedAttachmentUrl,
  getPrefetchedDimensions,
  onDownloadAttachment,
  onReportLatestRead,
  getCachedUserAvatarUrl,
  onLoadUserAvatarUrl,
  onNotify,
}: ChatPaneProps) {
  const [draft, setDraft] = useState("");
  const [isDragOver, setIsDragOver] = useState(false);
  const [intakeError, setIntakeError] = useState<string | null>(null);
  const [galleryState, setGalleryState] = useState<GalleryState | null>(null);
  const [isLockedToBottom, setIsLockedToBottom] = useState(true);
  const [showScrollToBottom, setShowScrollToBottom] = useState(false);
  const [unseenCount, setUnseenCount] = useState(0);
  const [displayedUnseenCount, setDisplayedUnseenCount] = useState(0);
  const [windowLimit, setWindowLimit] = useState(CHAT_AUTO_FOLD_MESSAGE_WINDOW);
  const [plusMenuOpen, setPlusMenuOpen] = useState(false);
  const [inspectedMessageId, setInspectedMessageId] = useState<string | null>(null);
  const [inspectorAnchorRect, setInspectorAnchorRect] = useState<AnchorRect | null>(null);
  const [msgContextMenu, setMsgContextMenu] = useState<MessageContextMenuState | null>(null);
  const [senderContextMenu, setSenderContextMenu] = useState<SenderContextMenuState | null>(null);
  const [profilePopover, setProfilePopover] = useState<ProfilePopoverState | null>(null);
  const [mentionQueryState, setMentionQueryState] = useState<ActiveMentionQuery | null>(null);
  const [mentionActiveIdx, setMentionActiveIdx] = useState(0);
  const [mentionDismissedAt, setMentionDismissedAt] = useState<number | null>(null);
  const [editingMessage, setEditingMessage] = useState<EditingMessageState | null>(null);
  const [replyingMessage, setReplyingMessage] = useState<ReplyingMessageState | null>(null);
  const [reactionPicker, setReactionPicker] = useState<ReactionPickerState | null>(null);
  const [customEmojiDraft, setCustomEmojiDraft] = useState("");
  const [confirmDelete, setConfirmDelete] = useState<ConfirmDeleteState | null>(null);

  const paneRef = useRef<HTMLElement | null>(null);
  const dockRef = useRef<HTMLDivElement | null>(null);
  const scrollRef = useRef<HTMLDivElement | null>(null);
  const scrollContentRef = useRef<HTMLDivElement | null>(null);
  const composerRef = useRef<HTMLTextAreaElement | null>(null);
  const reactionPickerRef = useRef<HTMLDivElement | null>(null);
  const showScrollToBottomRef = useRef(false);
  showScrollToBottomRef.current = showScrollToBottom;
  const entriesCountRef = useRef(0);
  const activeViewKeyRef = useRef<string>("");
  const highlightTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);
  const highlightedElRef = useRef<HTMLElement | null>(null);
  const editingMessageRef = useRef<EditingMessageState | null>(null);
  editingMessageRef.current = editingMessage;
  const fileInputRef = useRef<HTMLInputElement | null>(null);
  const generalFileInputRef = useRef<HTMLInputElement | null>(null);
  const plusMenuRef = useRef<HTMLDivElement | null>(null);
  const msgContextMenuRef = useRef<HTMLDivElement | null>(null);
  const msgContextMenuBubbleRef = useRef<HTMLElement | null>(null);
  const senderContextMenuRef = useRef<HTMLDivElement | null>(null);
  const profilePopoverRef = useRef<HTMLDivElement | null>(null);
  const lastInspectorTriggerRef = useRef<HTMLElement | null>(null);
  const prevIsJoinedRef = useRef(false);
  const pinnedRef = useRef(true);
  const prevEntriesLenRef = useRef(0);
  const prevViewKeyRef = useRef<string | null>(null);
  const isJumpingRef = useRef(false);
  /** Until this time, being near the bottom does not pin: a scroll away has just begun. */
  const leavingBottomUntilRef = useRef(0);
  const jumpTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);
  const expandAnchorRef = useRef<number | null>(null);
  const dragDepthRef = useRef(0);
  const stackDraggingRef = useRef(false);
  const stackInteractionLockRef = useRef(false);
  const activeDragSwipeAllowedRef = useRef<boolean | null>(null);
  const swipeStartRef = useRef<{ x: number; y: number; active: boolean } | null>(null);
  const pendingSwipeOffsetRef = useRef(0);
  const appliedSwipeOffsetRef = useRef(0);
  const swipeRafRef = useRef<ReturnType<typeof createRafCoalescer> | null>(null);
  const blankDownRef = useRef<{ x: number; y: number; blank: boolean } | null>(null);
  const lastGalleryTriggerRef = useRef<HTMLElement | null>(null);
  const thumbnailFrameRegistryRef = useRef<ThumbnailFrameRegistry | null>(null);
  if (!thumbnailFrameRegistryRef.current) {
    thumbnailFrameRegistryRef.current = createThumbnailFrameRegistry({
      getViewportRect: () => {
        const winRect: RectLike | null =
          typeof window !== "undefined"
            ? { left: 0, top: 0, width: window.innerWidth, height: window.innerHeight }
            : null;
        const container = scrollRef.current;
        if (!container) return winRect;
        const r = container.getBoundingClientRect();
        const containerRect: RectLike = {
          left: r.left,
          top: r.top,
          width: r.width,
          height: r.height,
        };
        return clipRectToViewport(containerRect, winRect);
      },
    });
  }
  const resolveGalleryOriginFrame = useCallback(
    (attachmentId: string): ThumbnailFrameResult | null =>
      thumbnailFrameRegistryRef.current?.resolve(attachmentId) ?? null,
    [],
  );

  const locale = detectPreferredLocale();
  const selfIdentity = effectiveLocalIdentityFromState(state);
  const showGuestDmBanner = shouldShowGuestDirectMessageBanner(state);
  const mentionLabels = useMemo(() => getMentionLabels(locale), [locale]);
  const dmLabels = useMemo(() => getDirectMessageLabels(locale), [locale]);
  const editLabels = useMemo(() => getMessageEditLabels(locale), [locale]);
  const actionLabels = useMemo(() => getMessageActionsLabels(locale), [locale]);
  const ignoredSet = useMemo(() => new Set(state.ignoredIdentities), [state.ignoredIdentities]);

  const isDirectMode = state.activeDirectPeer !== null;
  const activeDirectPeer = state.activeDirectPeer;
  const activeChannel = state.channels.find((c) => c.id === state.selectedChannelId) ?? null;
  const activeChannelId = activeChannel?.id ?? state.joinedChannelId;
  const returnChannelName = activeChannel?.name ?? (activeChannelId ?? "channel");
  const isInVoiceChannel =
    state.connectionState.status === "connected" &&
    activeChannelId !== null &&
    state.joinedChannelId === activeChannelId;

  const liveDirectPeer = activeDirectPeer
    ? (state.participants.find((p) => p.identity === activeDirectPeer) ?? null)
    : null;
  const directConv = activeDirectPeer
    ? (state.directConversations.find((c) => c.peer_identity === activeDirectPeer) ?? null)
    : null;
  const activeDirectPeerName = activeDirectPeer
    ? preferredDisplayLabel({
        displayName:
          (!isInternalUserId(state.activeDirectPeerDisplayName)
            ? state.activeDirectPeerDisplayName
            : "") ||
          (!isInternalUserId(directConv?.peer_display_name)
            ? directConv?.peer_display_name
            : "") ||
          (!isInternalUserId(liveDirectPeer?.display_name)
            ? liveDirectPeer?.display_name
            : ""),
        userId: activeDirectPeer,
        isGuest: !isInternalUserId(activeDirectPeer),
      })
    : "";

  const viewKey = isDirectMode && activeDirectPeer ? `dm:${activeDirectPeer}` : (activeChannelId ?? "");
  activeViewKeyRef.current = viewKey;
  const canCompose = isDirectMode
    ? Boolean(state.serverConnected && activeDirectPeer)
    : isInVoiceChannel;
  const canAttach = isDirectMode
    ? Boolean(state.serverConnected && activeDirectPeer && (onUploadDirectImage || onUploadImage))
    : Boolean(isInVoiceChannel && activeChannelId && onUploadImage);

  // Strict timeline separation: DMs live exclusively in directMessagesByPeer.
  const entries = useMemo(
    () =>
      isDirectMode && activeDirectPeer
        ? (state.directMessagesByPeer[activeDirectPeer] ?? []).filter(
            (m) => m.senderId === selfIdentity || !ignoredSet.has(m.senderId),
          )
        : activeChannelId
          ? (state.messagesByChannel[activeChannelId] ?? [])
          : [],
    [
      isDirectMode,
      activeDirectPeer,
      activeChannelId,
      state.directMessagesByPeer,
      state.messagesByChannel,
      selfIdentity,
      ignoredSet,
    ],
  );
  entriesCountRef.current = entries.length;
  const messageById = useMemo<Record<string, ChatMessageEntry | undefined>>(() => {
    const map: Record<string, ChatMessageEntry | undefined> = {};
    for (const item of entries) {
      map[item.id] = item;
    }
    return map;
  }, [entries]);
  // While the reader is scrolled up, new messages widen the window instead of
  // sliding it, so the rows being read never drop off the top.
  const effectiveWindowLimit =
    prevViewKeyRef.current !== viewKey
      ? CHAT_AUTO_FOLD_MESSAGE_WINDOW
      : windowLimit +
        (pinnedRef.current ? 0 : Math.max(0, entries.length - prevEntriesLenRef.current));
  const { visible: visibleEntries, foldedCount } = useMemo(
    () => foldTimelineEntries(entries, effectiveWindowLimit),
    [entries, effectiveWindowLimit],
  );
  const groups = useMemo(
    () => groupChatMessages(visibleEntries, selfIdentity),
    [visibleEntries, selfIdentity],
  );
  const pendingScopeKey = isDirectMode && activeDirectPeer ? `dm:${activeDirectPeer}` : activeChannelId;
  const pendingAttachments = pendingScopeKey
    ? (state.pendingAttachmentsByChannel[pendingScopeKey] ?? [])
    : [];
  const inFlightUploads = hasInFlightPendingAttachments(pendingAttachments);
  const editingTargetEntry = editingMessage
    ? entries.find((m) => m.id === editingMessage.id)
    : undefined;
  const editingTargetHasAttachments = Boolean(
    editingTargetEntry?.attachmentIds && editingTargetEntry.attachmentIds.length > 0,
  );
  const canSend =
    canCompose &&
    (editingMessage
      ? draft.trim().length > 0 ||
        editingTargetHasAttachments ||
        isUnchangedMessageEdit(editingMessage.originalBody, draft)
      : canSendComposerDraft(draft, pendingAttachments));
  const latestEditableMessage = useMemo(
    () => resolveLatestEditableMessage(entries, selfIdentity),
    [entries, selfIdentity],
  );
  const hasEditCallback = isDirectMode ? Boolean(onEditDirectMessage) : Boolean(onEditMessage);
  const hasDeleteCallback = isDirectMode ? Boolean(onDeleteDirectMessage) : Boolean(onDeleteMessage);
  const hasReactionCallback = isDirectMode
    ? Boolean(onToggleDirectReaction)
    : Boolean(onToggleReaction);
  const canManageChannelMessages = Boolean(
    !isDirectMode && activeChannel?.my_permissions?.manage_messages,
  );
  const canReactInView = Boolean(canCompose && hasReactionCallback);
  const channelGalleryIds = useMemo(() => collectChannelGalleryAttachmentIds(entries), [entries]);
  const historySenderNames = useMemo(() => buildHistorySenderNames(entries), [entries]);
  const rawTypingEntries: TypingParticipantEntry[] = isDirectMode
    ? (activeDirectPeer ? (state.typingByDirectPeer?.[activeDirectPeer] ?? []) : [])
    : (() => {
        const typed = activeChannelId ? (state.typingByChannel?.[activeChannelId] ?? []) : [];
        if (typed.length > 0) return typed;
        const legacyNames =
          typingNames ??
          (activeChannelId ? (state.typingParticipantsByChannel?.[activeChannelId] ?? []) : []);
        return legacyNames
          .map((name) => name.trim())
          .filter((name) => name.length > 0 && name !== selfIdentity)
          .map((name) => ({
            identity: name,
            displayName: name,
            hasAvatar: false,
            updatedAt: "",
            expiresAtMs: Number.MAX_SAFE_INTEGER,
          }));
      })();
  const activeTypingParticipants = rawTypingEntries
    .filter(
      (entry) =>
        entry.identity.trim().length > 0 &&
        entry.identity !== selfIdentity &&
        !ignoredSet.has(entry.identity),
    )
    .map((entry) => ({
      ...entry,
      displayName: resolveTypingDisplayName({
        identity: entry.identity,
        payloadDisplayName: entry.displayName,
        socialAliases: state.socialAliasesByIdentity,
        presenceParticipants: state.participants,
        historySenderNames,
      }),
    }));
  const typingTargetId = isDirectMode
    ? activeDirectPeer
    : isInVoiceChannel
      ? activeChannelId
      : null;

  useEffect(() => {
    if (!state.serverConnected) {
      clearMessageTokenCache();
      clearRememberedImageSizes();
    }
  }, [state.serverConnected]);

  useEffect(() => {
    return () => {
      onComposerTypingStop?.("switch");
      if (highlightTimerRef.current !== null) {
        clearTimeout(highlightTimerRef.current);
        highlightTimerRef.current = null;
      }
      if (highlightedElRef.current) {
        highlightedElRef.current.classList.remove("edit-target-highlight", "reply-target-highlight");
        highlightedElRef.current = null;
      }
      setReplyingMessage(null);
      setReactionPicker(null);
      setConfirmDelete(null);
      if (editingMessageRef.current) {
        setEditingMessage(null);
        setDraft("");
        setMentionQueryState(null);
        setMentionDismissedAt(null);
        setMentionActiveIdx(0);
      }
    };
  }, [viewKey, onComposerTypingStop]);

  // Mention autocomplete candidates: ranked channel participants -> online -> history senders.
  // `@all` is strictly hidden in 1:1 DM mode.
  const mentionCandidatePool = useMemo(
    () =>
      buildMentionCandidates({
        participants: state.participants,
        activeChannelId: isDirectMode ? null : activeChannelId,
        historyEntries: entries,
        socialAliases: state.socialAliasesByIdentity,
        selfIdentity,
      }),
    [state.participants, isDirectMode, activeChannelId, entries, state.socialAliasesByIdentity, selfIdentity],
  );
  const mentionCandidates = useMemo(
    () =>
      mentionQueryState && mentionDismissedAt !== mentionQueryState.startIndex
        ? filterMentionCandidates({
            candidates: mentionCandidatePool,
            query: mentionQueryState.query,
            includeAll: !isDirectMode,
            selfIdentity,
            limit: 24,
            allLabel: mentionLabels.allLabel,
          })
        : [],
    [mentionQueryState, mentionDismissedAt, mentionCandidatePool, isDirectMode, selfIdentity, mentionLabels.allLabel],
  );
  const isMentionPopoverOpen = canCompose && mentionQueryState !== null && mentionCandidates.length > 0;
  const clampedMentionIdx =
    mentionCandidates.length > 0
      ? Math.max(0, Math.min(mentionCandidates.length - 1, mentionActiveIdx))
      : 0;

  const { edges: chatScrollEdges, updateScrollEdges: updateChatScrollEdges } = useScrollEdges(
    scrollRef,
    {
      hasContent: groups.length > 0,
      deps: [viewKey, entries.length, activeTypingParticipants.length, pendingAttachments.length],
    },
  );

  useEffect(() => {
    if (unseenCount > 0) {
      setDisplayedUnseenCount(unseenCount);
    }
  }, [unseenCount]);

  const recomputeScrollToBottom = useCallback(() => {
    const el = scrollRef.current;
    if (!el) return;
    const hasMessages = entriesCountRef.current > 0;
    const contentFitsInViewport = el.scrollHeight <= el.clientHeight + 1;
    const distance = computeScrollDistanceFromBottom({
      scrollHeight: el.scrollHeight,
      scrollTop: el.scrollTop,
      clientHeight: el.clientHeight,
    });
    if (distance <= CHAT_AUTO_SCROLL_THRESHOLD_PX || contentFitsInViewport || !hasMessages) {
      isJumpingRef.current = false;
    }
    const { locked, showButton } = resolveScrollToBottomState(distance, isJumpingRef.current, {
      currentlyShowing: showScrollToBottomRef.current,
      hasMessages,
      contentFitsInViewport,
    });
    pinnedRef.current = locked && performance.now() >= leavingBottomUntilRef.current;
    showScrollToBottomRef.current = showButton;
    setIsLockedToBottom((prev) => (prev === locked ? prev : locked));
    setShowScrollToBottom((prev) => (prev === showButton ? prev : showButton));
    if (locked) {
      setUnseenCount((prev) => (prev === 0 ? prev : 0));
    }
  }, []);

  // Anchor initial open & channel/DM switches to bottom before paint so there is zero scroll jump.
  useLayoutEffect(() => {
    const el = scrollRef.current;
    const viewChanged = prevViewKeyRef.current !== viewKey;
    prevViewKeyRef.current = viewKey;

    if (viewChanged) {
      prevEntriesLenRef.current = entries.length;
      pinnedRef.current = true;
      showScrollToBottomRef.current = false;
      setIsLockedToBottom(true);
      setShowScrollToBottom(false);
      setUnseenCount(0);
      setWindowLimit(CHAT_AUTO_FOLD_MESSAGE_WINDOW);
      isJumpingRef.current = false;
      expandAnchorRef.current = null;
      pendingSwipeOffsetRef.current = 0;
      appliedSwipeOffsetRef.current = 0;
      swipeRafRef.current?.cancel();
      swipeRafRef.current = null;
      if (el) {
        el.style.removeProperty("--swipe-offset-x");
        el.classList.remove("revealing-timestamps");
        el.scrollTop = el.scrollHeight;
      }
      updateChatScrollEdges();
      return;
    }

    const added = Math.max(0, entries.length - prevEntriesLenRef.current);
    prevEntriesLenRef.current = entries.length;

    if (expandAnchorRef.current !== null) {
      // Older messages were unfolded above: keep the row being read in place.
      if (el) el.scrollTop = el.scrollHeight - expandAnchorRef.current;
      expandAnchorRef.current = null;
      updateChatScrollEdges();
    }

    if (pinnedRef.current) {
      if (el) el.scrollTop = el.scrollHeight;
      if (unseenCount !== 0) setUnseenCount(0);
      updateChatScrollEdges();
    } else if (added > 0) {
      setUnseenCount((prev) => prev + added);
      setWindowLimit((prev) => prev + added);
    }
    recomputeScrollToBottom();
  }, [
    entries.length,
    viewKey,
    windowLimit,
    pendingAttachments.length,
    activeTypingParticipants.length,
    unseenCount,
    updateChatScrollEdges,
    recomputeScrollToBottom,
  ]);

  // Publish the composer height and scrollbar width so the timeline padding and the
  // jump button follow the expandable capsule, and the dock never covers the scrollbar.
  // Also keeps a pinned timeline at the bottom and re-evaluates auto-hide on resize/shrinkage.
  useLayoutEffect(() => {
    const pane = paneRef.current;
    const dock = dockRef.current;
    const el = scrollRef.current;
    if (!pane || !dock || !el) return;
    const sync = () => {
      pane.style.setProperty("--chat-dock-h", `${dock.offsetHeight}px`);
      pane.style.setProperty("--chat-scrollbar-w", `${el.offsetWidth - el.clientWidth}px`);
      if (pinnedRef.current && !isJumpingRef.current) {
        el.scrollTop = el.scrollHeight;
      }
      recomputeScrollToBottom();
      updateChatScrollEdges();
    };
    sync();
    if (typeof ResizeObserver === "undefined") return;
    const observer = new ResizeObserver(sync);
    observer.observe(dock);
    observer.observe(el);
    if (scrollContentRef.current) {
      observer.observe(scrollContentRef.current);
    }
    return () => observer.disconnect();
  }, [viewKey, groups.length > 0, updateChatScrollEdges, recomputeScrollToBottom]);

  // Fold older messages again once the reader has settled at the bottom.
  const isQuickLookOpen = galleryState !== null;
  useEffect(() => {
    if (
      !shouldScheduleAutoFold({
        isLockedToBottom,
        isQuickLookOpen,
        windowLimit,
        entryCount: entries.length,
      })
    ) {
      return;
    }
    const timer = setTimeout(
      () => setWindowLimit(CHAT_AUTO_FOLD_MESSAGE_WINDOW),
      CHAT_AUTO_FOLD_IDLE_DELAY_MS,
    );
    return () => clearTimeout(timer);
  }, [viewKey, isLockedToBottom, isQuickLookOpen, windowLimit, entries.length]);

  useEffect(() => {
    setIntakeError(null);
    setGalleryState(null);
    // Individual mounted image/stack cards unregister themselves by owner on unmount;
    // clearing the whole registry here would wipe newly mounted target-channel refs.
    setPlusMenuOpen(false);
    setInspectedMessageId(null);
    setInspectorAnchorRect(null);
    setMsgContextMenu(null);
    setSenderContextMenu(null);
    setProfilePopover(null);
    setReactionPicker(null);
    setConfirmDelete(null);
    setReplyingMessage(null);
    setMentionQueryState(null);
    setMentionActiveIdx(0);
    setMentionDismissedAt(null);
  }, [viewKey]);

  useEffect(() => {
    if (!reactionPicker) return;
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        e.preventDefault();
        e.stopPropagation();
        setReactionPicker(null);
      }
    };
    const onOutside = (e: MouseEvent) => {
      const target = e.target;
      if (target instanceof Node && reactionPickerRef.current?.contains(target)) return;
      setReactionPicker(null);
    };
    window.addEventListener("keydown", onKeyDown, true);
    window.addEventListener("mousedown", onOutside, true);
    return () => {
      window.removeEventListener("keydown", onKeyDown, true);
      window.removeEventListener("mousedown", onOutside, true);
    };
  }, [reactionPicker]);

  useEffect(() => {
    if (!confirmDelete) return;
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        e.preventDefault();
        e.stopPropagation();
        setConfirmDelete(null);
      }
    };
    window.addEventListener("keydown", onKeyDown, true);
    return () => {
      window.removeEventListener("keydown", onKeyDown, true);
    };
  }, [confirmDelete]);

  // Re-fire read-cursor report when joining an already-selected channel (false -> true).
  useEffect(() => {
    const wasJoined = prevIsJoinedRef.current;
    prevIsJoinedRef.current = isInVoiceChannel;
    if (!isDirectMode && !wasJoined && isInVoiceChannel && activeChannelId && onReportLatestRead) {
      onReportLatestRead(activeChannelId);
    }
  }, [isDirectMode, isInVoiceChannel, activeChannelId, onReportLatestRead]);

  useEffect(() => {
    if (!senderContextMenu) return;
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === "Escape") setSenderContextMenu(null);
    };
    const onOutside = (e: MouseEvent) => {
      const target = e.target;
      if (target instanceof Node && senderContextMenuRef.current?.contains(target)) return;
      setSenderContextMenu(null);
    };
    window.addEventListener("keydown", onKeyDown);
    window.addEventListener("mousedown", onOutside);
    return () => {
      window.removeEventListener("keydown", onKeyDown);
      window.removeEventListener("mousedown", onOutside);
    };
  }, [senderContextMenu]);

  useEffect(() => {
    if (!profilePopover) return;
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        e.preventDefault();
        e.stopPropagation();
        setProfilePopover(null);
      }
    };
    const onOutside = (e: MouseEvent) => {
      const target = e.target;
      if (target instanceof Node && profilePopoverRef.current?.contains(target)) return;
      setProfilePopover(null);
    };
    window.addEventListener("keydown", onKeyDown, true);
    window.addEventListener("mousedown", onOutside, true);
    return () => {
      window.removeEventListener("keydown", onKeyDown, true);
      window.removeEventListener("mousedown", onOutside, true);
    };
  }, [profilePopover]);

  useEffect(() => {
    if (!msgContextMenu) {
      msgContextMenuBubbleRef.current = null;
      return;
    }
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        setMsgContextMenu(null);
      }
    };
    const onOutside = (e: MouseEvent) => {
      const target = e.target;
      if (target instanceof Node && msgContextMenuRef.current?.contains(target)) {
        return;
      }
      setMsgContextMenu(null);
    };
    window.addEventListener("keydown", onKeyDown);
    window.addEventListener("mousedown", onOutside);
    return () => {
      window.removeEventListener("keydown", onKeyDown);
      window.removeEventListener("mousedown", onOutside);
    };
  }, [msgContextMenu]);

  useEffect(() => {
    if (!plusMenuOpen) return;
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        setPlusMenuOpen(false);
      }
    };
    const onOutside = (e: MouseEvent) => {
      const target = e.target;
      if (target instanceof Node && plusMenuRef.current?.contains(target)) {
        return;
      }
      setPlusMenuOpen(false);
    };
    window.addEventListener("keydown", onKeyDown);
    window.addEventListener("mousedown", onOutside);
    window.addEventListener("click", onOutside);
    return () => {
      window.removeEventListener("keydown", onKeyDown);
      window.removeEventListener("mousedown", onOutside);
      window.removeEventListener("click", onOutside);
    };
  }, [plusMenuOpen]);

  const applySwipeOffsetToDom = useCallback((nextOffset: number) => {
    const el = scrollRef.current;
    if (!el) return;
    if (appliedSwipeOffsetRef.current === nextOffset) return;
    appliedSwipeOffsetRef.current = nextOffset;
    if (nextOffset < 0) {
      el.classList.add("revealing-timestamps");
      el.style.setProperty("--swipe-offset-x", `${nextOffset}px`);
    } else {
      el.style.removeProperty("--swipe-offset-x");
      el.classList.remove("revealing-timestamps");
    }
  }, []);

  const scheduleSwipeOffset = useCallback(
    (nextOffset: number) => {
      pendingSwipeOffsetRef.current = nextOffset;
      if (!swipeRafRef.current) {
        swipeRafRef.current = createRafCoalescer(() => {
          applySwipeOffsetToDom(pendingSwipeOffsetRef.current);
        });
      }
      swipeRafRef.current.schedule();
    },
    [applySwipeOffsetToDom],
  );

  const resetSwipeOffset = useCallback(() => {
    swipeRafRef.current?.cancel();
    swipeRafRef.current = null;
    pendingSwipeOffsetRef.current = 0;
    applySwipeOffsetToDom(0);
  }, [applySwipeOffsetToDom]);

  useEffect(() => {
    const el = scrollRef.current;
    if (!el) return;
    const scrollCoalescer = createRafCoalescer(() => {
      recomputeScrollToBottom();
    });
    const onScroll = () => scrollCoalescer.schedule();
    // Any reader input takes over from a running jump-to-latest animation.
    const onUserInput = () => {
      if (!isJumpingRef.current) return;
      isJumpingRef.current = false;
      scrollCoalescer.schedule();
    };
    const onScrollEnd = () => {
      if (isJumpingRef.current) {
        isJumpingRef.current = false;
        el.scrollTop = el.scrollHeight;
      }
      recomputeScrollToBottom();
    };
    const inputEvents = ["wheel", "touchstart", "pointerdown", "keydown"] as const;
    el.addEventListener("scroll", onScroll, PASSIVE_SCROLL_LISTENER_OPTIONS);
    el.addEventListener("scrollend", onScrollEnd);
    for (const name of inputEvents) {
      el.addEventListener(name, onUserInput, PASSIVE_SCROLL_LISTENER_OPTIONS);
    }
    return () => {
      el.removeEventListener("scroll", onScroll);
      el.removeEventListener("scrollend", onScrollEnd);
      for (const name of inputEvents) {
        el.removeEventListener(name, onUserInput);
      }
      if (jumpTimerRef.current !== null) {
        clearTimeout(jumpTimerRef.current);
        jumpTimerRef.current = null;
      }
      scrollCoalescer.cancel();
      swipeRafRef.current?.cancel();
      swipeRafRef.current = null;
    };
  }, [viewKey, recomputeScrollToBottom]);

  const scrollToBottom = useCallback(() => {
    const el = scrollRef.current;
    if (!el) return;
    const reduced =
      typeof window !== "undefined" &&
      typeof window.matchMedia === "function" &&
      window.matchMedia("(prefers-reduced-motion: reduce)").matches;
    if (typeof el.scrollTo === "function" && !reduced) {
      isJumpingRef.current = true;
      if (jumpTimerRef.current !== null) clearTimeout(jumpTimerRef.current);
      // Fallback for browsers without `scrollend`.
      jumpTimerRef.current = setTimeout(() => {
        jumpTimerRef.current = null;
        if (!isJumpingRef.current) return;
        isJumpingRef.current = false;
        el.scrollTop = el.scrollHeight;
        recomputeScrollToBottom();
      }, 1500);
      el.scrollTo({ top: el.scrollHeight, behavior: "smooth" });
    } else {
      isJumpingRef.current = false;
      el.scrollTop = el.scrollHeight;
    }
    pinnedRef.current = true;
    showScrollToBottomRef.current = false;
    setIsLockedToBottom(true);
    setShowScrollToBottom(false);
    setUnseenCount(0);
  }, [recomputeScrollToBottom]);

  const showEarlierMessages = useCallback(() => {
    const el = scrollRef.current;
    expandAnchorRef.current = el ? el.scrollHeight - el.scrollTop : null;
    pinnedRef.current = false;
    setIsLockedToBottom(false);
    setWindowLimit((prev) => prev + CHAT_AUTO_FOLD_MESSAGE_WINDOW);
  }, []);

  const intakeFiles = useCallback(
    (files: readonly File[]) => {
      if (!files.length) return;
      if (!canAttach) {
        setIntakeError(
          isDirectMode
            ? "Join a channel first to attach images in direct messages."
            : "Join the channel before attaching images.",
        );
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
        if (isDirectMode && activeDirectPeer && onUploadDirectImage) {
          onUploadDirectImage(activeDirectPeer, file, safeName);
        } else if (activeChannelId && onUploadImage) {
          onUploadImage(activeChannelId, file, safeName);
        }
      }

      if (errors.length > 0) {
        const message = errors[0];
        setIntakeError(message);
        onNotify?.("error", "Attachment skipped", message);
      } else {
        setIntakeError(null);
      }
    },
    [
      activeChannelId,
      activeDirectPeer,
      canAttach,
      isDirectMode,
      onNotify,
      onUploadDirectImage,
      onUploadImage,
      pendingAttachments.length,
    ],
  );

  const handleFileChange = (e: Event) => {
    const input = e.currentTarget as HTMLInputElement;
    const files = input.files ? Array.from(input.files) : [];
    input.value = "";
    intakeFiles(files);
  };

  const handleGeneralFileChange = (e: Event) => {
    const input = e.currentTarget as HTMLInputElement;
    const files = input.files ? Array.from(input.files) : [];
    input.value = "";
    if (!files.length) return;
    const validation = validateSendFileSelection(files);
    if (validation.supportedImages.length > 0) {
      intakeFiles(validation.supportedImages);
    }
    if (validation.errorMessage) {
      setIntakeError(validation.errorMessage);
      onNotify?.("error", "Unsupported file type", validation.errorMessage);
    }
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
    if (canAttach) {
      setIsDragOver(true);
    }
  };

  const handleDragOver = (e: DragEvent) => {
    if (!hasDraggedFiles(e.dataTransfer)) return;
    e.preventDefault();
    if (e.dataTransfer) {
      e.dataTransfer.dropEffect = canAttach ? "copy" : "none";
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

  const syncMentionQuery = (nextText: string, cursorPos: number | null) => {
    const pos = cursorPos ?? nextText.length;
    const active = extractActiveMentionQuery(nextText, pos);
    if (!active) {
      setMentionQueryState(null);
      setMentionDismissedAt(null);
      setMentionActiveIdx(0);
      return;
    }
    if (mentionDismissedAt !== null && mentionDismissedAt !== active.startIndex) {
      setMentionDismissedAt(null);
    }
    setMentionQueryState((prev) => {
      if (prev?.startIndex !== active.startIndex || prev?.query !== active.query) {
        setMentionActiveIdx(0);
      }
      return active;
    });
  };

  const applyMentionCandidate = (candidate: MentionCandidate) => {
    if (!mentionQueryState) return;
    const tokenText = candidate.kind === "all" ? "@all" : `@${candidate.identity}`;
    const before = draft.slice(0, mentionQueryState.startIndex);
    const after = draft.slice(mentionQueryState.endIndex);
    const needsSpace = after.length === 0 || !/^\s/.test(after);
    const inserted = `${tokenText}${needsSpace ? " " : ""}`;
    const nextDraft = `${before}${inserted}${after}`;
    const nextCaret = before.length + inserted.length;
    setDraft(nextDraft);
    onComposerTypingActivity?.(nextDraft, isDirectMode, typingTargetId);
    setMentionQueryState(null);
    setMentionDismissedAt(null);
    setMentionActiveIdx(0);
    requestAnimationFrame(() => {
      const el = composerRef.current;
      if (el) {
        el.focus({ preventScroll: true });
        try {
          el.setSelectionRange(nextCaret, nextCaret);
        } catch {
          // Ignore selection errors in test doubles.
        }
      }
    });
  };

  const clearEditTargetHighlight = useCallback(() => {
    if (highlightTimerRef.current !== null) {
      clearTimeout(highlightTimerRef.current);
      highlightTimerRef.current = null;
    }
    if (highlightedElRef.current) {
      highlightedElRef.current.classList.remove("edit-target-highlight", "reply-target-highlight");
      highlightedElRef.current = null;
    }
  }, []);

  const flashTargetMessage = useCallback(
    (
      messageId: string,
      highlightClass: "edit-target-highlight" | "reply-target-highlight",
      afterUnfold = false,
    ) => {
      clearEditTargetHighlight();
      const container = scrollRef.current;
      if (!container) return;
      const escaped =
        typeof CSS !== "undefined" && typeof CSS.escape === "function"
          ? CSS.escape(messageId)
          : messageId.replace(/["\\]/g, "\\$&");
      const target = container.querySelector(`[data-message-id="${escaped}"]`) as HTMLElement | null;
      if (!target) {
        // The message can be folded away: show it first, then try once more.
        const index = entries.findIndex((entry) => entry.id === messageId);
        if (index < 0 || afterUnfold) {
          if (highlightClass === "reply-target-highlight") {
            setIntakeError(actionLabels.originalUnavailableText);
          }
          return;
        }
        setWindowLimit((prev) => Math.max(prev, entries.length - index));
        requestAnimationFrame(() => flashTargetRef.current(messageId, highlightClass, true));
        return;
      }
      // The edit/reply banner resizes the dock, which would pull a pinned timeline back
      // to the bottom and cancel this scroll.
      if (
        centeringLeavesBottom(
          target.getBoundingClientRect(),
          container.getBoundingClientRect(),
          container.scrollTop,
        )
      ) {
        isJumpingRef.current = false;
        pinnedRef.current = false;
        leavingBottomUntilRef.current = performance.now() + 300;
      }
      const prefersReducedMotion =
        typeof window !== "undefined" &&
        typeof window.matchMedia === "function" &&
        window.matchMedia("(prefers-reduced-motion: reduce)").matches;
      try {
        target.scrollIntoView?.({
          block: "center",
          behavior: prefersReducedMotion ? "auto" : "smooth",
        });
      } catch {
        // Ignore scrollIntoView errors in minimal environments.
      }
      target.classList.add(highlightClass);
      highlightedElRef.current = target;
      highlightTimerRef.current = setTimeout(() => {
        highlightTimerRef.current = null;
        if (highlightedElRef.current === target) {
          target.classList.remove(highlightClass);
          highlightedElRef.current = null;
        }
      }, MESSAGE_EDIT_UI_STYLE.highlightDurationMs);
    },
    [actionLabels.originalUnavailableText, clearEditTargetHighlight, entries],
  );
  const flashTargetRef = useRef(flashTargetMessage);
  flashTargetRef.current = flashTargetMessage;

  const flashEditTargetMessage = useCallback(
    (messageId: string) => flashTargetMessage(messageId, "edit-target-highlight"),
    [flashTargetMessage],
  );

  const handleJumpToMessage = useCallback(
    (messageId: string) => {
      const targetEntry = entries.find((m) => m.id === messageId);
      if (!targetEntry) {
        setIntakeError(actionLabels.originalUnavailableText);
        return;
      }
      if (targetEntry.deletedAt) {
        setIntakeError(actionLabels.originalDeletedText);
        return;
      }
      flashTargetMessage(messageId, "reply-target-highlight");
    },
    [
      actionLabels.originalDeletedText,
      actionLabels.originalUnavailableText,
      entries,
      flashTargetMessage,
    ],
  );

  const focusComposerAtEnd = useCallback((textLength: number) => {
    const el = composerRef.current;
    if (el) {
      el.focus({ preventScroll: true });
      try {
        el.setSelectionRange(textLength, textLength);
      } catch {
        // Ignore selection errors in test doubles.
      }
    }
    if (typeof requestAnimationFrame === "function") {
      requestAnimationFrame(() => {
        const current = composerRef.current;
        if (!current) return;
        current.focus({ preventScroll: true });
        try {
          current.setSelectionRange(textLength, textLength);
        } catch {
          // Ignore selection errors in test doubles.
        }
      });
    }
  }, []);

  const startEditingMessage = useCallback(
    (entry: ChatMessageEntry) => {
      const targetId = isDirectMode ? activeDirectPeer : activeChannelId;
      if (!targetId) return;
      if (!isMessageEditableByUser(entry, selfIdentity)) return;
      const canEdit = isDirectMode ? Boolean(onEditDirectMessage) : Boolean(onEditMessage);
      if (!canEdit) return;
      setMsgContextMenu(null);
      setSenderContextMenu(null);
      setPlusMenuOpen(false);
      setReactionPicker(null);
      setReplyingMessage(null);
      setMentionQueryState(null);
      setMentionDismissedAt(null);
      setMentionActiveIdx(0);
      setEditingMessage({
        id: entry.id,
        originalBody: entry.body,
        isDirect: isDirectMode,
        targetId,
      });
      setDraft(entry.body);
      flashEditTargetMessage(entry.id);
      focusComposerAtEnd(entry.body.length);
    },
    [
      isDirectMode,
      activeDirectPeer,
      activeChannelId,
      selfIdentity,
      onEditDirectMessage,
      onEditMessage,
      flashEditTargetMessage,
      focusComposerAtEnd,
    ],
  );

  const startReplyingToMessage = useCallback(
    (entry: ChatMessageEntry) => {
      const targetId = isDirectMode ? activeDirectPeer : activeChannelId;
      if (!targetId || entry.deletedAt || entry.status !== "sent") return;
      const preview =
        entry.body.trim() ||
        (entry.attachmentIds?.length
          ? `[${entry.attachmentIds.length > 1 ? `${entry.attachmentIds.length} images` : "Image"}]`
          : "");
      setMsgContextMenu(null);
      setSenderContextMenu(null);
      setReactionPicker(null);
      setPlusMenuOpen(false);
      if (editingMessageRef.current) {
        setEditingMessage(null);
        setDraft("");
      }
      setReplyingMessage({
        id: entry.id,
        senderName: entry.senderName,
        preview,
        isDirect: isDirectMode,
        targetId,
      });
      focusComposerAtEnd(draft.length);
    },
    [activeChannelId, activeDirectPeer, draft.length, focusComposerAtEnd, isDirectMode],
  );

  const cancelReplying = useCallback(
    (keepFocus = true) => {
      setReplyingMessage(null);
      if (keepFocus) {
        composerRef.current?.focus({ preventScroll: true });
      }
    },
    [],
  );

  const handleToggleMessageReaction = useCallback(
    (messageId: string, emoji: string) => {
      const trimmedEmoji = emoji.trim();
      if (!isValidReactionEmoji(trimmedEmoji)) return;
      if (isDirectMode && activeDirectPeer && onToggleDirectReaction) {
        void onToggleDirectReaction(activeDirectPeer, messageId, trimmedEmoji);
      } else if (!isDirectMode && activeChannelId && onToggleReaction) {
        void onToggleReaction(activeChannelId, messageId, trimmedEmoji);
      }
    },
    [
      activeChannelId,
      activeDirectPeer,
      isDirectMode,
      onToggleDirectReaction,
      onToggleReaction,
    ],
  );

  const openReactionPickerForMessage = useCallback((messageId: string, anchorRect: AnchorRect) => {
    setMsgContextMenu(null);
    setCustomEmojiDraft("");
    const vw = typeof window !== "undefined" ? window.innerWidth : 1024;
    const vh = typeof window !== "undefined" ? window.innerHeight : 768;
    const pos = clampContextMenuPosition(anchorRect.left, anchorRect.bottom + 6, 256, 210, vw, vh);
    setReactionPicker({
      messageId,
      x: pos.left,
      y: pos.top,
    });
  }, []);

  const requestDeleteMessage = useCallback(
    (entry: ChatMessageEntry) => {
      const targetId = isDirectMode ? activeDirectPeer : activeChannelId;
      if (!targetId) return;
      if (
        !isMessageDeletableByUser(entry, selfIdentity, {
          isDirectMode,
          canManageChannelMessages,
        })
      ) {
        return;
      }
      setMsgContextMenu(null);
      setConfirmDelete({
        messageId: entry.id,
        isDirect: isDirectMode,
        targetId,
      });
    },
    [
      activeChannelId,
      activeDirectPeer,
      canManageChannelMessages,
      isDirectMode,
      selfIdentity,
    ],
  );

  const confirmDeleteAction = useCallback(() => {
    if (!confirmDelete) return;
    const target = confirmDelete;
    setConfirmDelete(null);
    if (editingMessageRef.current?.id === target.messageId) {
      setEditingMessage(null);
      setDraft("");
    }
    if (replyingMessage?.id === target.messageId) {
      setReplyingMessage(null);
    }
    if (target.isDirect && onDeleteDirectMessage) {
      void onDeleteDirectMessage(target.targetId, target.messageId);
    } else if (!target.isDirect && onDeleteMessage) {
      void onDeleteMessage(target.targetId, target.messageId);
    }
  }, [confirmDelete, onDeleteDirectMessage, onDeleteMessage, replyingMessage?.id]);

  const cancelEditing = useCallback(
    (keepFocus = true) => {
      setEditingMessage(null);
      setDraft("");
      setMentionQueryState(null);
      setMentionDismissedAt(null);
      setMentionActiveIdx(0);
      clearEditTargetHighlight();
      if (keepFocus) {
        const el = composerRef.current;
        if (el) {
          el.focus({ preventScroll: true });
          try {
            el.setSelectionRange(0, 0);
          } catch {
            // Ignore selection errors in test doubles.
          }
        }
        if (typeof requestAnimationFrame === "function") {
          requestAnimationFrame(() => {
            composerRef.current?.focus({ preventScroll: true });
          });
        }
      }
    },
    [clearEditTargetHighlight],
  );

  const submitDraft = () => {
    if (!canSend) return;
    const text = draft.trim();
    if (editingMessage) {
      const snapshot = editingMessage;
      const submittedDraft = draft;
      const expectedViewKey = viewKey;
      if (isUnchangedMessageEdit(snapshot.originalBody, draft)) {
        cancelEditing(true);
        return;
      }
      const targetHasAttachments = Boolean(
        entries.find((m) => m.id === snapshot.id)?.attachmentIds?.length,
      );
      if (!text && !targetHasAttachments) {
        return;
      }
      const knownIds = mentionCandidatePool.map((c) => c.identity);
      const extracted = extractMentionsFromBody(text, knownIds, snapshot.isDirect);
      setEditingMessage(null);
      setDraft("");
      setMentionQueryState(null);
      setMentionDismissedAt(null);
      setMentionActiveIdx(0);
      setIntakeError(null);
      clearEditTargetHighlight();
      focusComposerAtEnd(0);

      const editPromise =
        snapshot.isDirect && onEditDirectMessage
          ? onEditDirectMessage(snapshot.targetId, snapshot.id, text, extracted.mentionIdentities)
          : !snapshot.isDirect && onEditMessage
            ? onEditMessage(snapshot.targetId, snapshot.id, text, extracted)
            : null;
      if (editPromise) {
        void editPromise.then((res) => {
          if (
            res &&
            !res.ok &&
            !res.deleted &&
            activeViewKeyRef.current === expectedViewKey &&
            editingMessageRef.current === null
          ) {
            setEditingMessage(snapshot);
            setDraft(submittedDraft);
            focusComposerAtEnd(submittedDraft.length);
          }
        });
      }
      return;
    }

    onComposerTypingStop?.("send");
    const knownIds = mentionCandidatePool.map((c) => c.identity);
    const extracted = extractMentionsFromBody(text, knownIds, isDirectMode);
    const replyId = replyingMessage?.id;
    if (isDirectMode && activeDirectPeer && onSendDirectMessage) {
      onSendDirectMessage(activeDirectPeer, text, undefined, extracted.mentionIdentities, replyId);
    } else {
      onSendMessage(text, undefined, extracted, replyId);
    }
    setDraft("");
    setReplyingMessage(null);
    setMentionQueryState(null);
    setMentionDismissedAt(null);
    setMentionActiveIdx(0);
    setIntakeError(null);
    pinnedRef.current = true;
    showScrollToBottomRef.current = false;
    setIsLockedToBottom(true);
    setShowScrollToBottom(false);
    setUnseenCount(0);
  };

  const handleOpenGallery = useCallback(
    (payload: PhotoOpenPayload) => {
      lastGalleryTriggerRef.current = payload.triggerElement;
      const activeState =
        state.originalDownloadStatesById[payload.attachmentId] ??
        (() => {
          const cached = getCachedAttachmentUrl?.(payload.attachmentId, "original");
          return cached
            ? ({ status: "ready", objectUrl: cached } as const)
            : IDLE_ORIGINAL_DOWNLOAD_STATE;
        })();
      const gate = evaluateQuickLookOpenGate(activeState);
      if (gate.kind !== "allowed") {
        if (gate.kind === "retry_required") {
          onRetryOriginal?.(payload.attachmentId);
        } else if (gate.kind === "blocked_not_ready") {
          onEnqueueOriginal?.(payload.attachmentId);
        }
        return;
      }

      const candidateIds =
        payload.groupIds && payload.groupIds.length > 0
          ? payload.groupIds
          : channelGalleryIds.length > 0
            ? channelGalleryIds
            : [payload.attachmentId];
      // Include active ready image plus already-cached siblings immediately without
      // blocking on unready siblings.
      const readyIds: string[] = [];
      const seen = new Set<string>();
      for (const id of candidateIds) {
        if (seen.has(id)) continue;
        const isTarget = id === payload.attachmentId;
        const isReady =
          state.originalDownloadStatesById[id]?.status === "ready" ||
          Boolean(getCachedAttachmentUrl?.(id, "original"));
        if (isTarget || isReady) {
          seen.add(id);
          readyIds.push(id);
        }
      }
      if (!seen.has(payload.attachmentId)) {
        readyIds.unshift(payload.attachmentId);
      }
      const idx = Math.max(0, readyIds.indexOf(payload.attachmentId));
      const liveFrame = thumbnailFrameRegistryRef.current?.resolve(payload.attachmentId) ?? null;
      setGalleryState({
        attachmentIds: readyIds,
        initialIndex: idx,
        originRect: liveFrame?.rect ?? payload.originRect,
        originFillsBounds: liveFrame?.fillsBounds ?? (payload.fillsBounds ?? false),
      });
    },
    [
      channelGalleryIds,
      getCachedAttachmentUrl,
      onEnqueueOriginal,
      onRetryOriginal,
      state.originalDownloadStatesById,
    ],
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

  const handleStackDragChange = useCallback(
    (dragging: boolean) => {
      stackDraggingRef.current = dragging;
      if (dragging) {
        swipeStartRef.current = null;
        resetSwipeOffset();
      }
    },
    [resetSwipeOffset],
  );

  const handleStackInteractionLockChange = useCallback(
    (locked: boolean) => {
      stackInteractionLockRef.current = locked;
      if (locked) {
        swipeStartRef.current = null;
        resetSwipeOffset();
      }
    },
    [resetSwipeOffset],
  );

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
    if (e.pointerType !== "touch" && e.pointerType !== "pen") {
      activeDragSwipeAllowedRef.current = false;
      swipeStartRef.current = null;
      return;
    }
    const startedInPhotoStack =
      e.target instanceof Element && e.target.closest(".chat-photo-stack") !== null;
    const hasActiveTextSelection =
      typeof window !== "undefined" && (window.getSelection()?.toString().length ?? 0) > 0;
    const allowed = shouldAllowTimelineSwipeStart({
      isStackDragging: stackDraggingRef.current,
      isStackInteractionLocked: stackInteractionLockRef.current,
      startedInPhotoStack,
      hasActiveTextSelection,
    });
    activeDragSwipeAllowedRef.current = allowed;
    if (!allowed) {
      swipeStartRef.current = null;
      return;
    }
    swipeStartRef.current = { x: e.clientX, y: e.clientY, active: false };
  };

  const handleScrollPointerMove = (e: PointerEvent) => {
    if (activeDragSwipeAllowedRef.current !== true) return;
    const swipe = swipeStartRef.current;
    if (!swipe) return;
    if (typeof window !== "undefined" && (window.getSelection()?.toString().length ?? 0) > 0) {
      activeDragSwipeAllowedRef.current = false;
      swipeStartRef.current = null;
      if (appliedSwipeOffsetRef.current !== 0 || pendingSwipeOffsetRef.current !== 0) {
        resetSwipeOffset();
      }
      return;
    }
    const dx = e.clientX - swipe.x;
    const dy = e.clientY - swipe.y;
    if (
      swipe.active ||
      shouldTrackTimestampSwipe(dx, dy, stackDraggingRef.current, stackInteractionLockRef.current)
    ) {
      swipe.active = true;
      scheduleSwipeOffset(clampTimestampSwipeOffset(dx));
    }
  };

  const handleScrollPointerEnd = () => {
    activeDragSwipeAllowedRef.current = null;
    swipeStartRef.current = null;
    if (appliedSwipeOffsetRef.current !== 0 || pendingSwipeOffsetRef.current !== 0) {
      resetSwipeOffset();
    }
  };

  const activeStreams = useMemo(
    () =>
      !isDirectMode && activeChannelId
        ? getActiveLiveStreams(state.liveStreamsByChannel[activeChannelId])
        : [],
    [isDirectMode, activeChannelId, state.liveStreamsByChannel],
  );
  const showInlineSend = shouldShowInlineSendButton(draft, pendingAttachments.length);
  const canGoLiveHere =
    !isDirectMode &&
    isInVoiceChannel &&
    activeChannel?.allow_screen_share !== false &&
    Boolean(onOpenGoLive);
  const pasteHint = formatPasteHint();
  const receiptLabels = useMemo(() => getReadReceiptLabels(locale), [locale]);
  const channelReadCursors = useMemo(
    () => (!isDirectMode && activeChannelId ? (state.readCursorsByChannel[activeChannelId] ?? []) : []),
    [isDirectMode, activeChannelId, state.readCursorsByChannel],
  );
  const channelParticipants = useMemo(
    () =>
      !isDirectMode && activeChannelId
        ? state.participants.filter((p) => p.channel_id === activeChannelId)
        : [],
    [isDirectMode, activeChannelId, state.participants],
  );
  const displayNameByIdentity = useMemo<Record<string, string>>(() => {
    const map: Record<string, string> = { ...historySenderNames };
    for (const p of state.participants) {
      if (p.display_name && !isInternalUserId(p.display_name)) {
        map[p.identity] = p.display_name;
      }
    }
    for (const c of state.directConversations) {
      if (c.peer_display_name && !isInternalUserId(c.peer_display_name)) {
        map[c.peer_identity] = c.peer_display_name;
      }
    }
    if (state.socialAliasesByIdentity) {
      for (const [id, alias] of Object.entries(state.socialAliasesByIdentity)) {
        if (alias.trim()) map[id] = alias.trim();
      }
    }
    const selfDisplayCandidate =
      (!isInternalUserId(state.accountSummary?.display_name)
        ? state.accountSummary?.display_name?.trim()
        : "") ||
      (!isInternalUserId(state.displayName) ? state.displayName.trim() : "");
    if (selfIdentity && selfDisplayCandidate) {
      map[selfIdentity] = selfDisplayCandidate;
    }
    return map;
  }, [
    historySenderNames,
    state.participants,
    state.directConversations,
    state.socialAliasesByIdentity,
    selfIdentity,
    state.accountSummary?.display_name,
    state.displayName,
  ]);
  const presenceAvatarUrlByIdentity = useMemo<Record<string, string | undefined>>(() => {
    const map: Record<string, string | undefined> = {};
    for (const participant of state.participants) {
      if (participant.avatar_url) {
        map[participant.identity] = participant.avatar_url;
      }
    }
    return map;
  }, [state.participants]);
  const watermarksByMessageId = useMemo(
    () =>
      isDirectMode
        ? {}
        : computeWatermarkReadersByMessage({
            entries,
            cursors: channelReadCursors,
            excludingIdentity: selfIdentity,
            socialAliases: state.socialAliasesByIdentity,
            presenceParticipants: state.participants,
            historySenderNames,
          }),
    [
      isDirectMode,
      entries,
      channelReadCursors,
      selfIdentity,
      state.socialAliasesByIdentity,
      state.participants,
      historySenderNames,
    ],
  );

  const handleMsgContextMenuOpen = useCallback(
    (menuState: MessageContextMenuState, trigger: HTMLElement) => {
      lastInspectorTriggerRef.current = trigger;
      msgContextMenuBubbleRef.current = trigger;
      setReactionPicker(null);
      setMsgContextMenu(menuState);
    },
    [],
  );

  const handlePhotoContextMenuOpen = useCallback(
    (request: PhotoContextMenuRequest) => {
      const messageId = request.messageId;
      if (!messageId) return;
      const target = request.triggerEl ?? (request.event.currentTarget as HTMLElement | null);
      const rect = target?.getBoundingClientRect();
      const vw = typeof window !== "undefined" ? window.innerWidth : 1024;
      const vh = typeof window !== "undefined" ? window.innerHeight : 768;
      const estHeight = request.layoutToggle ? 360 : 320;
      const pos = clampContextMenuPosition(
        request.event.clientX,
        request.event.clientY,
        244,
        estHeight,
        vw,
        vh,
      );
      if (target) {
        lastInspectorTriggerRef.current = target;
        msgContextMenuBubbleRef.current = target;
      }
      setReactionPicker(null);
      setMsgContextMenu({
        messageId,
        x: pos.left,
        y: pos.top,
        anchorRect: rect
          ? { top: rect.top, left: rect.left, bottom: rect.bottom, right: rect.right }
          : {
              top: request.event.clientY,
              left: request.event.clientX,
              bottom: request.event.clientY,
              right: request.event.clientX,
            },
        selectedText: "",
        photo: {
          attachmentId: request.attachmentId,
          isExpired: request.isExpired,
          canCopyImage: request.canCopyImage,
          canOpenQuickLook: request.canOpenQuickLook,
          layoutToggle: request.layoutToggle,
          onCopyImage: request.onCopyImage,
          onOpenQuickLook: request.onOpenQuickLook,
          onToggleLayout: request.onToggleLayout,
        },
      });
    },
    [],
  );

  const handleRetryMessage = useCallback(
    (entry: ChatMessageEntry) => {
      if (isDirectMode && activeDirectPeer && onSendDirectMessage) {
        onSendDirectMessage(
          activeDirectPeer,
          entry.body,
          entry.id,
          entry.mentionIdentities,
        );
      } else {
        onSendMessage(entry.body, entry.id, {
          mentionIdentities: entry.mentionIdentities,
          mentionAll: entry.mentionAll,
        });
      }
    },
    [isDirectMode, activeDirectPeer, onSendDirectMessage, onSendMessage],
  );

  const retentionSeconds =
    state.serverInfo?.retention_policy?.attachment_retention_seconds ?? null;
  const isVoiceCallActive =
    state.connectionState.status === "connected" || state.joinedChannelId !== null;

  const openReaderInspector = useCallback((messageId: string, anchorEl: HTMLElement | null) => {
    setMsgContextMenu(null);
    if (anchorEl) {
      lastInspectorTriggerRef.current = anchorEl;
      const r = anchorEl.getBoundingClientRect();
      setInspectorAnchorRect({ top: r.top, left: r.left, bottom: r.bottom, right: r.right });
    }
    setInspectedMessageId(messageId);
  }, []);

  const closeReaderInspector = useCallback(() => {
    setInspectedMessageId(null);
    setInspectorAnchorRect(null);
    const trigger = lastInspectorTriggerRef.current;
    if (trigger && trigger.isConnected) {
      trigger.focus({ preventScroll: true });
    }
  }, []);

  const inspectedEntry: ChatMessageEntry | null = inspectedMessageId
    ? (entries.find((e) => e.id === inspectedMessageId) ?? null)
    : null;
  const inspectedDmPeerId = inspectedEntry
    ? inspectedEntry.senderId === selfIdentity
      ? (inspectedEntry.recipientIdentity ?? "")
      : inspectedEntry.senderId
    : "";
  const inspectedModel = inspectedEntry
    ? buildReaderInspectorModel({
        entry: inspectedEntry,
        channelReadCursors,
        directPeerReceipt:
          inspectedEntry.variant === "pm" && inspectedDmPeerId
            ? state.directPeerReceiptsByPeer[inspectedDmPeerId]
            : null,
        channelParticipants,
        presenceParticipants: state.participants,
        localIdentity: selfIdentity,
        socialAliases: state.socialAliasesByIdentity,
        historySenderNames,
      })
    : null;

  return (
    <section
      ref={paneRef}
      class={`chat-pane${isDirectMode ? " is-direct-mode" : ""}${isDragOver ? " drag-over" : ""}${pendingAttachments.length > 0 ? " has-pending" : ""}${intakeError ? " has-intake-error" : ""}`}
      aria-label={isDirectMode ? activeDirectPeerName : "Room chat"}
      onPointerDown={handlePanePointerDown}
      onClick={handlePaneClick}
      onDragEnter={handleDragEnter}
      onDragOver={handleDragOver}
      onDragLeave={handleDragLeave}
      onDrop={handleDrop}
    >
      {isDirectMode && activeDirectPeer && (
        <header class="dm-thread-header">
          <div class="dm-thread-peer">
            <span class="dm-avatar-wrap">
              <ReaderAvatar
                identity={activeDirectPeer}
                displayName={activeDirectPeerName}
                size={DIRECT_MESSAGE_UI_STYLE.headerAvatarSize}
                hasAvatar={directConv?.peer_has_avatar}
                avatarETag={directConv?.peer_avatar_etag}
                presenceAvatarUrl={liveDirectPeer?.avatar_url}
                getCachedUserAvatarUrl={getCachedUserAvatarUrl}
                onLoadUserAvatarUrl={onLoadUserAvatarUrl}
              />
              {liveDirectPeer && <span class="dm-online-dot" aria-hidden="true" />}
            </span>
            <div class="dm-thread-peer-meta">
              <span class="dm-thread-peer-name">{activeDirectPeerName}</span>
              <span class="dm-thread-peer-sub">
                @{activeDirectPeer} · {liveDirectPeer ? dmLabels.online : dmLabels.offline}
              </span>
            </div>
          </div>

          {onCloseDirectMessage && (
            <button
              type="button"
              class="dm-back-btn"
              onClick={onCloseDirectMessage}
              aria-label={dmLabels.backToChannel(returnChannelName)}
              title={dmLabels.backToChannelHint}
            >
              <IconChevronLeft size={13} />
              <span>{dmLabels.backToChannel(returnChannelName)}</span>
            </button>
          )}
        </header>
      )}

      <div class="scroll-edge-host chat-scroll-host">
        <div
          class="chat-scroll"
          ref={scrollRef}
          onPointerDown={handleScrollPointerDown}
          onPointerMove={handleScrollPointerMove}
          onPointerUp={handleScrollPointerEnd}
          onPointerCancel={handleScrollPointerEnd}
        >
        <div class="chat-scroll-content" ref={scrollContentRef}>
        {groups.length === 0 ? (
          isDirectMode && activeDirectPeer ? (
            <div class="dm-empty-state">
              <ReaderAvatar
                identity={activeDirectPeer}
                displayName={activeDirectPeerName}
                size={DIRECT_MESSAGE_UI_STYLE.emptyStateAvatarSize}
                hasAvatar={directConv?.peer_has_avatar}
                avatarETag={directConv?.peer_avatar_etag}
                presenceAvatarUrl={liveDirectPeer?.avatar_url}
                getCachedUserAvatarUrl={getCachedUserAvatarUrl}
                onLoadUserAvatarUrl={onLoadUserAvatarUrl}
              />
              <strong>{dmLabels.startConversation(activeDirectPeerName)}</strong>
              <span>{dmLabels.privateNotice(activeDirectPeerName)}</span>
            </div>
          ) : (
            <div class="chat-empty">
              <strong>No messages yet</strong>
              <span>
                {isInVoiceChannel
                  ? "Messages are sent via LiveKit text streams (mumbo.text.chat)."
                  : "Join the channel to start chatting in real time."}
              </span>
            </div>
          )
        ) : (
          <>
            {foldedCount > 0 && (
              <button type="button" class="chat-show-earlier" onClick={showEarlierMessages}>
                <IconClockHistory size={12} />
                <span>Show earlier messages ({foldedCount})</span>
              </button>
            )}
            {groups.map((group) => (
              <ChatGroupRow
                key={group.key}
                group={group}
                isDirectMode={isDirectMode}
                activeDirectPeer={activeDirectPeer}
                selfIdentity={selfIdentity}
                locale={locale}
                cacheEpoch={state.attachmentCacheEpoch}
                retentionSeconds={retentionSeconds}
                isVoiceCallActive={isVoiceCallActive}
                isDeafened={state.isDeafened}
                ignoredIdentities={state.ignoredIdentities}
                displayNameByIdentity={displayNameByIdentity}
                presenceAvatarUrlByIdentity={presenceAvatarUrlByIdentity}
                attachmentsById={state.attachmentsById}
                originalDownloadStatesById={state.originalDownloadStatesById}
                watermarksByMessageId={watermarksByMessageId}
                channelReadCursors={channelReadCursors}
                directPeerReceiptsByPeer={state.directPeerReceiptsByPeer}
                socialAliasesByIdentity={state.socialAliasesByIdentity}
                participants={state.participants}
                historySenderNames={historySenderNames}
                receiptLabels={receiptLabels}
                editLabels={editLabels}
                actionLabels={actionLabels}
                messageById={messageById}
                canReact={canReactInView}
                canOpenDirectMessage={Boolean(onOpenDirectMessage)}
                onProfilePopoverOpen={setProfilePopover}
                onSenderContextMenuOpen={setSenderContextMenu}
                onMsgContextMenuOpen={handleMsgContextMenuOpen}
                onPhotoContextMenuOpen={handlePhotoContextMenuOpen}
                onToggleReaction={handleToggleMessageReaction}
                onOpenReactionPicker={openReactionPickerForMessage}
                onJumpToMessage={handleJumpToMessage}
                onOpenReaderInspector={openReaderInspector}
                onRetryMessage={handleRetryMessage}
                onLoadAttachmentUrl={onLoadAttachmentUrl}
                onLoadLiveVideoUrl={onLoadLiveVideoUrl}
                onReleaseLiveVideoUrl={onReleaseLiveVideoUrl}
                onPrefetchOriginal={onPrefetchOriginal}
                onEnqueueOriginal={onEnqueueOriginal}
                onRetryOriginal={onRetryOriginal}
                onDownloadAttachment={onDownloadAttachment}
                onNotify={onNotify}
                onOpenGallery={handleOpenGallery}
                thumbnailFrameRegistry={thumbnailFrameRegistryRef.current}
                onStackDragChange={handleStackDragChange}
                onStackInteractionLockChange={handleStackInteractionLockChange}
                getCachedUserAvatarUrl={getCachedUserAvatarUrl}
                onLoadUserAvatarUrl={onLoadUserAvatarUrl}
              />
            ))}
          </>
        )}

        {activeTypingParticipants.length > 0 && (
          <TypingIndicatorBubble
            participants={activeTypingParticipants}
            locale={locale}
            presenceAvatarUrlByIdentity={presenceAvatarUrlByIdentity}
            getCachedUserAvatarUrl={getCachedUserAvatarUrl}
            onLoadUserAvatarUrl={onLoadUserAvatarUrl}
          />
        )}
        </div>
        </div>
        <ScrollEdgeOverlays edges={chatScrollEdges} />
      </div>

      {(() => {
        const isScrollButtonVisible = showScrollToBottom && entries.length > 0;
        const badgeCount = unseenCount > 0 ? unseenCount : displayedUnseenCount;
        return (
          <button
            type="button"
            class="chat-scroll-to-bottom"
            data-glass-surface="static-chrome"
            data-glass-role="popover"
            data-visible={isScrollButtonVisible ? "true" : "false"}
            aria-hidden={!isScrollButtonVisible}
            tabIndex={isScrollButtonVisible ? 0 : -1}
            onClick={scrollToBottom}
            aria-label={
              unseenCount > 0
                ? `Jump to ${unseenCount} new messages`
                : "Jump to latest messages"
            }
            title="Jump to latest"
          >
            <IconArrowDown size={16} />
            <span
              class="chat-scroll-badge"
              data-visible={unseenCount > 0 ? "true" : "false"}
              aria-hidden="true"
            >
              {badgeCount > 99 ? "99+" : badgeCount > 0 ? badgeCount : ""}
            </span>
          </button>
        );
      })()}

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

      <div class="chat-composer-dock" ref={dockRef}>
        {editingMessage && (
          <div
            class="chat-edit-banner"
            role="status"
            aria-live="polite"
            data-message-id={editingMessage.id}
          >
            <span class="chat-edit-banner-bar" aria-hidden="true" />
            <div class="chat-edit-banner-body">
              <span class="chat-edit-banner-title">{editLabels.editingTitle}</span>
              <span class="chat-edit-banner-preview">{editingMessage.originalBody}</span>
            </div>
            <button
              type="button"
              class="chat-edit-banner-close"
              aria-label={editLabels.cancelEditAria}
              title={editLabels.cancelEditAria}
              onClick={() => cancelEditing(true)}
            >
              <IconClose size={13} />
            </button>
          </div>
        )}
        {!editingMessage && replyingMessage && (
          <div
            class="chat-reply-banner"
            role="status"
            aria-live="polite"
            data-message-id={replyingMessage.id}
          >
            <span class="chat-reply-banner-bar" aria-hidden="true" />
            <div class="chat-reply-banner-body">
              <span class="chat-reply-banner-title">
                {actionLabels.replyingToTitle(replyingMessage.senderName)}
              </span>
              {replyingMessage.preview && (
                <span class="chat-reply-banner-preview">{replyingMessage.preview}</span>
              )}
            </div>
            <button
              type="button"
              class="chat-edit-banner-close"
              aria-label={actionLabels.cancelReplyAria}
              title={actionLabels.cancelReplyAria}
              onClick={() => cancelReplying(true)}
            >
              <IconClose size={13} />
            </button>
          </div>
        )}
        {isDirectMode && activeDirectPeer && (
          <div class="dm-privacy-footer">
            <IconLock size={11} />
            <span>{dmLabels.dmFooterPrivacy(activeDirectPeerName)}</span>
          </div>
        )}
        {showGuestDmBanner && (
          <div class="dm-guest-banner" role="status" aria-live="polite">
            <div class="dm-guest-banner-copy">
              <IconUser size={15} />
              <span>{DIRECT_MESSAGES_REQUIRE_ACCOUNT_MESSAGE}</span>
            </div>
            {onOpenAccountAuth && (
              <button
                type="button"
                class="btn-primary dm-guest-banner-btn"
                onClick={onOpenAccountAuth}
                aria-label="Sign In"
              >
                Sign In
              </button>
            )}
          </div>
        )}

        {isMentionPopoverOpen && (
          <div
            class="mention-popover"
            role="listbox"
            aria-label={mentionLabels.suggestionsLabel}
            data-glass-surface="static-chrome"
            data-glass-role="popover"
            style={{
              maxHeight: `${MENTION_UI_STYLE.popoverMaxHeight}px`,
            }}
          >
            {mentionCandidates.map((candidate, idx) => {
              const isActive = idx === clampedMentionIdx;
              const isAll = candidate.kind === "all";
              const optionAria = isAll
                ? mentionLabels.mentionEveryoneAria
                : `${candidate.displayName}, @${candidate.identity}${candidate.inActiveChannel ? `, ${mentionLabels.inChannelHint}` : ""}`;
              return (
                <button
                  key={isAll ? "__all__" : candidate.identity}
                  type="button"
                  role="option"
                  aria-selected={isActive}
                  aria-label={optionAria}
                  class={`mention-row${isActive ? " active" : ""}`}
                  onMouseEnter={() => setMentionActiveIdx(idx)}
                  onMouseDown={(e) => {
                    e.preventDefault();
                    applyMentionCandidate(candidate);
                  }}
                >
                  {isAll ? (
                    <span class="mention-all-icon" aria-hidden="true">
                      @
                    </span>
                  ) : (
                    <ReaderAvatar
                      identity={candidate.identity}
                      displayName={candidate.displayName}
                      size={MENTION_UI_STYLE.popoverAvatarSize}
                      hasAvatar={candidate.hasAvatar}
                      avatarETag={candidate.avatarETag}
                      presenceAvatarUrl={candidate.avatarUrl}
                      getCachedUserAvatarUrl={getCachedUserAvatarUrl}
                      onLoadUserAvatarUrl={onLoadUserAvatarUrl}
                    />
                  )}
                  <span class="mention-row-text">
                    <span class="mention-row-primary">
                      <span class="mention-row-name">{candidate.displayName}</span>
                      {!isAll && (
                        <span class="mention-row-handle">@{candidate.identity}</span>
                      )}
                    </span>
                    {isAll && (
                      <span class="mention-row-subtitle">{mentionLabels.allSubtitle}</span>
                    )}
                  </span>
                  {isAll ? (
                    <span class="mention-row-token" aria-hidden="true">
                      @all
                    </span>
                  ) : candidate.inActiveChannel ? (
                    <span class="mention-online-dot" aria-hidden="true" />
                  ) : null}
                </button>
              );
            })}
          </div>
        )}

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

        <div class="chat-composer">
          <input
            ref={fileInputRef}
            type="file"
            accept={FILE_ACCEPT}
            multiple
            hidden
            onChange={handleFileChange}
          />
          <input
            ref={generalFileInputRef}
            type="file"
            multiple
            hidden
            onChange={handleGeneralFileChange}
          />
          <div class="chat-plus-wrap" ref={plusMenuRef}>
            <button
              type="button"
              class={`chat-plus-btn${plusMenuOpen ? " open" : ""}`}
              onClick={() => setPlusMenuOpen((prev) => !prev)}
              aria-label="More message actions"
              aria-haspopup="menu"
              aria-expanded={plusMenuOpen}
              title={`More actions (${pasteHint} attaches clipboard images)`}
            >
              <IconPlus size={16} />
              {activeStreams.length > 0 && (
                <span
                  class="chat-plus-badge"
                  aria-label={`${activeStreams.length} active streams`}
                >
                  {activeStreams.length > 99 ? "99+" : activeStreams.length}
                </span>
              )}
            </button>

            {plusMenuOpen && (
              <div class="chat-plus-menu" role="menu" aria-label="Message actions">
                {!isDirectMode && (
                  <>
                    <button
                      type="button"
                      role="menuitem"
                      class={`chat-plus-menu-item${state.isScreenSharing ? " live" : ""}`}
                      disabled={!canGoLiveHere}
                      onClick={() => {
                        setPlusMenuOpen(false);
                        onOpenGoLive?.();
                      }}
                    >
                      <IconBroadcast size={14} />
                      <span>{state.isScreenSharing ? "Live" : "Go Live"}</span>
                    </button>
                    <div class="chat-plus-menu-divider" role="separator" />
                  </>
                )}
                <button
                  type="button"
                  role="menuitem"
                  class="chat-plus-menu-item"
                  disabled={
                    !canAttach ||
                    pendingAttachments.length >= ATTACHMENT_UPLOAD_LIMITS.maxAttachmentsPerMessage
                  }
                  onClick={() => {
                    setPlusMenuOpen(false);
                    fileInputRef.current?.click();
                  }}
                >
                  <IconImagePlus size={14} />
                  <span>Send Image</span>
                </button>
                <button
                  type="button"
                  role="menuitem"
                  class="chat-plus-menu-item"
                  disabled={
                    !canAttach ||
                    pendingAttachments.length >= ATTACHMENT_UPLOAD_LIMITS.maxAttachmentsPerMessage
                  }
                  onClick={() => {
                    setPlusMenuOpen(false);
                    generalFileInputRef.current?.click();
                  }}
                >
                  <IconPaperclip size={14} />
                  <span>Send File</span>
                </button>
                {activeStreams.length > 0 && onWatchStream && (
                  <>
                    <div class="chat-plus-menu-divider" role="separator" />
                    <button
                      type="button"
                      role="menuitem"
                      class="chat-plus-menu-item"
                      onClick={() => {
                        setPlusMenuOpen(false);
                        const target =
                          activeStreams.find(
                            (s) => !state.subscribedStreamIds.includes(s.stream_id),
                          ) ?? activeStreams[0];
                        if (target) onWatchStream(target.stream_id);
                      }}
                    >
                      <IconPlay size={13} />
                      <span>Streams ({activeStreams.length})</span>
                    </button>
                  </>
                )}
              </div>
            )}
          </div>

          <div
            class={`chat-composer-field${showInlineSend ? " has-send" : ""}`}
            data-glass-surface="static-chrome"
            data-glass-role="composer"
          >
            {pendingAttachments.length > 0 && pendingScopeKey && (
              <>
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
                            onClick={() => onRetryAttachment(pendingScopeKey, item.localId)}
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
                        onClick={() => onRemoveAttachment(pendingScopeKey, item.localId)}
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
              <div class="chat-composer-divider" aria-hidden="true" />
              </>
            )}
            <div class="chat-composer-input-row">
            <textarea
              ref={composerRef}
              class="chat-input"
              rows={1}
              value={draft}
              disabled={!canCompose}
              aria-autocomplete="list"
              aria-expanded={isMentionPopoverOpen}
              placeholder={
                isDirectMode
                  ? inFlightUploads
                    ? "Uploading images…"
                    : dmLabels.messagePlaceholder(activeDirectPeerName)
                  : isInVoiceChannel
                    ? inFlightUploads
                      ? "Uploading images…"
                      : `Message #${activeChannel?.name ?? "channel"}`
                    : "Join channel to send messages…"
              }
              onInput={(e) => {
                const target = e.currentTarget as HTMLTextAreaElement;
                setDraft(target.value);
                syncMentionQuery(target.value, target.selectionStart);
                onComposerTypingActivity?.(target.value, isDirectMode, typingTargetId);
              }}
              onBlur={() => {
                onComposerTypingStop?.("blur");
              }}
              onClick={(e) => {
                const target = e.currentTarget as HTMLTextAreaElement;
                syncMentionQuery(target.value, target.selectionStart);
              }}
              onKeyUp={(e) => {
                if (
                  e.key === "ArrowUp" ||
                  e.key === "ArrowDown" ||
                  e.key === "Enter" ||
                  e.key === "Tab" ||
                  e.key === "Escape"
                ) {
                  return;
                }
                const target = e.currentTarget as HTMLTextAreaElement;
                syncMentionQuery(target.value, target.selectionStart);
              }}
              onPaste={handlePaste}
              onKeyDown={(e) => {
                if (
                  e.key === "Escape" &&
                  !e.isComposing &&
                  e.keyCode !== 229 &&
                  !isMentionPopoverOpen &&
                  !editingMessage &&
                  replyingMessage
                ) {
                  e.preventDefault();
                  e.stopPropagation();
                  cancelReplying(true);
                  return;
                }
                const action = resolveComposerQuickEditKeyAction({
                  key: e.key,
                  keyCode: e.keyCode,
                  isComposing: e.isComposing,
                  shiftKey: e.shiftKey,
                  altKey: e.altKey,
                  metaKey: e.metaKey,
                  ctrlKey: e.ctrlKey,
                  isMentionPopoverOpen,
                  draftLength: (e.currentTarget as HTMLTextAreaElement).value.length,
                  pendingAttachmentCount: pendingAttachments.length,
                  isEditing: Boolean(editingMessage),
                  isReplying: Boolean(replyingMessage),
                  canCompose,
                  hasEditableMessage: hasEditCallback && latestEditableMessage !== null,
                });
                if (action === "ignore" || action === "pass_through") return;
                if (action === "mention_down") {
                  e.preventDefault();
                  setMentionActiveIdx((prev) => (prev + 1) % mentionCandidates.length);
                  return;
                }
                if (action === "mention_up") {
                  e.preventDefault();
                  setMentionActiveIdx(
                    (prev) => (prev - 1 + mentionCandidates.length) % mentionCandidates.length,
                  );
                  return;
                }
                if (action === "mention_accept") {
                  e.preventDefault();
                  const picked = mentionCandidates[clampedMentionIdx];
                  if (picked) applyMentionCandidate(picked);
                  return;
                }
                if (action === "mention_dismiss") {
                  e.preventDefault();
                  e.stopPropagation();
                  setMentionDismissedAt(mentionQueryState?.startIndex ?? null);
                  setMentionQueryState(null);
                  return;
                }
                if (action === "cancel_edit") {
                  e.preventDefault();
                  e.stopPropagation();
                  cancelEditing(true);
                  return;
                }
                if (action === "edit_last_message") {
                  e.preventDefault();
                  if (latestEditableMessage) startEditingMessage(latestEditableMessage);
                  return;
                }
                if (action === "submit") {
                  e.preventDefault();
                  submitDraft();
                }
              }}
            />
            {showInlineSend && (
              <button
                type="button"
                class="send-btn embedded"
                disabled={!canSend}
                onClick={submitDraft}
                aria-label="Send message"
                title={inFlightUploads ? "Waiting for uploads to finish" : "Send message"}
              >
                <IconSend size={14} />
              </button>
            )}
            </div>
          </div>
        </div>
      </div>

      {senderContextMenu && (
        <div
          ref={senderContextMenuRef}
          class="channel-context-menu chat-msg-context-menu"
          role="menu"
          aria-label={`Actions for ${senderContextMenu.displayName}`}
          style={{ left: `${senderContextMenu.x}px`, top: `${senderContextMenu.y}px` }}
        >
          <button
            type="button"
            role="menuitem"
            class="chat-plus-menu-item chat-msg-context-item"
            onClick={() => {
              const target = senderContextMenu;
              setSenderContextMenu(null);
              onOpenDirectMessage?.(target.identity, target.displayName);
            }}
          >
            <IconMessage size={14} />
            <span>{mentionLabels.directMessageAction}</span>
          </button>
        </div>
      )}

      {profilePopover && (() => {
        const vw = typeof window !== "undefined" ? window.innerWidth : 1024;
        const vh = typeof window !== "undefined" ? window.innerHeight : 768;
        const popW = 300;
        const popH = 220;
        const left = Math.max(12, Math.min(vw - popW - 12, profilePopover.anchorRect.left));
        const below = profilePopover.anchorRect.bottom + 8;
        const top =
          below + popH + 12 > vh
            ? Math.max(12, profilePopover.anchorRect.top - popH - 8)
            : below;
        const liveUser = state.participants.find((p) => p.identity === profilePopover.identity);
        const isSelf = profilePopover.identity === selfIdentity;
        return (
          <div
            ref={profilePopoverRef}
            class="user-profile-popover"
            role="dialog"
            aria-modal="false"
            aria-label={profilePopover.displayName}
            data-glass-surface="static-chrome"
            data-glass-role="popover"
            style={{ top: `${Math.round(top)}px`, left: `${Math.round(left)}px`, width: `${popW}px` }}
          >
            <div class="user-profile-top">
              <ReaderAvatar
                identity={profilePopover.identity}
                displayName={profilePopover.displayName}
                size={52}
                presenceAvatarUrl={liveUser?.avatar_url}
                getCachedUserAvatarUrl={getCachedUserAvatarUrl}
                onLoadUserAvatarUrl={onLoadUserAvatarUrl}
              />
              <div class="user-profile-meta">
                <span class="user-profile-name">{profilePopover.displayName}</span>
                <span class="user-profile-handle">@{profilePopover.identity}</span>
              </div>
              <button
                type="button"
                class="reader-inspector-close"
                onClick={() => setProfilePopover(null)}
                aria-label="Close"
              >
                <IconClose size={13} />
              </button>
            </div>

            {!isSelf && (
              <>
                <div class="user-profile-divider" role="separator" />
                <div class="user-profile-actions">
                  {onOpenDirectMessage && (
                    <button
                      type="button"
                      class="user-profile-action-btn"
                      onClick={() => {
                        const target = profilePopover;
                        setProfilePopover(null);
                        onOpenDirectMessage(target.identity, target.displayName);
                      }}
                    >
                      <IconMessage size={13} />
                      <span>{mentionLabels.messageAction}</span>
                    </button>
                  )}
                  {liveUser && onOpenParticipantAudio && (
                    <button
                      type="button"
                      class="user-profile-action-btn"
                      onClick={() => {
                        setProfilePopover(null);
                        onOpenParticipantAudio(liveUser);
                      }}
                    >
                      <IconSliders size={13} />
                      <span>{mentionLabels.audioAction}</span>
                    </button>
                  )}
                </div>
              </>
            )}
          </div>
        );
      })()}

      {msgContextMenu && (() => {
        const ctxEntry = entries.find((m) => m.id === msgContextMenu.messageId);
        if (!ctxEntry) return null;
        const menuModel = resolveUnifiedMessageContextMenu({
          entry: ctxEntry,
          selectedText: msgContextMenu.selectedText,
          locale,
          selfIdentity,
          isDirectMode,
          canManageChannelMessages,
          hasReactionCallback: canReactInView,
          hasReplyCallback: canCompose,
          hasEditCallback,
          hasDeleteCallback,
          hasReadByAction: true,
          photo: msgContextMenu.photo ?? null,
        });
        const copyAction = menuModel.copyTextAction;
        const ctxReactions = ctxEntry.reactions ?? [];
        const photoCtx = msgContextMenu.photo ?? null;
        return (
          <div
            ref={msgContextMenuRef}
            class="channel-context-menu chat-msg-context-menu"
            role="menu"
            aria-label={receiptLabels.readReceiptsLabel}
            style={{ left: `${msgContextMenu.x}px`, top: `${msgContextMenu.y}px` }}
          >
            {menuModel.quickReactionEmojis.length > 0 && (
              <>
                <div class="chat-quick-reactions-bar" role="group" aria-label={actionLabels.addReactionLabel}>
                  {menuModel.quickReactionEmojis.map((emoji) => {
                    const reacted = ctxReactions.some(
                      (r) => r.emoji === emoji && r.reacted_by_me,
                    );
                    return (
                      <button
                        key={emoji}
                        type="button"
                        role="menuitem"
                        class={`chat-quick-reaction-btn${reacted ? " active" : ""}`}
                        aria-pressed={reacted}
                        aria-label={`${actionLabels.addReactionLabel} ${emoji}`}
                        onClick={() => {
                          handleToggleMessageReaction(ctxEntry.id, emoji);
                          setMsgContextMenu(null);
                        }}
                      >
                        {emoji}
                      </button>
                    );
                  })}
                </div>
                {menuModel.showsMoreEmoji && (
                  <button
                    type="button"
                    role="menuitem"
                    class="chat-plus-menu-item chat-msg-context-item"
                    onClick={() => openReactionPickerForMessage(ctxEntry.id, msgContextMenu.anchorRect)}
                  >
                    <IconSmilePlus size={14} />
                    <span>{actionLabels.moreEmojiLabel}</span>
                  </button>
                )}
                <div class="chat-menu-divider" role="separator" />
              </>
            )}

            {copyAction && copyAction.kind !== "none" && ctxEntry && (
              <>
                <button
                  type="button"
                  role="menuitem"
                  class="chat-plus-menu-item chat-msg-context-item"
                  onMouseDown={(e) => e.preventDefault()}
                  onClick={() => {
                    const liveSelection =
                      typeof window !== "undefined" ? window.getSelection() : null;
                    const bubbleEl = msgContextMenuBubbleRef.current;
                    const effectiveSelectedText = photoCtx
                      ? ""
                      : resolveEffectiveBubbleSelectedText(
                          liveSelection,
                          bubbleEl && bubbleEl.isConnected ? bubbleEl : null,
                          msgContextMenu.selectedText,
                        );
                    const liveAction = resolveMessageCopyAction({
                      body: ctxEntry.body,
                      deletedAt: ctxEntry.deletedAt,
                      selectedText: effectiveSelectedText,
                      locale,
                    });
                    if (liveAction.kind !== "none") {
                      void copyTextToClipboard(liveAction.text);
                    }
                    setMsgContextMenu(null);
                  }}
                >
                  <IconCopy size={14} />
                  <span>{copyAction.label}</span>
                </button>
                <div class="chat-menu-divider" role="separator" />
              </>
            )}

            {menuModel.showsReply && (
              <button
                type="button"
                role="menuitem"
                class="chat-plus-menu-item chat-msg-context-item"
                onClick={() => startReplyingToMessage(ctxEntry)}
              >
                <IconReply size={14} />
                <span>{actionLabels.replyMenuItem}</span>
              </button>
            )}

            {menuModel.showsEdit && (
              <button
                type="button"
                role="menuitem"
                class="chat-plus-menu-item chat-msg-context-item"
                onClick={() => startEditingMessage(ctxEntry)}
              >
                <IconEdit size={14} />
                <span>{editLabels.editMenuItem}</span>
              </button>
            )}

            {menuModel.showsReadBy && (
              <button
                type="button"
                role="menuitem"
                class="chat-plus-menu-item chat-msg-context-item"
                onClick={() => {
                  const { messageId, anchorRect } = msgContextMenu;
                  setInspectorAnchorRect(anchorRect);
                  setMsgContextMenu(null);
                  setInspectedMessageId(messageId);
                }}
              >
                <IconMessageCheck size={14} />
                <span>{receiptLabels.readByMenuItem}</span>
              </button>
            )}

            {menuModel.hasImageActions && photoCtx && (
              <>
                {menuModel.hasMessageActions && (
                  <div class="chat-menu-divider" role="separator" />
                )}
                {menuModel.showsCopyImage && (
                  <button
                    type="button"
                    role="menuitem"
                    class="chat-plus-menu-item chat-msg-context-item"
                    disabled={!photoCtx.canCopyImage}
                    onClick={() => {
                      photoCtx.onCopyImage();
                      setMsgContextMenu(null);
                    }}
                  >
                    <IconCopy size={14} />
                    <span>{actionLabels.copyImageMenuItem}</span>
                  </button>
                )}
                {menuModel.showsOpenInQuickLook && (
                  <button
                    type="button"
                    role="menuitem"
                    class="chat-plus-menu-item chat-msg-context-item"
                    onClick={() => {
                      photoCtx.onOpenQuickLook();
                      setMsgContextMenu(null);
                    }}
                  >
                    <IconEye size={14} />
                    <span>{actionLabels.openQuickLookMenuItem}</span>
                  </button>
                )}
                {menuModel.layoutToggle && photoCtx.onToggleLayout && (
                  <button
                    type="button"
                    role="menuitem"
                    class="chat-plus-menu-item chat-msg-context-item"
                    onClick={() => {
                      photoCtx.onToggleLayout?.();
                      setMsgContextMenu(null);
                    }}
                  >
                    {menuModel.layoutToggle === "show_as_grid" ? (
                      <IconGrid size={14} />
                    ) : (
                      <IconStack size={14} />
                    )}
                    <span>
                      {menuModel.layoutToggle === "show_as_grid"
                        ? actionLabels.showAsGridMenuItem
                        : actionLabels.showAsStackMenuItem}
                    </span>
                  </button>
                )}
              </>
            )}

            {menuModel.showsDelete && (
              <>
                <div class="chat-menu-divider" role="separator" />
                <button
                  type="button"
                  role="menuitem"
                  class="chat-plus-menu-item chat-msg-context-item danger"
                  onClick={() => requestDeleteMessage(ctxEntry)}
                >
                  <IconTrash size={14} />
                  <span>{actionLabels.deleteMenuItem}</span>
                </button>
              </>
            )}
          </div>
        );
      })()}

      {reactionPicker && (() => {
        const pickerEntry = entries.find((m) => m.id === reactionPicker.messageId);
        const existingReactions = pickerEntry?.reactions ?? [];
        const canSubmitCustom = isValidReactionEmoji(customEmojiDraft);
        return (
          <div
            ref={reactionPickerRef}
            class="chat-reaction-picker-popover"
            role="dialog"
            aria-label={actionLabels.moreEmojiLabel}
            data-glass-surface="static-chrome"
            data-glass-role="popover"
            style={{ left: `${reactionPicker.x}px`, top: `${reactionPicker.y}px` }}
            onClick={(e) => e.stopPropagation()}
          >
            <div class="chat-reaction-picker-grid">
              {EXTENDED_REACTION_EMOJIS.map((emoji) => {
                const reacted = existingReactions.some((r) => r.emoji === emoji && r.reacted_by_me);
                return (
                  <button
                    key={emoji}
                    type="button"
                    class={`chat-quick-reaction-btn${reacted ? " active" : ""}`}
                    aria-pressed={reacted}
                    onClick={() => {
                      handleToggleMessageReaction(reactionPicker.messageId, emoji);
                      setReactionPicker(null);
                    }}
                  >
                    {emoji}
                  </button>
                );
              })}
            </div>
            <form
              class="chat-reaction-custom-form"
              onSubmit={(e) => {
                e.preventDefault();
                if (!canSubmitCustom) return;
                handleToggleMessageReaction(reactionPicker.messageId, customEmojiDraft.trim());
                setCustomEmojiDraft("");
                setReactionPicker(null);
              }}
            >
              <input
                type="text"
                class="chat-reaction-custom-input"
                value={customEmojiDraft}
                placeholder={actionLabels.customEmojiPlaceholder}
                aria-label={actionLabels.customEmojiPlaceholder}
                onInput={(e) => setCustomEmojiDraft((e.currentTarget as HTMLInputElement).value)}
              />
              <button
                type="submit"
                class="btn-primary chat-reaction-custom-submit"
                disabled={!canSubmitCustom}
              >
                {actionLabels.customEmojiSubmitLabel}
              </button>
            </form>
          </div>
        );
      })()}

      {confirmDelete && (
        <div
          class="modal-backdrop"
          role="presentation"
          onClick={() => setConfirmDelete(null)}
        >
          <div
            class="glass-modal chat-delete-confirm-modal"
            role="alertdialog"
            aria-modal="true"
            aria-label={actionLabels.deleteConfirmTitle}
            data-glass-surface="static-chrome"
            data-glass-role="modal"
            onClick={(e) => e.stopPropagation()}
          >
            <div class="modal-header">
              <h3>{actionLabels.deleteConfirmTitle}</h3>
              <button
                type="button"
                class="btn-ghost"
                onClick={() => setConfirmDelete(null)}
                aria-label={actionLabels.cancelLabel}
              >
                <IconClose size={14} />
              </button>
            </div>
            <p class="chat-delete-confirm-copy">{actionLabels.deleteConfirmBody}</p>
            <div class="chat-delete-confirm-actions">
              <button
                type="button"
                class="btn-ghost"
                onClick={() => setConfirmDelete(null)}
              >
                {actionLabels.cancelLabel}
              </button>
              <button
                type="button"
                class="btn-danger"
                onClick={confirmDeleteAction}
              >
                {actionLabels.deleteConfirmButton}
              </button>
            </div>
          </div>
        </div>
      )}

      {inspectedEntry && inspectedModel && (
        <ReaderInspectorPopover
          model={inspectedModel}
          anchorRect={inspectorAnchorRect}
          locale={locale}
          presenceAvatarUrlByIdentity={presenceAvatarUrlByIdentity}
          onClose={closeReaderInspector}
          getCachedUserAvatarUrl={getCachedUserAvatarUrl}
          onLoadUserAvatarUrl={onLoadUserAvatarUrl}
        />
      )}

      {galleryState && galleryState.attachmentIds.length > 0 && onLoadAttachmentUrl && (
        <ImageGalleryModal
          attachmentIds={galleryState.attachmentIds}
          initialIndex={galleryState.initialIndex}
          metadataById={state.attachmentsById}
          originalDownloadStatesById={state.originalDownloadStatesById}
          retentionSeconds={
            state.serverInfo?.retention_policy?.attachment_retention_seconds ?? null
          }
          isVoiceCallActive={
            state.connectionState.status === "connected" || state.joinedChannelId !== null
          }
          isDeafened={state.isDeafened}
          locale={locale}
          originRect={galleryState.originRect}
          originFillsBounds={galleryState.originFillsBounds}
          resolveOriginFrame={resolveGalleryOriginFrame}
          onRequestRestoreFocus={handleRestoreGalleryFocus}
          getCachedAttachmentUrl={getCachedAttachmentUrl}
          getPrefetchedDimensions={getPrefetchedDimensions}
          onLoadAttachmentUrl={onLoadAttachmentUrl}
          onLoadLiveVideoUrl={onLoadLiveVideoUrl}
          onReleaseLiveVideoUrl={onReleaseLiveVideoUrl}
          onDownloadAttachment={onDownloadAttachment}
          onNotify={onNotify}
          onClose={handleCloseGallery}
        />
      )}
    </section>
  );
}
