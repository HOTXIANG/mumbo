import { useCallback, useEffect, useRef, useState } from "preact/hooks";
import {
  ATTACHMENT_UPLOAD_LIMITS,
  IDLE_ORIGINAL_DOWNLOAD_STATE,
  evaluateQuickLookOpenGate,
  isAllowedAttachmentMimeType,
  sanitizeUploadFilename,
} from "../attachments.ts";
import type { AttachmentVariant } from "../attachments.ts";
import {
  CHAT_AUTO_SCROLL_THRESHOLD_PX,
  READ_RECEIPT_UI_STYLE,
  buildHistorySenderNames,
  buildReaderInspectorModel,
  canSendComposerDraft,
  collectChannelGalleryAttachmentIds,
  computeWatermarkReadersByMessage,
  detectPreferredLocale,
  formatReadReceiptCaption,
  formatReadTimestampHHmm,
  formatReaderSummary,
  getActiveLiveStreams,
  getConcentricSenderPillMetrics,
  getInitials,
  getReadReceiptLabels,
  groupChatMessages,
  hasInFlightPendingAttachments,
  readersForMessage,
  resolveReaderDisplayName,
  tokenizeSafeMessageLinks,
} from "./state.ts";
import type { ChatMessageEntry, ToastTone, WebAppViewState } from "./state.ts";
import {
  clampTimestampSwipeOffset,
  classifyClipboardPaste,
  getBubbleCornerRadii,
  isBlankAreaDomTarget,
  shouldBlurOnBlankAreaClick,
  shouldShowInlineSendButton,
  shouldTrackTimestampSwipe,
  validateSendFileSelection,
} from "./imessage.ts";
import type { RectLike } from "./imessage.ts";
import { ImageGalleryModal } from "./ImageGalleryModal.tsx";
import { PhotoStackView } from "./PhotoStackView.tsx";
import type { PhotoOpenPayload } from "./PhotoStackView.tsx";
import {
  ReaderAvatar,
  ReaderAvatarStack,
  ReaderInspectorPopover,
} from "./ReadReceiptComponents.tsx";
import {
  IconAlert,
  IconArrowDown,
  IconBroadcast,
  IconClose,
  IconImagePlus,
  IconMessageCheck,
  IconPaperclip,
  IconPlay,
  IconPlus,
  IconRefresh,
  IconSend,
} from "./Icons.tsx";

interface ChatPaneProps {
  state: WebAppViewState;
  typingNames?: readonly string[];
  onJoinChannel?: (channelId: string) => void;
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
}

interface AnchorRect {
  top: number;
  left: number;
  bottom: number;
  right: number;
}

interface MessageContextMenuState {
  messageId: string;
  x: number;
  y: number;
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
  onOpenGoLive,
  onWatchStream,
  onSendMessage,
  onUploadImage,
  onRetryAttachment,
  onRemoveAttachment,
  onLoadAttachmentUrl,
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
  const [unseenCount, setUnseenCount] = useState(0);
  const [swipeOffsetX, setSwipeOffsetX] = useState(0);
  const [plusMenuOpen, setPlusMenuOpen] = useState(false);
  const [inspectedMessageId, setInspectedMessageId] = useState<string | null>(null);
  const [inspectorAnchorRect, setInspectorAnchorRect] = useState<AnchorRect | null>(null);
  const [msgContextMenu, setMsgContextMenu] = useState<MessageContextMenuState | null>(null);

  const scrollRef = useRef<HTMLDivElement | null>(null);
  const fileInputRef = useRef<HTMLInputElement | null>(null);
  const generalFileInputRef = useRef<HTMLInputElement | null>(null);
  const plusMenuRef = useRef<HTMLDivElement | null>(null);
  const msgContextMenuRef = useRef<HTMLDivElement | null>(null);
  const lastInspectorTriggerRef = useRef<HTMLElement | null>(null);
  const prevIsJoinedRef = useRef(false);
  const pinnedRef = useRef(true);
  const prevEntriesLenRef = useRef(0);
  const prevChannelIdRef = useRef<string | null>(null);
  const dragDepthRef = useRef(0);
  const stackDraggingRef = useRef(false);
  const stackInteractionLockRef = useRef(false);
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
    setPlusMenuOpen(false);
    setInspectedMessageId(null);
    setInspectorAnchorRect(null);
    setMsgContextMenu(null);
  }, [activeChannelId]);

  // Re-fire read-cursor report when joining an already-selected channel (false -> true).
  useEffect(() => {
    const wasJoined = prevIsJoinedRef.current;
    prevIsJoinedRef.current = isInVoiceChannel;
    if (!wasJoined && isInVoiceChannel && activeChannelId && onReportLatestRead) {
      onReportLatestRead(activeChannelId);
    }
  }, [isInVoiceChannel, activeChannelId, onReportLatestRead]);

  useEffect(() => {
    if (!msgContextMenu) return;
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
      setGalleryState({
        attachmentIds: readyIds,
        initialIndex: idx,
        originRect: payload.originRect,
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

  const handleStackDragChange = useCallback((dragging: boolean) => {
    stackDraggingRef.current = dragging;
    if (dragging) {
      swipeStartRef.current = null;
      setSwipeOffsetX(0);
    }
  }, []);

  const handleStackInteractionLockChange = useCallback((locked: boolean) => {
    stackInteractionLockRef.current = locked;
    if (locked) {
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
    if (stackDraggingRef.current || stackInteractionLockRef.current) return;
    if (e.target instanceof Element && e.target.closest(".chat-photo-stack") !== null) {
      return;
    }
    swipeStartRef.current = { x: e.clientX, y: e.clientY, active: false };
  };

  const handleScrollPointerMove = (e: PointerEvent) => {
    const swipe = swipeStartRef.current;
    if (!swipe) return;
    const dx = e.clientX - swipe.x;
    const dy = e.clientY - swipe.y;
    if (
      swipe.active ||
      shouldTrackTimestampSwipe(dx, dy, stackDraggingRef.current, stackInteractionLockRef.current)
    ) {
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
  const showInlineSend = shouldShowInlineSendButton(draft, pendingAttachments.length);
  const canGoLiveHere =
    isInVoiceChannel &&
    activeChannel?.allow_screen_share !== false &&
    Boolean(onOpenGoLive);
  const pasteHint = formatPasteHint();
  const locale = detectPreferredLocale();
  const receiptLabels = getReadReceiptLabels(locale);
  const channelReadCursors = activeChannelId
    ? (state.readCursorsByChannel[activeChannelId] ?? [])
    : [];
  const channelParticipants = activeChannelId
    ? state.participants.filter((p) => p.channel_id === activeChannelId)
    : [];
  const historySenderNames = buildHistorySenderNames(entries);
  const presenceAvatarUrlByIdentity: Record<string, string | undefined> = {};
  for (const participant of state.participants) {
    if (participant.avatar_url) {
      presenceAvatarUrlByIdentity[participant.identity] = participant.avatar_url;
    }
  }
  const watermarksByMessageId = computeWatermarkReadersByMessage({
    entries,
    cursors: channelReadCursors,
    excludingIdentity: state.identity,
    socialAliases: state.socialAliasesByIdentity,
    presenceParticipants: state.participants,
    historySenderNames,
  });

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
    ? inspectedEntry.senderId === state.identity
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
        localIdentity: state.identity,
        socialAliases: state.socialAliasesByIdentity,
        historySenderNames,
      })
    : null;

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
                  {showSenderHeader && (() => {
                    const pillMetrics = getConcentricSenderPillMetrics(24, 3, 1);
                    return (
                      <div
                        class={`chat-sender${variantClass}${group.isSelf ? " is-self" : ""}`}
                        style={{
                          "--sender-pill-h": `${pillMetrics.height}px`,
                          "--sender-pill-pad": `${pillMetrics.innerPadding}px`,
                          "--sender-avatar-d": `${pillMetrics.avatarDiameter}px`,
                        } as Record<string, string>}
                      >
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
                      const dmPeerId =
                        entry.senderId === state.identity
                          ? (entry.recipientIdentity ?? "")
                          : entry.senderId;
                      const dmPeerReceipt =
                        entry.variant === "pm" && dmPeerId
                          ? state.directPeerReceiptsByPeer[dmPeerId]
                          : null;
                      const receipt = formatReadReceiptCaption({
                        scope: entry.variant === "pm" ? "direct" : "channel",
                        status: entry.status,
                        isLatestSentOutgoing,
                        messageId: entry.id,
                        messageSeq: entry.seq,
                        selfIdentity: state.identity,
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
                              excludingIdentity: state.identity || entry.senderId,
                              socialAliases: state.socialAliasesByIdentity,
                              presenceParticipants: state.participants,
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
                      const canInspectMessage = entry.kind === "chat" && entry.status === "sent";
                      const handleBubbleContextMenu = (e: MouseEvent) => {
                        if (!canInspectMessage) return;
                        e.preventDefault();
                        e.stopPropagation();
                        const target = e.currentTarget as HTMLElement;
                        const rect = target.getBoundingClientRect();
                        lastInspectorTriggerRef.current = target;
                        const menuW = 168;
                        const vw = typeof window !== "undefined" ? window.innerWidth : 1024;
                        const vh = typeof window !== "undefined" ? window.innerHeight : 768;
                        setMsgContextMenu({
                          messageId: entry.id,
                          x: Math.max(8, Math.min(vw - menuW - 8, e.clientX)),
                          y: Math.max(8, Math.min(vh - 48, e.clientY)),
                          anchorRect: {
                            top: rect.top,
                            left: rect.left,
                            bottom: rect.bottom,
                            right: rect.right,
                          },
                        });
                      };
                      const dmPeerDisplayName =
                        entry.variant === "pm" && dmPeerReceipt
                          ? resolveReaderDisplayName({
                              identity: dmPeerReceipt.identity,
                              cursorDisplayName: dmPeerReceipt.display_name,
                              socialAliases: state.socialAliasesByIdentity,
                              presenceParticipants: state.participants,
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
                                onContextMenu={handleBubbleContextMenu}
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
                              originalDownloadStatesById={state.originalDownloadStatesById}
                              cacheEpoch={state.attachmentCacheEpoch}
                              isSelf={group.isSelf}
                              onLoadAttachmentUrl={onLoadAttachmentUrl}
                              onPrefetchOriginal={onPrefetchOriginal}
                              onEnqueueOriginal={onEnqueueOriginal}
                              onRetryOriginal={onRetryOriginal}
                              onOpen={handleOpenGallery}
                              onStackDragChange={handleStackDragChange}
                              onStackInteractionLockChange={handleStackInteractionLockChange}
                            />
                          )}

                          {showWatermarkStackOnly && (
                            <div class={`chat-meta chat-watermark-row ${group.isSelf ? "self" : "peer"}`}>
                              <ReaderAvatarStack
                                readers={watermarkReaders}
                                locale={locale}
                                presenceAvatarUrlByIdentity={presenceAvatarUrlByIdentity}
                                onOpen={(anchorEl) => openReaderInspector(entry.id, anchorEl)}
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
                                    openReaderInspector(entry.id, e.currentTarget);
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
                                  onOpen={(anchorEl) => openReaderInspector(entry.id, anchorEl)}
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
                                    openReaderInspector(entry.id, e.currentTarget);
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
                <button
                  type="button"
                  role="menuitem"
                  class="chat-plus-menu-item"
                  disabled={
                    !isInVoiceChannel ||
                    !onUploadImage ||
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
                    !isInVoiceChannel ||
                    !onUploadImage ||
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

          <div class={`chat-composer-field${showInlineSend ? " has-send" : ""}`}>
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

      {msgContextMenu && (
        <div
          ref={msgContextMenuRef}
          class="channel-context-menu chat-msg-context-menu"
          role="menu"
          aria-label={receiptLabels.readReceiptsLabel}
          style={{ left: `${msgContextMenu.x}px`, top: `${msgContextMenu.y}px` }}
        >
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
          originRect={galleryState.originRect}
          onRequestRestoreFocus={handleRestoreGalleryFocus}
          getCachedAttachmentUrl={getCachedAttachmentUrl}
          getPrefetchedDimensions={getPrefetchedDimensions}
          onLoadAttachmentUrl={onLoadAttachmentUrl}
          onDownloadAttachment={onDownloadAttachment}
          onNotify={onNotify}
          onClose={handleCloseGallery}
        />
      )}
    </section>
  );
}
