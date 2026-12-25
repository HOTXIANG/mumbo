import { useCallback, useEffect, useRef, useState } from "preact/hooks";
import {
  ATTACHMENT_UPLOAD_LIMITS,
  isAllowedAttachmentMimeType,
  sanitizeUploadFilename,
} from "../attachments.ts";
import type { Attachment } from "../index.ts";
import type { AttachmentVariant } from "../attachments.ts";
import {
  CHAT_AUTO_SCROLL_THRESHOLD_PX,
  canSendComposerDraft,
  collectChannelGalleryAttachmentIds,
  computeImagePreviewSize,
  getActiveLiveStreams,
  getInitials,
  groupChatMessages,
  hasInFlightPendingAttachments,
  tokenizeSafeMessageLinks,
} from "./state.ts";
import type { ToastTone, WebAppViewState } from "./state.ts";
import { ImageGalleryModal } from "./ImageGalleryModal.tsx";
import {
  IconAlert,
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

interface AttachmentThumbnailCardProps {
  attachmentId: string;
  metadata?: Attachment;
  onLoadAttachmentUrl?: ChatPaneProps["onLoadAttachmentUrl"];
  onOpen: (attachmentId: string) => void;
}

function AttachmentThumbnailCard({
  attachmentId,
  metadata,
  onLoadAttachmentUrl,
  onOpen,
}: AttachmentThumbnailCardProps) {
  const [url, setUrl] = useState<string | null>(null);
  const [loading, setLoading] = useState(Boolean(onLoadAttachmentUrl));
  const [failed, setFailed] = useState(false);
  const [retrySeq, setRetrySeq] = useState(0);

  const boundedSize = computeImagePreviewSize(metadata?.width, metadata?.height);

  useEffect(() => {
    if (!onLoadAttachmentUrl) {
      setLoading(false);
      setFailed(true);
      return;
    }
    let active = true;
    setLoading(true);
    setFailed(false);
    void onLoadAttachmentUrl(
      attachmentId,
      "thumb",
      retrySeq > 0 ? { forceRevalidate: true } : undefined,
    )
      .then((nextUrl) => {
        if (!active) return;
        if (nextUrl) {
          setUrl(nextUrl);
          setFailed(false);
        } else {
          setFailed(true);
        }
      })
      .catch(() => {
        if (!active) return;
        setFailed(true);
      })
      .finally(() => {
        if (active) setLoading(false);
      });
    return () => {
      active = false;
    };
  }, [attachmentId, onLoadAttachmentUrl, retrySeq]);

  const cardStyle = !url && boundedSize
    ? { width: `${boundedSize.width}px`, height: `${boundedSize.height}px` }
    : undefined;

  return (
    <div
      class={`chat-attachment-card${url ? " loaded" : " placeholder"}`}
      style={cardStyle}
    >
      {url ? (
        <button
          type="button"
          class="chat-attachment-open-btn"
          onClick={() => onOpen(attachmentId)}
          aria-label="Open image attachment in full-screen gallery"
        >
          <img
            src={url}
            alt="Image attachment"
            class="chat-attachment-img"
            width={boundedSize?.width}
            height={boundedSize?.height}
            loading="lazy"
            draggable={false}
          />
        </button>
      ) : failed ? (
        <button
          type="button"
          class="chat-attachment-fallback"
          onClick={() => setRetrySeq((s) => s + 1)}
          aria-label="Retry loading image attachment"
        >
          <IconAlert size={18} />
          <span>Failed to load</span>
          <span class="chat-attachment-retry-label">
            <IconRefresh size={11} /> Retry
          </span>
        </button>
      ) : (
        <div class="chat-attachment-fallback" aria-label="Loading image attachment">
          <span class={`chat-spinner${loading ? "" : " hidden"}`} aria-hidden="true" />
        </div>
      )}
    </div>
  );
}

const FILE_ACCEPT = ATTACHMENT_UPLOAD_LIMITS.allowedMimeTypes.join(",");

export function ChatPane({
  state,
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
  const [galleryAttachmentId, setGalleryAttachmentId] = useState<string | null>(null);

  const scrollRef = useRef<HTMLDivElement | null>(null);
  const fileInputRef = useRef<HTMLInputElement | null>(null);
  const pinnedRef = useRef(true);
  const dragDepthRef = useRef(0);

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
  const galleryIds = collectChannelGalleryAttachmentIds(entries);
  const galleryInitialIndex = galleryAttachmentId
    ? Math.max(0, galleryIds.indexOf(galleryAttachmentId))
    : 0;

  useEffect(() => {
    const el = scrollRef.current;
    if (!el || !pinnedRef.current) return;
    el.scrollTop = el.scrollHeight;
  }, [entries.length, activeChannelId, pendingAttachments.length]);

  useEffect(() => {
    setIntakeError(null);
    setGalleryAttachmentId(null);
  }, [activeChannelId]);

  const handleScroll = () => {
    const el = scrollRef.current;
    if (!el) return;
    const distance = el.scrollHeight - el.scrollTop - el.clientHeight;
    pinnedRef.current = distance <= CHAT_AUTO_SCROLL_THRESHOLD_PX;
  };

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
          errors.push(`Unsupported file type (${file.type || "unknown"}). Use PNG, JPEG, WebP, or GIF.`);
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
    const imageFiles: File[] = [];
    for (const item of Array.from(e.clipboardData.items)) {
      if (item.kind === "file" && item.type.startsWith("image/")) {
        const file = item.getAsFile();
        if (file) imageFiles.push(file);
      }
    }
    if (imageFiles.length === 0) {
      for (const file of Array.from(e.clipboardData.files)) {
        if (file.type.startsWith("image/")) {
          imageFiles.push(file);
        }
      }
    }
    if (imageFiles.length > 0) {
      e.preventDefault();
      intakeFiles(imageFiles);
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
  };

  const handleOpenGallery = useCallback((attachmentId: string) => {
    setGalleryAttachmentId(attachmentId);
  }, []);

  const handleCloseGallery = useCallback(() => {
    setGalleryAttachmentId(null);
  }, []);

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

  return (
    <section
      class={`chat-pane${isDragOver ? " drag-over" : ""}${pendingAttachments.length > 0 ? " has-pending" : ""}${intakeError ? " has-intake-error" : ""}`}
      aria-label="Room chat"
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
                  <span class={`chat-sender-avatar${group.isSelf ? " self" : ""}`} aria-hidden="true">
                    {getInitials(group.senderName)}
                  </span>
                  <span class="chat-sender-name">{group.senderName}</span>
                  {group.items.length > 0 && (
                    <span class="chat-sender-time">{group.items[0].timeLabel}</span>
                  )}
                </div>
                {group.items.map(({ entry, showTimestamp, timeLabel }) => (
                  <div key={entry.id} class={`chat-item ${group.isSelf ? "self" : "peer"}`}>
                    {entry.body.length > 0 && (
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
                    )}
                    {entry.attachmentIds && entry.attachmentIds.length > 0 && (
                      <div class="chat-attachment-grid">
                        {entry.attachmentIds.map((attId) => (
                          <AttachmentThumbnailCard
                            key={attId}
                            attachmentId={attId}
                            metadata={state.attachmentsById[attId]}
                            onLoadAttachmentUrl={onLoadAttachmentUrl}
                            onOpen={handleOpenGallery}
                          />
                        ))}
                      </div>
                    )}
                    {(entry.status !== "sent" || (showTimestamp && timeLabel !== group.items[0]?.timeLabel)) && (
                      <div class="chat-meta">
                        {entry.status === "pending" && <span>Sending...</span>}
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
                        {showTimestamp && timeLabel !== group.items[0]?.timeLabel && (
                          <span>{timeLabel}</span>
                        )}
                      </div>
                    )}
                  </div>
                ))}
              </div>
            );
          })
        )}
      </div>

      {isDragOver && (
        <div class="chat-drop-overlay" aria-hidden="true">
          <div class="chat-drop-overlay-card">
            <IconImagePlus size={28} />
            <strong>Drop images to attach</strong>
            <span>PNG, JPEG, WebP, or GIF (up to {ATTACHMENT_UPLOAD_LIMITS.maxAttachmentsPerMessage} per message)</span>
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
                  : "Attach images (PNG, JPEG, WebP, GIF)"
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
                  : `Message #${activeChannel?.name ?? "channel"}...`
                : "Join channel to send messages..."
            }
            onInput={(e) => setDraft((e.currentTarget as HTMLTextAreaElement).value)}
            onPaste={handlePaste}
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
            disabled={!canSend}
            onClick={submitDraft}
            aria-label="Send message"
            title={inFlightUploads ? "Waiting for uploads to finish" : "Send message"}
          >
            <IconSend />
          </button>
        </div>
      </div>

      {galleryAttachmentId && galleryIds.length > 0 && onLoadAttachmentUrl && (
        <ImageGalleryModal
          attachmentIds={galleryIds}
          initialIndex={galleryInitialIndex}
          metadataById={state.attachmentsById}
          onLoadAttachmentUrl={onLoadAttachmentUrl}
          onDownloadAttachment={onDownloadAttachment}
          onNotify={onNotify}
          onClose={handleCloseGallery}
        />
      )}
    </section>
  );
}
