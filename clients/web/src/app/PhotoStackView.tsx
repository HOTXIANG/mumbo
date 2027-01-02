import { Component } from "preact";
import { useCallback, useEffect, useRef, useState } from "preact/hooks";
import {
  IDLE_ORIGINAL_DOWNLOAD_STATE,
  evaluateQuickLookOpenGate,
  formatOriginalDownloadAriaLabel,
  getExpiredMediaCopy,
  isHdrAttachment,
  isLivePhotoAttachment,
  resolveLivePhotoAudioPolicy,
} from "../attachments.ts";
import type { Attachment, AttachmentVariant, OriginalDownloadState } from "../index.ts";
import {
  CHAT_IMAGE_FALLBACK_HEIGHT_PX,
  CHAT_IMAGE_FALLBACK_WIDTH_PX,
  rememberImageSize,
  resolveChatImageSize,
} from "./state.ts";
import {
  IMESSAGE_PHOTO_STACK_METRICS,
  INITIAL_WHEEL_FLIP_STATE,
  clampContextMenuPosition,
  clampStackIndex,
  clipRectToViewport,
  cycleStackIndex,
  getPhotoStackLayerTransform,
  getVisibleStackLayers,
  nextStackInteractionLockAfterDragEnd,
  reducePhotoStackWheelFlip,
  sampleCornerPatchGradient,
  shouldBlockQuickLookSpaceKey,
  shouldCommitStackSwipe,
  shouldEngageStackDrag,
} from "./imessage.ts";
import type {
  RectLike,
  ThumbnailFrameRegistry,
  WheelFlipAccumulatorState,
} from "./imessage.ts";
import {
  IconAlert,
  IconChevronLeft,
  IconChevronRight,
  IconClockHistory,
  IconCopy,
  IconEye,
  IconGrid,
  IconLivePhoto,
  IconLivePhotoPlay,
  IconRefresh,
  IconSpeaker,
  IconSpeakerOff,
  IconStack,
} from "./Icons.tsx";

export interface PhotoOpenPayload {
  attachmentId: string;
  groupIds?: readonly string[];
  originRect: RectLike | null;
  fillsBounds?: boolean;
  triggerElement: HTMLElement | null;
}

export interface PhotoContextMenuRequest {
  event: MouseEvent;
  messageId?: string;
  attachmentId: string;
  isExpired: boolean;
  canCopyImage: boolean;
  canOpenQuickLook: boolean;
  layoutToggle: "show_as_grid" | "show_as_stack" | null;
  triggerEl: HTMLElement | null;
  onCopyImage: () => void;
  onOpenQuickLook: () => void;
  onToggleLayout?: () => void;
}

export interface PhotoStackViewProps {
  messageId?: string;
  attachmentIds: readonly string[];
  metadataById: Record<string, Attachment>;
  originalDownloadStatesById?: Readonly<Record<string, OriginalDownloadState>>;
  cacheEpoch?: number;
  isSelf: boolean;
  showsSingleTail?: boolean;
  retentionSeconds?: number | null;
  isVoiceCallActive?: boolean;
  isDeafened?: boolean;
  locale?: string;
  thumbnailFrameRegistry?: ThumbnailFrameRegistry | null;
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
  onDownloadAttachment?: (
    attachmentId: string,
  ) => Promise<{ blob: Blob; filename: string; mimeType: string } | null>;
  onNotify?: (tone: "info" | "success" | "error", title: string, detail?: string) => void;
  onOpen: (payload: PhotoOpenPayload) => void;
  /**
   * Optional unified message context-menu handler supplied by `ChatPane` so
   * right-clicking any single image, stacked photo deck, grid tile, or expired
   * image opens one unified menu combining reactions/message actions with image actions.
   */
  onPhotoContextMenu?: (request: PhotoContextMenuRequest) => void;
  onStackDragChange?: (dragging: boolean) => void;
  onStackInteractionLockChange?: (locked: boolean) => void;
}

interface PhotoContextMenuState {
  attachmentId: string;
  x: number;
  y: number;
  showViewToggle: boolean;
  currentMode: "stack" | "grid";
  triggerEl: HTMLElement | null;
}

let tailGradientCounter = 0;

// Shared IntersectionObserver for lazy visibility gating on offscreen photo stacks.
const visibilityCallbacks = new WeakMap<Element, (visible: boolean) => void>();
let sharedVisibilityObserver: IntersectionObserver | null = null;
let sharedObserverRefCount = 0;

function getSharedVisibilityObserver(): IntersectionObserver | null {
  if (typeof IntersectionObserver === "undefined") return null;
  if (!sharedVisibilityObserver) {
    sharedVisibilityObserver = new IntersectionObserver(
      (entries) => {
        for (const entry of entries) {
          const cb = visibilityCallbacks.get(entry.target);
          if (cb) cb(entry.isIntersecting || entry.intersectionRatio > 0);
        }
      },
      { rootMargin: "320px 0px" },
    );
  }
  return sharedVisibilityObserver;
}

function useStackVisibility(ref: { readonly current: HTMLElement | null }): boolean {
  const [hasEnteredViewport, setHasEnteredViewport] = useState<boolean>(
    () => typeof IntersectionObserver === "undefined",
  );

  useEffect(() => {
    if (hasEnteredViewport) return;
    const el = ref.current;
    if (!el) return;
    const observer = getSharedVisibilityObserver();
    if (!observer) {
      setHasEnteredViewport(true);
      return;
    }
    sharedObserverRefCount += 1;
    visibilityCallbacks.set(el, (visible) => {
      if (visible) {
        setHasEnteredViewport(true);
      }
    });
    observer.observe(el);
    return () => {
      visibilityCallbacks.delete(el);
      observer.unobserve(el);
      sharedObserverRefCount = Math.max(0, sharedObserverRefCount - 1);
      if (sharedObserverRefCount === 0 && sharedVisibilityObserver) {
        sharedVisibilityObserver.disconnect();
        sharedVisibilityObserver = null;
      }
    };
  }, [ref, hasEnteredViewport]);

  return hasEnteredViewport;
}

function arePhotoStackPropsEqual(prev: PhotoStackViewProps, next: PhotoStackViewProps): boolean {
  if (
    prev.messageId !== next.messageId ||
    prev.onPhotoContextMenu !== next.onPhotoContextMenu ||
    prev.cacheEpoch !== next.cacheEpoch ||
    prev.isSelf !== next.isSelf ||
    prev.showsSingleTail !== next.showsSingleTail ||
    prev.retentionSeconds !== next.retentionSeconds ||
    prev.isVoiceCallActive !== next.isVoiceCallActive ||
    prev.isDeafened !== next.isDeafened ||
    prev.locale !== next.locale ||
    prev.thumbnailFrameRegistry !== next.thumbnailFrameRegistry ||
    prev.attachmentIds.length !== next.attachmentIds.length
  ) {
    return false;
  }
  for (let i = 0; i < prev.attachmentIds.length; i += 1) {
    const id = prev.attachmentIds[i];
    if (id !== next.attachmentIds[i]) return false;
    if (prev.metadataById[id] !== next.metadataById[id]) return false;
    if (prev.originalDownloadStatesById?.[id] !== next.originalDownloadStatesById?.[id]) {
      return false;
    }
  }
  return true;
}

function sampleImageCornerGradient(
  imgEl: HTMLImageElement | null,
  isSelf: boolean,
): { topColor: string; bottomColor: string } | null {
  if (!imgEl || typeof document === "undefined") return null;
  const nw = imgEl.naturalWidth;
  const nh = imgEl.naturalHeight;
  if (!nw || !nh) return null;
  try {
    const patchW = Math.min(16, nw);
    const patchH = Math.min(16, nh);
    const canvas = document.createElement("canvas");
    canvas.width = patchW;
    canvas.height = patchH;
    const ctx = canvas.getContext("2d");
    if (!ctx) return null;
    const rtl =
      typeof document.documentElement?.dir === "string" &&
      document.documentElement.dir.toLowerCase() === "rtl";
    const onRightEdge = rtl ? !isSelf : isSelf;
    const srcX = onRightEdge ? nw - patchW : 0;
    const srcY = nh - patchH;
    ctx.drawImage(imgEl, srcX, srcY, patchW, patchH, 0, 0, patchW, patchH);
    const data = ctx.getImageData(0, 0, patchW, patchH).data;
    return sampleCornerPatchGradient(data, patchW, patchH, { isSelf: false, rtl: false });
  } catch {
    // CORS/tainted canvas or restricted runtime — fall back cleanly.
    return null;
  }
}

function SinglePhotoTail({
  isSelf,
  gradient,
}: {
  isSelf: boolean;
  gradient: { topColor: string; bottomColor: string } | null;
}) {
  const gradIdRef = useRef<string>("");
  if (!gradIdRef.current) {
    tailGradientCounter += 1;
    gradIdRef.current = `mumbo-img-tail-grad-${tailGradientCounter}`;
  }
  const gradId = gradIdRef.current;
  return (
    <svg
      class={`chat-bubble-tail chat-single-photo-tail${isSelf ? " self" : " peer"}`}
      width="9"
      height="12"
      viewBox="0 0 9 12"
      aria-hidden="true"
    >
      {gradient && (
        <defs>
          <linearGradient id={gradId} x1="0" y1="0" x2="0" y2="1">
            <stop offset="0%" stop-color={gradient.topColor} />
            <stop offset="100%" stop-color={gradient.bottomColor} />
          </linearGradient>
        </defs>
      )}
      <path
        class="chat-single-photo-tail-fill"
        d="M0 0 H2 V0.5 C2 5.9 5.36 9.46 9 11 C5.36 11.85 2.28 10.65 0.4 8.9 L0 11.5 Z"
        style={gradient ? { fill: `url(#${gradId})` } : undefined}
      />
      <path
        class="chat-single-photo-tail-stroke"
        d="M2 0.5 C2 5.9 5.36 9.46 9 11 C5.36 11.85 2.28 10.65 0.4 8.9"
        fill="none"
      />
    </svg>
  );
}

function PhotoContextMenu({
  menu,
  canCopy,
  onCopy,
  onOpenQuickLook,
  onToggleMode,
  onClose,
}: {
  menu: PhotoContextMenuState;
  canCopy: boolean;
  onCopy: () => void;
  onOpenQuickLook: () => void;
  onToggleMode?: () => void;
  onClose: () => void;
}) {
  const menuRef = useRef<HTMLDivElement | null>(null);
  const vw = typeof window !== "undefined" ? window.innerWidth : 1024;
  const vh = typeof window !== "undefined" ? window.innerHeight : 768;
  const estHeight = menu.showViewToggle ? 116 : 80;
  const pos = clampContextMenuPosition(menu.x, menu.y, 188, estHeight, vw, vh);

  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        e.preventDefault();
        e.stopPropagation();
        onClose();
      }
    };
    const onOutside = (e: MouseEvent) => {
      const target = e.target;
      if (target instanceof Node && menuRef.current?.contains(target)) return;
      onClose();
    };
    window.addEventListener("keydown", onKeyDown, true);
    window.addEventListener("mousedown", onOutside, true);
    return () => {
      window.removeEventListener("keydown", onKeyDown, true);
      window.removeEventListener("mousedown", onOutside, true);
    };
  }, [onClose]);

  return (
    <div
      ref={menuRef}
      class="channel-context-menu chat-photo-context-menu"
      role="menu"
      aria-label="Photo actions"
      style={{ left: `${pos.left}px`, top: `${pos.top}px` }}
      onClick={(e) => e.stopPropagation()}
    >
      <button
        type="button"
        role="menuitem"
        class="chat-plus-menu-item chat-msg-context-item"
        disabled={!canCopy}
        onClick={() => {
          onCopy();
          onClose();
        }}
      >
        <IconCopy size={14} />
        <span>Copy Image</span>
      </button>
      <button
        type="button"
        role="menuitem"
        class="chat-plus-menu-item chat-msg-context-item"
        onClick={() => {
          onOpenQuickLook();
          onClose();
        }}
      >
        <IconEye size={14} />
        <span>Open in Quick Look</span>
      </button>
      {menu.showViewToggle && onToggleMode && (
        <>
          <div class="chat-plus-menu-divider" role="separator" />
          <button
            type="button"
            role="menuitem"
            class="chat-plus-menu-item chat-msg-context-item"
            onClick={() => {
              onToggleMode();
              onClose();
            }}
          >
            {menu.currentMode === "stack" ? <IconGrid size={14} /> : <IconStack size={14} />}
            <span>{menu.currentMode === "stack" ? "Show as Grid" : "Show as Stack"}</span>
          </button>
        </>
      )}
    </div>
  );
}

function usePrefersReducedMotion(): boolean {
  const [reduced, setReduced] = useState(() =>
    typeof window !== "undefined" && typeof window.matchMedia === "function"
      ? window.matchMedia("(prefers-reduced-motion: reduce)").matches
      : false,
  );
  useEffect(() => {
    if (typeof window === "undefined" || typeof window.matchMedia !== "function") return;
    const mq = window.matchMedia("(prefers-reduced-motion: reduce)");
    const onChange = (e: MediaQueryListEvent) => setReduced(e.matches);
    mq.addEventListener("change", onChange);
    return () => mq.removeEventListener("change", onChange);
  }, []);
  return reduced;
}

function resolveOriginalState(
  attachmentId: string,
  statesById?: Readonly<Record<string, OriginalDownloadState>>,
): OriginalDownloadState {
  return statesById?.[attachmentId] ?? IDLE_ORIGINAL_DOWNLOAD_STATE;
}

function LiveBadgePill({
  playing = false,
  compact = false,
  inline = false,
}: {
  playing?: boolean;
  compact?: boolean;
  inline?: boolean;
}) {
  return (
    <span
      class={`chat-media-badge-live${compact ? " compact" : ""}${inline ? " inline" : ""}${playing ? " playing" : ""}`}
      aria-hidden="true"
    >
      {playing ? (
        <IconLivePhotoPlay size={compact ? 10 : 11} />
      ) : (
        <IconLivePhoto size={compact ? 10 : 11} />
      )}
      <span>LIVE</span>
    </span>
  );
}

function HdrBadgePill({
  compact = false,
  inline = false,
}: {
  compact?: boolean;
  inline?: boolean;
}) {
  return (
    <span
      class={`chat-media-badge-hdr${compact ? " compact" : ""}${inline ? " inline" : ""}`}
      aria-hidden="true"
    >
      HDR
    </span>
  );
}

function LiveAudioToggleButton({
  muted,
  compact = false,
  locale,
  onToggle,
}: {
  muted: boolean;
  compact?: boolean;
  locale?: string;
  onToggle: () => void;
}) {
  const copy = getExpiredMediaCopy(locale);
  const label = muted ? copy.unmuteLivePhotoLabel : copy.muteLivePhotoLabel;
  return (
    <button
      type="button"
      class={`chat-live-audio-toggle${compact ? " compact" : ""}`}
      aria-label={label}
      aria-pressed={!muted}
      title={label}
      onClick={(e) => {
        e.stopPropagation();
        onToggle();
      }}
    >
      {muted ? (
        <IconSpeakerOff size={compact ? 10 : 12} />
      ) : (
        <IconSpeaker size={compact ? 10 : 12} />
      )}
    </button>
  );
}

export function ExpiredMediaPlaceholder({
  compact = false,
  retentionSeconds,
  locale,
}: {
  compact?: boolean;
  retentionSeconds?: number | null;
  locale?: string;
}) {
  const copy = getExpiredMediaCopy(locale);
  const retentionText = compact ? null : copy.formatRetention(retentionSeconds);
  return (
    <div
      class={`chat-attachment-expired${compact ? " compact" : ""}`}
      role="img"
      aria-label={retentionText ? `${copy.ariaLabel}. ${retentionText}` : copy.ariaLabel}
    >
      <IconClockHistory size={compact ? 18 : 22} className="chat-attachment-expired-icon" />
      <span class="chat-attachment-expired-title">{copy.title}</span>
      {retentionText && <span class="chat-attachment-expired-retention">{retentionText}</span>}
    </div>
  );
}

function useLivePhotoHoverPlayback({
  attachmentId,
  enabled,
  isVoiceCallActive,
  isDeafened,
  onLoadLiveVideoUrl,
  onReleaseLiveVideoUrl,
}: {
  attachmentId: string;
  enabled: boolean;
  isVoiceCallActive: boolean;
  isDeafened: boolean;
  onLoadLiveVideoUrl?: (attachmentId: string) => Promise<string | null>;
  onReleaseLiveVideoUrl?: (attachmentId: string) => void;
}) {
  const [videoUrl, setVideoUrl] = useState<string | null>(null);
  const [isPlaying, setIsPlaying] = useState(false);
  const [videoFailed, setVideoFailed] = useState(false);
  const [hasExplicitUserUnmute, setHasExplicitUserUnmute] = useState(false);
  const [hasExplicitUserMute, setHasExplicitUserMute] = useState(false);
  const videoRef = useRef<HTMLVideoElement | null>(null);
  const playTokenRef = useRef(0);
  const activeIdRef = useRef(attachmentId);
  const leasedIdRef = useRef<string | null>(null);
  const releaseCbRef = useRef(onReleaseLiveVideoUrl);

  activeIdRef.current = attachmentId;
  releaseCbRef.current = onReleaseLiveVideoUrl;

  const stopPlayback = useCallback((releaseSource = true, targetId?: string) => {
    playTokenRef.current += 1;
    const video = videoRef.current;
    if (video) {
      try {
        video.pause();
        video.removeAttribute("src");
        video.load();
      } catch {
        // Ignore media teardown errors in headless or restricted runtimes.
      }
    }
    setIsPlaying(false);
    setHasExplicitUserUnmute(false);
    setHasExplicitUserMute(false);
    if (releaseSource) {
      setVideoUrl(null);
      const leasedId = leasedIdRef.current;
      if (leasedId && (!targetId || leasedId === targetId)) {
        leasedIdRef.current = null;
        releaseCbRef.current?.(leasedId);
      }
    }
  }, []);

  const startPlayback = useCallback(() => {
    if (!enabled || !onLoadLiveVideoUrl || videoFailed) return;
    const token = ++playTokenRef.current;
    const requestedId = attachmentId;
    void onLoadLiveVideoUrl(requestedId)
      .then((nextUrl) => {
        if (!nextUrl) {
          if (playTokenRef.current === token && activeIdRef.current === requestedId) {
            setVideoFailed(true);
          }
          return;
        }
        if (playTokenRef.current !== token || activeIdRef.current !== requestedId) {
          releaseCbRef.current?.(requestedId);
          return;
        }
        if (leasedIdRef.current === requestedId) {
          releaseCbRef.current?.(requestedId);
        } else {
          if (leasedIdRef.current) {
            releaseCbRef.current?.(leasedIdRef.current);
          }
          leasedIdRef.current = requestedId;
        }
        setVideoUrl(nextUrl);
        setIsPlaying(true);
      })
      .catch(() => {
        if (playTokenRef.current !== token || activeIdRef.current !== requestedId) return;
        setVideoFailed(true);
      });
  }, [attachmentId, enabled, onLoadLiveVideoUrl, videoFailed]);

  useEffect(() => {
    const idForEffect = attachmentId;
    setVideoFailed(false);
    setVideoUrl(null);
    return () => {
      stopPlayback(true, idForEffect);
    };
  }, [attachmentId, stopPlayback]);

  useEffect(() => {
    if (!enabled && (isPlaying || videoUrl)) {
      stopPlayback(true);
    }
  }, [enabled, isPlaying, videoUrl, stopPlayback]);

  const audioPolicy = resolveLivePhotoAudioPolicy({
    isVoiceCallActive,
    isDeafened,
    isHoverTriggered: true,
    hasExplicitUserUnmute,
    hasExplicitUserMute,
  });

  useEffect(() => {
    const video = videoRef.current;
    if (!video) return;
    video.muted = audioPolicy.effectiveMuted;
  }, [audioPolicy.effectiveMuted, videoUrl]);

  useEffect(() => {
    const video = videoRef.current;
    if (!video || !isPlaying || !videoUrl) return;
    video.muted = audioPolicy.effectiveMuted;
    const playPromise = video.play();
    if (playPromise && typeof playPromise.catch === "function") {
      playPromise.catch(() => {
        if (isPlaying) {
          setIsPlaying(false);
          setVideoFailed(true);
        }
      });
    }
  }, [audioPolicy.effectiveMuted, isPlaying, videoUrl]);

  const toggleAudio = useCallback(() => {
    if (audioPolicy.effectiveMuted) {
      setHasExplicitUserUnmute(true);
      setHasExplicitUserMute(false);
    } else {
      setHasExplicitUserUnmute(false);
      setHasExplicitUserMute(true);
    }
  }, [audioPolicy.effectiveMuted]);

  const handleVideoError = useCallback(() => {
    setVideoFailed(true);
    stopPlayback(true);
  }, [stopPlayback]);

  const handleVideoEnded = useCallback(() => {
    stopPlayback(true);
  }, [stopPlayback]);

  return {
    videoRef,
    videoUrl,
    isPlaying: isPlaying && Boolean(videoUrl) && !videoFailed,
    muted: audioPolicy.effectiveMuted,
    startPlayback,
    stopPlayback,
    toggleAudio,
    handleVideoError,
    handleVideoEnded,
  };
}

function OriginalDownloadBadge({
  state,
  compact = false,
  onRetry,
}: {
  state: OriginalDownloadState;
  compact?: boolean;
  onRetry?: () => void;
}) {
  if (state.status === "expired") {
    return null;
  }
  if (state.status === "downloading") {
    return (
      <span
        class={`chat-original-badge downloading${compact ? " compact" : ""}`}
        aria-hidden="true"
      >
        <span class="chat-original-spinner" aria-hidden="true" />
        <span>Downloading…</span>
      </span>
    );
  }
  if (state.status === "failed") {
    return (
      <button
        type="button"
        class={`chat-original-badge failed${compact ? " compact" : ""}`}
        title={state.errorMessage}
        aria-label={`Retry downloading full-resolution image (${state.errorMessage})`}
        onClick={(e) => {
          e.stopPropagation();
          onRetry?.();
        }}
      >
        <IconRefresh size={10} />
        <span>Retry</span>
      </button>
    );
  }
  return null;
}

function useAttachmentThumbUrl(
  attachmentId: string,
  onLoadAttachmentUrl?: PhotoStackViewProps["onLoadAttachmentUrl"],
  retrySeq = 0,
  cacheEpoch = 0,
  enabled = true,
): { url: string | null; loading: boolean; failed: boolean } {
  const [url, setUrl] = useState<string | null>(null);
  const [loading, setLoading] = useState(enabled && Boolean(onLoadAttachmentUrl));
  const [failed, setFailed] = useState(false);

  useEffect(() => {
    if (!enabled) {
      setLoading(false);
      setFailed(false);
      return;
    }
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
  }, [attachmentId, onLoadAttachmentUrl, retrySeq, cacheEpoch, enabled]);

  return { url, loading, failed };
}

function resolveLiveElementRect(el: HTMLElement | null): RectLike | null {
  if (!el) return null;
  const r = el.getBoundingClientRect();
  const raw: RectLike = { left: r.left, top: r.top, width: r.width, height: r.height };
  if (typeof window === "undefined") return raw;
  return clipRectToViewport(raw, {
    left: 0,
    top: 0,
    width: window.innerWidth,
    height: window.innerHeight,
  });
}

function SinglePhotoCard({
  attachmentId,
  metadata,
  originalState,
  cacheEpoch = 0,
  isSelf = false,
  showsTail = false,
  retentionSeconds,
  isVoiceCallActive = false,
  isDeafened = false,
  locale,
  thumbnailFrameRegistry,
  onLoadAttachmentUrl,
  onLoadLiveVideoUrl,
  onReleaseLiveVideoUrl,
  onEnqueueOriginal,
  onRetryOriginal,
  onOpen,
  onContextMenuRequest,
  tileClassName,
  showCaptionOverlay = false,
  isVisible = true,
}: {
  attachmentId: string;
  metadata?: Attachment;
  originalState: OriginalDownloadState;
  cacheEpoch?: number;
  isSelf?: boolean;
  showsTail?: boolean;
  retentionSeconds?: number | null;
  isVoiceCallActive?: boolean;
  isDeafened?: boolean;
  locale?: string;
  thumbnailFrameRegistry?: ThumbnailFrameRegistry | null;
  onLoadAttachmentUrl?: PhotoStackViewProps["onLoadAttachmentUrl"];
  onLoadLiveVideoUrl?: PhotoStackViewProps["onLoadLiveVideoUrl"];
  onReleaseLiveVideoUrl?: PhotoStackViewProps["onReleaseLiveVideoUrl"];
  onEnqueueOriginal?: (attachmentId: string) => void;
  onRetryOriginal?: (attachmentId: string) => void;
  onOpen: (payload: PhotoOpenPayload) => void;
  onContextMenuRequest?: (
    e: MouseEvent,
    attachmentId: string,
    triggerEl: HTMLElement | null,
    isExpired: boolean,
  ) => void;
  tileClassName?: string;
  showCaptionOverlay?: boolean;
  isVisible?: boolean;
}) {
  const isExpired = originalState.status === "expired";
  const isHdr = !isExpired && isHdrAttachment(metadata);
  const isLivePhoto = !isExpired && isLivePhotoAttachment(metadata);

  const [retrySeq, setRetrySeq] = useState(0);
  const [tailGradient, setTailGradient] = useState<{ topColor: string; bottomColor: string } | null>(null);
  const { url: thumbUrl, loading, failed } = useAttachmentThumbUrl(
    attachmentId,
    onLoadAttachmentUrl,
    retrySeq,
    cacheEpoch,
    !isExpired && isVisible,
  );
  const ownerRef = useRef<object>({});
  const triggerRef = useRef<HTMLButtonElement | null>(null);
  const imgRef = useRef<HTMLImageElement | null>(null);
  const displayUrl = isExpired
    ? null
    : originalState.status === "ready"
      ? originalState.objectUrl
      : thumbUrl;

  useEffect(() => {
    if (!thumbnailFrameRegistry || isExpired || !displayUrl) return;
    const owner = ownerRef.current;
    thumbnailFrameRegistry.setResolver(attachmentId, owner, {
      fillsBounds: showCaptionOverlay,
      resolver: () => resolveLiveElementRect(imgRef.current ?? triggerRef.current),
    });
    return () => {
      thumbnailFrameRegistry.unregisterOwner(owner);
    };
  }, [attachmentId, displayUrl, isExpired, showCaptionOverlay, thumbnailFrameRegistry]);

  useEffect(() => {
    if (!showsTail || !displayUrl) {
      setTailGradient(null);
      return;
    }
    const imgEl = imgRef.current;
    if (imgEl && imgEl.complete && imgEl.naturalWidth > 0) {
      setTailGradient(sampleImageCornerGradient(imgEl, isSelf));
    }
  }, [displayUrl, isSelf, showsTail]);

  const livePlayback = useLivePhotoHoverPlayback({
    attachmentId,
    enabled: isLivePhoto && Boolean(displayUrl),
    isVoiceCallActive,
    isDeafened,
    onLoadLiveVideoUrl,
    onReleaseLiveVideoUrl,
  });

  const boundedSize = showCaptionOverlay
    ? null
    : resolveChatImageSize(attachmentId, metadata);

  // Reserve the final size on the first layout pass, before the bitmap decodes,
  // so rows never change height while scrolling.
  const reservedSize =
    boundedSize ??
    (showCaptionOverlay || displayUrl
      ? null
      : { width: CHAT_IMAGE_FALLBACK_WIDTH_PX, height: CHAT_IMAGE_FALLBACK_HEIGHT_PX });
  const cardStyle = reservedSize
    ? {
        width: `${reservedSize.width}px`,
        aspectRatio: `${reservedSize.width} / ${reservedSize.height}`,
      }
    : undefined;
  const sizedClass = reservedSize ? " sized" : "";

  const openOrHandleGate = (el: HTMLElement | null) => {
    const gate = evaluateQuickLookOpenGate(originalState);
    if (gate.kind === "allowed") {
      const liveEntry = thumbnailFrameRegistry?.resolve(attachmentId);
      const originRect = liveEntry
        ? liveEntry.rect
        : resolveLiveElementRect(imgRef.current ?? el);
      onOpen({
        attachmentId,
        originRect,
        fillsBounds: liveEntry ? liveEntry.fillsBounds : showCaptionOverlay,
        triggerElement: el,
      });
      return;
    }
    if (gate.kind === "retry_required") {
      onRetryOriginal?.(attachmentId);
      return;
    }
    if (gate.kind === "blocked_not_ready") {
      onEnqueueOriginal?.(attachmentId);
    }
  };

  const handleKeyDown = (e: KeyboardEvent) => {
    if (e.key === " " || e.code === "Space") {
      const target = e.target as HTMLElement | null;
      if (
        shouldBlockQuickLookSpaceKey({
          isComposing: e.isComposing,
          keyCode: e.keyCode,
          targetTag: target?.tagName,
          targetIsContentEditable: target?.isContentEditable,
          targetRole: target?.getAttribute("role"),
          hasModifier: e.metaKey || e.ctrlKey || e.altKey,
        })
      ) {
        return;
      }
      e.preventDefault();
      e.stopPropagation();
      openOrHandleGate(triggerRef.current);
    }
  };

  if (isExpired) {
    return (
      <div
        class={`chat-attachment-card expired${sizedClass}${tileClassName ? ` ${tileClassName}` : ""}`}
        style={cardStyle}
        data-original-state="expired"
        onContextMenu={(e) => {
          if (!onContextMenuRequest) return;
          e.preventDefault();
          e.stopPropagation();
          onContextMenuRequest(e, attachmentId, e.currentTarget as HTMLElement, true);
        }}
      >
        <ExpiredMediaPlaceholder
          compact={showCaptionOverlay}
          retentionSeconds={retentionSeconds}
          locale={locale}
        />
      </div>
    );
  }

  const isDownloading = originalState.status === "downloading";
  const baseAriaLabel = [
    isLivePhoto ? "Live Photo" : "Image attachment",
    isHdr ? "HDR" : null,
  ]
    .filter(Boolean)
    .join(", ");

  return (
    <div
      class={`chat-attachment-card${sizedClass}${tileClassName ? ` ${tileClassName}` : ""}${displayUrl ? " loaded" : " placeholder"}`}
      style={cardStyle}
      data-original-state={originalState.status}
      onPointerEnter={() => {
        if (isLivePhoto && displayUrl) livePlayback.startPlayback();
      }}
      onPointerLeave={() => {
        if (isLivePhoto) livePlayback.stopPlayback(true);
      }}
      onContextMenu={(e) => {
        if (!onContextMenuRequest) return;
        e.preventDefault();
        e.stopPropagation();
        onContextMenuRequest(
          e,
          attachmentId,
          triggerRef.current ?? (e.currentTarget as HTMLElement),
          false,
        );
      }}
    >
      {displayUrl ? (
        <button
          ref={triggerRef}
          type="button"
          class="chat-attachment-open-btn"
          data-quicklook-trigger="true"
          aria-disabled={isDownloading ? true : undefined}
          onClick={(e) => openOrHandleGate(e.currentTarget as HTMLElement)}
          onKeyDown={handleKeyDown}
          aria-label={formatOriginalDownloadAriaLabel(baseAriaLabel, originalState, locale)}
        >
          <img
            ref={imgRef}
            src={displayUrl}
            alt={baseAriaLabel}
            class={`chat-attachment-img${isHdr ? " chat-hdr-media" : ""}`}
            width={boundedSize?.width}
            height={boundedSize?.height}
            loading="lazy"
            draggable={false}
            onLoad={(e) => {
              const img = e.currentTarget as HTMLImageElement;
              rememberImageSize(attachmentId, img.naturalWidth, img.naturalHeight);
              if (showsTail) {
                setTailGradient(sampleImageCornerGradient(img, isSelf));
              }
            }}
          />
          {isLivePhoto && (
            <video
              ref={livePlayback.videoRef}
              src={livePlayback.videoUrl ?? undefined}
              class={`chat-live-video${livePlayback.isPlaying ? " playing" : ""}`}
              playsInline
              muted={livePlayback.muted}
              preload="none"
              aria-hidden="true"
              onError={livePlayback.handleVideoError}
              onEnded={livePlayback.handleVideoEnded}
            />
          )}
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

      {/* Non-nested sibling badges so Retry / audio <button>s never nest inside open <button>. */}
      {displayUrl && isLivePhoto && (
        <LiveBadgePill playing={livePlayback.isPlaying} compact={showCaptionOverlay} />
      )}
      {displayUrl && isHdr && <HdrBadgePill compact={showCaptionOverlay} />}
      {displayUrl && isLivePhoto && livePlayback.isPlaying && (
        <LiveAudioToggleButton
          muted={livePlayback.muted}
          compact={showCaptionOverlay}
          locale={locale}
          onToggle={livePlayback.toggleAudio}
        />
      )}
      {displayUrl && (
        <OriginalDownloadBadge
          state={originalState}
          compact={showCaptionOverlay}
          onRetry={() => onRetryOriginal?.(attachmentId)}
        />
      )}
      {showsTail && displayUrl && !showCaptionOverlay && (
        <SinglePhotoTail isSelf={isSelf} gradient={tailGradient} />
      )}
    </div>
  );
}

function StackLayerImage({
  attachmentId,
  metadata,
  originalState,
  cacheEpoch = 0,
  retentionSeconds,
  locale,
  onLoadAttachmentUrl,
  liveVideoRef,
  liveVideoUrl,
  liveVideoPlaying,
  liveVideoMuted,
  onLiveVideoError,
  onLiveVideoEnded,
  isVisible = true,
}: {
  attachmentId: string;
  metadata?: Attachment;
  originalState: OriginalDownloadState;
  cacheEpoch?: number;
  retentionSeconds?: number | null;
  locale?: string;
  onLoadAttachmentUrl?: PhotoStackViewProps["onLoadAttachmentUrl"];
  liveVideoRef?: { current: HTMLVideoElement | null };
  liveVideoUrl?: string | null;
  liveVideoPlaying?: boolean;
  liveVideoMuted?: boolean;
  onLiveVideoError?: () => void;
  onLiveVideoEnded?: () => void;
  isVisible?: boolean;
}) {
  const isExpired = originalState.status === "expired";
  const isHdr = !isExpired && isHdrAttachment(metadata);
  const [retrySeq, setRetrySeq] = useState(0);
  const { url: thumbUrl, loading, failed } = useAttachmentThumbUrl(
    attachmentId,
    onLoadAttachmentUrl,
    retrySeq,
    cacheEpoch,
    !isExpired && isVisible,
  );
  if (isExpired) {
    return (
      <ExpiredMediaPlaceholder
        compact
        retentionSeconds={retentionSeconds}
        locale={locale}
      />
    );
  }
  const displayUrl = originalState.status === "ready" ? originalState.objectUrl : thumbUrl;
  if (displayUrl) {
    return (
      <>
        <img
          src={displayUrl}
          alt={isHdr ? "Image attachment, HDR" : "Image attachment"}
          class={`chat-stack-img${isHdr ? " chat-hdr-media" : ""}`}
          loading="lazy"
          draggable={false}
        />
        {liveVideoRef && (
          <video
            ref={liveVideoRef}
            src={liveVideoUrl ?? undefined}
            class={`chat-live-video${liveVideoPlaying ? " playing" : ""}`}
            playsInline
            muted={Boolean(liveVideoMuted)}
            preload="none"
            aria-hidden="true"
            onError={onLiveVideoError}
            onEnded={onLiveVideoEnded}
          />
        )}
      </>
    );
  }
  if (failed) {
    return (
      <button
        type="button"
        class="chat-attachment-fallback"
        onClick={(e) => {
          e.stopPropagation();
          setRetrySeq((s) => s + 1);
        }}
        aria-label="Retry loading image attachment"
      >
        <IconAlert size={18} />
        <span>Failed to load</span>
      </button>
    );
  }
  return (
    <div class="chat-attachment-fallback" aria-label="Loading image attachment">
      <span class={`chat-spinner${loading ? "" : " hidden"}`} aria-hidden="true" />
    </div>
  );
}

function PhotoStackViewInner({
  messageId,
  attachmentIds,
  metadataById,
  originalDownloadStatesById,
  cacheEpoch = 0,
  isSelf,
  showsSingleTail = false,
  retentionSeconds,
  isVoiceCallActive = false,
  isDeafened = false,
  locale,
  thumbnailFrameRegistry,
  onLoadAttachmentUrl,
  onLoadLiveVideoUrl,
  onReleaseLiveVideoUrl,
  onEnqueueOriginal,
  onRetryOriginal,
  onDownloadAttachment,
  onNotify,
  onOpen,
  onPhotoContextMenu,
  onStackDragChange,
  onStackInteractionLockChange,
}: PhotoStackViewProps) {
  const [mode, setMode] = useState<"stack" | "grid">("stack");
  const [activeIndex, setActiveIndex] = useState(0);
  const [dragOffsetX, setDragOffsetX] = useState(0);
  const [isDragging, setIsDragging] = useState(false);
  const [contextMenu, setContextMenu] = useState<PhotoContextMenuState | null>(null);

  const reducedMotion = usePrefersReducedMotion();
  const rootRef = useRef<HTMLDivElement | null>(null);
  const isVisible = useStackVisibility(rootRef);
  const stackOwnerRef = useRef<object>({});
  const frontCardRef = useRef<HTMLDivElement | null>(null);
  const dragStartRef = useRef<{ x: number; y: number; pointerId: number } | null>(null);
  const isPointerHoveredRef = useRef(false);
  const wheelStateRef = useRef<WheelFlipAccumulatorState>(INITIAL_WHEEL_FLIP_STATE);
  const didSwipeRef = useRef(false);

  const copyAttachmentById = useCallback(
    async (attachmentId: string) => {
      if (
        !onDownloadAttachment ||
        typeof navigator === "undefined" ||
        typeof navigator.clipboard?.write !== "function" ||
        typeof ClipboardItem === "undefined"
      ) {
        onNotify?.("error", "Copy unavailable", "Browser blocked copying images.");
        return;
      }
      try {
        const file = await onDownloadAttachment(attachmentId);
        if (!file) {
          onNotify?.("error", "Copy failed", "Unable to fetch image.");
          return;
        }
        await navigator.clipboard.write([new ClipboardItem({ [file.mimeType]: file.blob })]);
        onNotify?.("success", "Image copied");
      } catch {
        onNotify?.("error", "Copy unavailable", "Browser blocked copying this image format.");
      }
    },
    [onDownloadAttachment, onNotify],
  );

  const openAttachmentById = useCallback(
    (
      attachmentId: string,
      triggerEl: HTMLElement | null,
      groupIds?: readonly string[],
      fallbackFillsBounds = false,
    ) => {
      const targetState = resolveOriginalState(attachmentId, originalDownloadStatesById);
      const gate = evaluateQuickLookOpenGate(targetState);
      if (gate.kind === "allowed") {
        const liveEntry = thumbnailFrameRegistry?.resolve(attachmentId);
        const originRect = liveEntry
          ? liveEntry.rect
          : resolveLiveElementRect(triggerEl);
        onOpen({
          attachmentId,
          ...(groupIds ? { groupIds } : {}),
          originRect,
          fillsBounds: liveEntry ? liveEntry.fillsBounds : fallbackFillsBounds,
          triggerElement: triggerEl,
        });
        return;
      }
      if (gate.kind === "retry_required") {
        onRetryOriginal?.(attachmentId);
        return;
      }
      if (gate.kind === "blocked_not_ready") {
        onEnqueueOriginal?.(attachmentId);
      }
    },
    [
      onEnqueueOriginal,
      onOpen,
      onRetryOriginal,
      originalDownloadStatesById,
      thumbnailFrameRegistry,
    ],
  );

  const canCopyImage =
    Boolean(onDownloadAttachment) &&
    typeof navigator !== "undefined" &&
    typeof navigator.clipboard?.write === "function" &&
    typeof ClipboardItem !== "undefined";

  const count = attachmentIds.length;
  const safeIndex = clampStackIndex(activeIndex, count);
  const frontId = count > 0 ? attachmentIds[safeIndex] : "";
  const frontMeta = frontId ? metadataById[frontId] : undefined;
  const frontOriginalState = frontId
    ? resolveOriginalState(frontId, originalDownloadStatesById)
    : IDLE_ORIGINAL_DOWNLOAD_STATE;
  const frontIsExpired = frontOriginalState.status === "expired";
  const frontIsHdr = !frontIsExpired && isHdrAttachment(frontMeta);
  const frontIsLivePhoto = !frontIsExpired && isLivePhotoAttachment(frontMeta);

  const stackLivePlayback = useLivePhotoHoverPlayback({
    attachmentId: frontId,
    enabled: count > 1 && mode === "stack" && frontIsLivePhoto,
    isVoiceCallActive,
    isDeafened,
    onLoadLiveVideoUrl,
    onReleaseLiveVideoUrl,
  });

  useEffect(() => {
    if (activeIndex !== safeIndex) {
      setActiveIndex(safeIndex);
    }
  }, [activeIndex, safeIndex]);

  useEffect(() => {
    if (!thumbnailFrameRegistry || count <= 1 || mode !== "stack" || !frontId || frontIsExpired) {
      return;
    }
    const owner = stackOwnerRef.current;
    const resolveFront = () => resolveLiveElementRect(frontCardRef.current);
    thumbnailFrameRegistry.setResolver(frontId, owner, {
      fillsBounds: true,
      resolver: resolveFront,
    });
    for (const attId of attachmentIds) {
      if (attId === frontId) continue;
      thumbnailFrameRegistry.setResolver(attId, owner, {
        fillsBounds: true,
        isFallback: true,
        resolver: resolveFront,
      });
    }
    return () => {
      thumbnailFrameRegistry.unregisterOwner(owner);
    };
  }, [attachmentIds, count, frontId, frontIsExpired, mode, thumbnailFrameRegistry]);

  useEffect(() => {
    return () => {
      onStackDragChange?.(false);
      onStackInteractionLockChange?.(false);
    };
  }, [onStackDragChange, onStackInteractionLockChange]);

  if (count === 0) return null;

  // Single image: frameless edge-to-edge card preserving true aspect ratio + 0.75px inner stroke + optional bubble tail.
  if (count === 1) {
    const id = attachmentIds[0];
    return (
      <div
        ref={rootRef}
        class={`chat-single-photo${isSelf ? " self" : " peer"}${showsSingleTail ? " has-tail" : ""}`}
      >
        <SinglePhotoCard
          attachmentId={id}
          metadata={metadataById[id]}
          originalState={resolveOriginalState(id, originalDownloadStatesById)}
          cacheEpoch={cacheEpoch}
          isSelf={isSelf}
          showsTail={showsSingleTail}
          retentionSeconds={retentionSeconds}
          isVoiceCallActive={isVoiceCallActive}
          isDeafened={isDeafened}
          locale={locale}
          thumbnailFrameRegistry={thumbnailFrameRegistry}
          isVisible={isVisible}
          onLoadAttachmentUrl={onLoadAttachmentUrl}
          onLoadLiveVideoUrl={onLoadLiveVideoUrl}
          onReleaseLiveVideoUrl={onReleaseLiveVideoUrl}
          onEnqueueOriginal={onEnqueueOriginal}
          onRetryOriginal={onRetryOriginal}
          onOpen={onOpen}
          onContextMenuRequest={(e, attId, triggerEl, isExpiredCard) => {
            if (onPhotoContextMenu) {
              onPhotoContextMenu({
                event: e,
                messageId,
                attachmentId: attId,
                isExpired: isExpiredCard,
                canCopyImage: canCopyImage && !isExpiredCard,
                canOpenQuickLook: !isExpiredCard,
                layoutToggle: null,
                triggerEl,
                onCopyImage: () => void copyAttachmentById(attId),
                onOpenQuickLook: () => openAttachmentById(attId, triggerEl, undefined, false),
              });
              return;
            }
            if (isExpiredCard) return;
            setContextMenu({
              attachmentId: attId,
              x: e.clientX,
              y: e.clientY,
              showViewToggle: false,
              currentMode: "stack",
              triggerEl,
            });
          }}
        />
        {contextMenu && (
          <PhotoContextMenu
            menu={contextMenu}
            canCopy={canCopyImage && resolveOriginalState(contextMenu.attachmentId, originalDownloadStatesById).status !== "expired"}
            onCopy={() => void copyAttachmentById(contextMenu.attachmentId)}
            onOpenQuickLook={() => openAttachmentById(contextMenu.attachmentId, contextMenu.triggerEl, undefined, false)}
            onClose={() => setContextMenu(null)}
          />
        )}
      </div>
    );
  }

  // Grid mode: 2-column 6px gap, 12px radius tiles with count pill & Stack toggle.
  if (mode === "grid") {
    return (
      <div ref={rootRef} class={`chat-photo-grid-wrap${isSelf ? " self" : " peer"}`}>
        <div class="chat-photo-grid-header">
          <span class="chat-photo-grid-count">{count} photos</span>
          <button
            type="button"
            class="chat-photo-grid-toggle"
            onClick={() => setMode("stack")}
            aria-label="Switch to photo stack view"
            title="Switch to stack view"
          >
            <IconStack size={13} />
          </button>
        </div>
        <div class="chat-photo-grid" role="group" aria-label={`${count} image attachments`}>
          {attachmentIds.map((attId) => (
            <SinglePhotoCard
              key={attId}
              attachmentId={attId}
              metadata={metadataById[attId]}
              originalState={resolveOriginalState(attId, originalDownloadStatesById)}
              cacheEpoch={cacheEpoch}
              isSelf={isSelf}
              retentionSeconds={retentionSeconds}
              isVoiceCallActive={isVoiceCallActive}
              isDeafened={isDeafened}
              locale={locale}
              thumbnailFrameRegistry={thumbnailFrameRegistry}
              onLoadAttachmentUrl={onLoadAttachmentUrl}
              onLoadLiveVideoUrl={onLoadLiveVideoUrl}
              onReleaseLiveVideoUrl={onReleaseLiveVideoUrl}
              onEnqueueOriginal={onEnqueueOriginal}
              onRetryOriginal={onRetryOriginal}
              onOpen={(payload) =>
                onOpen({ ...payload, groupIds: attachmentIds })
              }
              onContextMenuRequest={(e, targetId, triggerEl, isExpiredCard) => {
                if (onPhotoContextMenu) {
                  onPhotoContextMenu({
                    event: e,
                    messageId,
                    attachmentId: targetId,
                    isExpired: isExpiredCard,
                    canCopyImage: canCopyImage && !isExpiredCard,
                    canOpenQuickLook: !isExpiredCard,
                    layoutToggle: "show_as_stack",
                    triggerEl,
                    onCopyImage: () => void copyAttachmentById(targetId),
                    onOpenQuickLook: () =>
                      openAttachmentById(targetId, triggerEl, attachmentIds, true),
                    onToggleLayout: () => setMode("stack"),
                  });
                  return;
                }
                if (isExpiredCard) return;
                setContextMenu({
                  attachmentId: targetId,
                  x: e.clientX,
                  y: e.clientY,
                  showViewToggle: true,
                  currentMode: "grid",
                  triggerEl,
                });
              }}
              tileClassName="chat-photo-grid-tile"
              showCaptionOverlay
              isVisible={isVisible}
            />
          ))}
        </div>
        {contextMenu && (
          <PhotoContextMenu
            menu={contextMenu}
            canCopy={canCopyImage && resolveOriginalState(contextMenu.attachmentId, originalDownloadStatesById).status !== "expired"}
            onCopy={() => void copyAttachmentById(contextMenu.attachmentId)}
            onOpenQuickLook={() =>
              openAttachmentById(contextMenu.attachmentId, contextMenu.triggerEl, attachmentIds, true)
            }
            onToggleMode={() => setMode("stack")}
            onClose={() => setContextMenu(null)}
          />
        )}
      </div>
    );
  }

  // Stack mode: fanned deck (max 4 visible layers, ±3°–6° alternating tilt).
  const layers = getVisibleStackLayers(
    attachmentIds,
    safeIndex,
    IMESSAGE_PHOTO_STACK_METRICS.maxVisibleLayers,
  );
  // Render back-to-front so depth 0 is stacked last (on top).
  const orderedBackToFront = [...layers].reverse();

  const cycleBy = (delta: number) => {
    stackLivePlayback.stopPlayback(true);
    setActiveIndex((prev) => cycleStackIndex(prev, delta, count, true));
  };

  const openFrontInQuickLook = () => {
    if (!frontId) return;
    const gate = evaluateQuickLookOpenGate(frontOriginalState);
    if (gate.kind === "allowed") {
      const liveEntry = thumbnailFrameRegistry?.resolve(frontId);
      const el = frontCardRef.current;
      const originRect = liveEntry ? liveEntry.rect : resolveLiveElementRect(el);
      onOpen({
        attachmentId: frontId,
        groupIds: attachmentIds,
        originRect,
        fillsBounds: liveEntry ? liveEntry.fillsBounds : true,
        triggerElement: el,
      });
      return;
    }
    if (gate.kind === "retry_required") {
      onRetryOriginal?.(frontId);
      return;
    }
    if (gate.kind === "blocked_not_ready") {
      onEnqueueOriginal?.(frontId);
    }
  };

  const handlePointerDown = (e: PointerEvent) => {
    e.stopPropagation();
    onStackInteractionLockChange?.(true);
    const target = e.target as HTMLElement | null;
    if (target?.closest("button")) return;
    didSwipeRef.current = false;
    dragStartRef.current = { x: e.clientX, y: e.clientY, pointerId: e.pointerId };
    try {
      (e.currentTarget as HTMLElement).setPointerCapture(e.pointerId);
    } catch {
      // Ignore synthetic events without active pointer capture.
    }
  };

  const handlePointerMove = (e: PointerEvent) => {
    const start = dragStartRef.current;
    if (!start || start.pointerId !== e.pointerId) return;
    e.stopPropagation();
    const dx = e.clientX - start.x;
    const dy = e.clientY - start.y;
    if (!isDragging && shouldEngageStackDrag(dx, dy)) {
      setIsDragging(true);
      onStackDragChange?.(true);
    }
    if (isDragging || Math.abs(dx) > 6) {
      setDragOffsetX(Math.max(-110, Math.min(110, dx)));
    }
  };

  const finishDrag = (e: PointerEvent) => {
    e.stopPropagation();
    const start = dragStartRef.current;
    dragStartRef.current = null;
    if (start) {
      const dx = e.clientX - start.x;
      const dy = e.clientY - start.y;
      const commit = shouldCommitStackSwipe(dx, dy);
      if (commit !== 0) {
        didSwipeRef.current = true;
        cycleBy(commit);
      } else if (Math.abs(dx) > 8) {
        didSwipeRef.current = true;
      }
    }
    setIsDragging(false);
    setDragOffsetX(0);
    onStackDragChange?.(false);
    onStackInteractionLockChange?.(
      nextStackInteractionLockAfterDragEnd(isPointerHoveredRef.current),
    );
  };

  const handleWheel = (e: WheelEvent) => {
    const nowMs = typeof performance !== "undefined" ? performance.now() : Date.now();
    const result = reducePhotoStackWheelFlip(wheelStateRef.current, {
      deltaX: e.deltaX,
      deltaY: e.deltaY,
      nowMs,
    });
    wheelStateRef.current = result.state;
    if (result.consumed) {
      e.preventDefault();
      e.stopPropagation();
      onStackInteractionLockChange?.(true);
    }
    if (result.step !== 0) {
      cycleBy(result.step);
    }
  };

  const handleKeyDown = (e: KeyboardEvent) => {
    if (e.isComposing || e.keyCode === 229) return;
    if (e.key === "ArrowRight") {
      e.preventDefault();
      e.stopPropagation();
      cycleBy(1);
      return;
    }
    if (e.key === "ArrowLeft") {
      e.preventDefault();
      e.stopPropagation();
      cycleBy(-1);
      return;
    }
    if (e.key === " " || e.code === "Space" || e.key === "Enter") {
      const target = e.target as HTMLElement | null;
      if (
        (e.key === " " || e.code === "Space") &&
        shouldBlockQuickLookSpaceKey({
          isComposing: e.isComposing,
          keyCode: e.keyCode,
          targetTag: target?.tagName,
          targetIsContentEditable: target?.isContentEditable,
          targetRole: target?.getAttribute("role"),
          hasModifier: e.metaKey || e.ctrlKey || e.altKey,
        })
      ) {
        return;
      }
      e.preventDefault();
      e.stopPropagation();
      openFrontInQuickLook();
    }
  };

  return (
    <div ref={rootRef} class={`chat-photo-stack-wrap${isSelf ? " self" : " peer"}`}>
      <div
        ref={frontCardRef}
        class={`chat-photo-stack${isDragging ? " dragging" : ""}`}
        role="group"
        tabIndex={0}
        data-quicklook-trigger="true"
        data-original-state={frontOriginalState.status}
        aria-label={formatOriginalDownloadAriaLabel(
          `Photo stack, ${count} images, showing ${safeIndex + 1} of ${count}${frontIsLivePhoto ? ", Live Photo" : ""}${frontIsHdr ? ", HDR" : ""}`,
          frontOriginalState,
          locale,
        )}
        onPointerEnter={() => {
          isPointerHoveredRef.current = true;
          onStackInteractionLockChange?.(true);
          if (frontIsLivePhoto) {
            stackLivePlayback.startPlayback();
          }
        }}
        onPointerLeave={() => {
          isPointerHoveredRef.current = false;
          if (!isDragging) onStackInteractionLockChange?.(false);
          if (frontIsLivePhoto) {
            stackLivePlayback.stopPlayback(true);
          }
        }}
        onPointerDown={handlePointerDown}
        onPointerMove={handlePointerMove}
        onPointerUp={finishDrag}
        onPointerCancel={finishDrag}
        onWheel={handleWheel}
        onContextMenu={(e) => {
          if (!frontId) return;
          if (onPhotoContextMenu) {
            e.preventDefault();
            e.stopPropagation();
            onPhotoContextMenu({
              event: e,
              messageId,
              attachmentId: frontId,
              isExpired: frontIsExpired,
              canCopyImage: canCopyImage && !frontIsExpired,
              canOpenQuickLook: !frontIsExpired,
              layoutToggle: "show_as_grid",
              triggerEl: frontCardRef.current,
              onCopyImage: () => void copyAttachmentById(frontId),
              onOpenQuickLook: () =>
                openAttachmentById(frontId, frontCardRef.current, attachmentIds, true),
              onToggleLayout: () => {
                stackLivePlayback.stopPlayback(true);
                setMode("grid");
              },
            });
            return;
          }
          if (frontIsExpired) return;
          e.preventDefault();
          e.stopPropagation();
          setContextMenu({
            attachmentId: frontId,
            x: e.clientX,
            y: e.clientY,
            showViewToggle: true,
            currentMode: "stack",
            triggerEl: frontCardRef.current,
          });
        }}
        onKeyDown={handleKeyDown}
        onClick={(e) => {
          const target = e.target as HTMLElement | null;
          if (target?.closest("button")) return;
          if (didSwipeRef.current) {
            didSwipeRef.current = false;
            return;
          }
          openFrontInQuickLook();
        }}
      >
        {orderedBackToFront.map((layer) => {
          const t = getPhotoStackLayerTransform(layer.depth, reducedMotion);
          const dragX = layer.isFront ? dragOffsetX : 0;
          const dragRotate = layer.isFront && !reducedMotion ? dragOffsetX * 0.04 : 0;
          const style = {
            transform: `translate3d(${t.translateX + dragX}px, ${t.translateY}px, 0) rotate(${t.rotateDeg + dragRotate}deg) scale(${t.scale})`,
            zIndex: IMESSAGE_PHOTO_STACK_METRICS.maxVisibleLayers - layer.depth,
          };

          return (
            <div
              key={layer.id}
              class={`chat-stack-card${layer.isFront ? " front" : " back"}`}
              style={style}
              aria-hidden={!layer.isFront}
            >
              <StackLayerImage
                attachmentId={layer.id}
                metadata={metadataById[layer.id]}
                originalState={resolveOriginalState(layer.id, originalDownloadStatesById)}
                cacheEpoch={cacheEpoch}
                retentionSeconds={retentionSeconds}
                locale={locale}
                onLoadAttachmentUrl={onLoadAttachmentUrl}
                liveVideoRef={layer.isFront && frontIsLivePhoto ? stackLivePlayback.videoRef : undefined}
                liveVideoUrl={layer.isFront && frontIsLivePhoto ? stackLivePlayback.videoUrl : null}
                liveVideoPlaying={layer.isFront && frontIsLivePhoto && stackLivePlayback.isPlaying}
                liveVideoMuted={layer.isFront && stackLivePlayback.muted}
                onLiveVideoError={layer.isFront ? stackLivePlayback.handleVideoError : undefined}
                onLiveVideoEnded={layer.isFront ? stackLivePlayback.handleVideoEnded : undefined}
                isVisible={isVisible}
              />
            </div>
          );
        })}

        <div class="chat-stack-overlay" aria-hidden="false">
          <div class="chat-stack-overlay-group">
            <span class="chat-stack-counter" aria-live="polite">
              {safeIndex + 1} / {count}
            </span>
            {frontIsLivePhoto && (
              <LiveBadgePill playing={stackLivePlayback.isPlaying} compact inline />
            )}
          </div>

          <div class="chat-stack-overlay-group">
            {frontIsHdr && <HdrBadgePill compact inline />}
            <button
              type="button"
              class="chat-stack-grid-btn"
              onClick={(e) => {
                e.stopPropagation();
                stackLivePlayback.stopPlayback(true);
                setMode("grid");
              }}
              aria-label="Switch to grid view"
              title="Switch to grid view"
            >
              <IconGrid size={13} />
            </button>
          </div>
        </div>

        {frontIsLivePhoto && stackLivePlayback.isPlaying && (
          <LiveAudioToggleButton
            muted={stackLivePlayback.muted}
            compact
            locale={locale}
            onToggle={stackLivePlayback.toggleAudio}
          />
        )}

        <OriginalDownloadBadge
          state={frontOriginalState}
          onRetry={() => {
            if (frontId) onRetryOriginal?.(frontId);
          }}
        />

        <button
          type="button"
          class="chat-stack-chevron prev"
          onClick={(e) => {
            e.stopPropagation();
            cycleBy(-1);
          }}
          aria-label="Previous photo in stack"
          title="Previous photo"
        >
          <IconChevronLeft size={16} />
        </button>

        <button
          type="button"
          class="chat-stack-chevron next"
          onClick={(e) => {
            e.stopPropagation();
            cycleBy(1);
          }}
          aria-label="Next photo in stack"
          title="Next photo"
        >
          <IconChevronRight size={16} />
        </button>
      </div>

      {contextMenu && (
        <PhotoContextMenu
          menu={contextMenu}
          canCopy={canCopyImage && resolveOriginalState(contextMenu.attachmentId, originalDownloadStatesById).status !== "expired"}
          onCopy={() => void copyAttachmentById(contextMenu.attachmentId)}
          onOpenQuickLook={() =>
            openAttachmentById(contextMenu.attachmentId, contextMenu.triggerEl, attachmentIds, true)
          }
          onToggleMode={() => {
            stackLivePlayback.stopPlayback(true);
            setMode("grid");
          }}
          onClose={() => setContextMenu(null)}
        />
      )}
    </div>
  );
}

/**
 * Memoized photo stack container so unrelated ChatPane updates (typing,
 * scroll-lock badge, unread counts, other messages' attachments) skip
 * re-rendering unchanged stacks.
 */
export class PhotoStackView extends Component<PhotoStackViewProps> {
  shouldComponentUpdate(nextProps: Readonly<PhotoStackViewProps>): boolean {
    return !arePhotoStackPropsEqual(this.props, nextProps);
  }

  render() {
    return <PhotoStackViewInner {...this.props} />;
  }
}
