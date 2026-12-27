import { useCallback, useEffect, useLayoutEffect, useRef, useState } from "preact/hooks";
import {
  GALLERY_MIN_ZOOM,
  GALLERY_ZOOM_STEP,
  clampGalleryZoom,
  formatAttachmentBytes,
  formatAttachmentDimensions,
  getExpiredMediaCopy,
  isHdrAttachment,
  isLivePhotoAttachment,
  resolveLivePhotoAudioPolicy,
  stepGalleryIndex,
} from "../attachments.ts";
import type { Attachment, AttachmentVariant, OriginalDownloadState } from "../attachments.ts";
import {
  clampStackIndex,
  computeQuickLookContentSize,
  computeQuickLookFrameSize,
  computeQuickLookMorphOrigin,
  shouldHandleGalleryKey,
} from "./imessage.ts";
import type { QuickLookMorphOrigin, RectLike, ThumbnailFrameResult } from "./imessage.ts";
import {
  IconAlert,
  IconChevronLeft,
  IconChevronRight,
  IconClose,
  IconCopy,
  IconDownload,
  IconLivePhoto,
  IconLivePhotoPlay,
  IconRefresh,
  IconSpeaker,
  IconSpeakerOff,
  IconZoomIn,
  IconZoomOut,
} from "./Icons.tsx";
import { ExpiredMediaPlaceholder } from "./PhotoStackView.tsx";

/** Matches the `.image-gallery-media-frame` transform transition in theme.css. */
const QUICK_LOOK_MORPH_MS = 220;

export interface ImageGalleryModalProps {
  attachmentIds: string[];
  initialIndex: number;
  metadataById: Record<string, Attachment>;
  originalDownloadStatesById?: Readonly<Record<string, OriginalDownloadState>>;
  retentionSeconds?: number | null;
  isVoiceCallActive?: boolean;
  isDeafened?: boolean;
  locale?: string;
  originRect?: RectLike | null;
  originFillsBounds?: boolean;
  resolveOriginFrame?: (attachmentId: string) => ThumbnailFrameResult | null;
  onRequestRestoreFocus?: () => void;
  getCachedAttachmentUrl?: (attachmentId: string, variant: AttachmentVariant) => string | null;
  getPrefetchedDimensions?: (attachmentId: string) => { width: number; height: number } | null;
  onLoadAttachmentUrl: (
    attachmentId: string,
    variant: AttachmentVariant,
    options?: { forceRevalidate?: boolean },
  ) => Promise<string | null>;
  onLoadLiveVideoUrl?: (attachmentId: string) => Promise<string | null>;
  onReleaseLiveVideoUrl?: (attachmentId: string) => void;
  onDownloadAttachment?: (
    attachmentId: string,
  ) => Promise<{ blob: Blob; filename: string; mimeType: string } | null>;
  onNotify?: (tone: "info" | "success" | "error", title: string, detail?: string) => void;
  onClose: () => void;
}

export function ImageGalleryModal({
  attachmentIds,
  initialIndex,
  metadataById,
  originalDownloadStatesById,
  retentionSeconds,
  isVoiceCallActive = false,
  isDeafened = false,
  locale,
  originRect,
  originFillsBounds = false,
  resolveOriginFrame,
  onRequestRestoreFocus,
  getCachedAttachmentUrl,
  getPrefetchedDimensions,
  onLoadAttachmentUrl,
  onLoadLiveVideoUrl,
  onReleaseLiveVideoUrl,
  onDownloadAttachment,
  onNotify,
  onClose,
}: ImageGalleryModalProps) {
  const [currentIndex, setCurrentIndex] = useState(() =>
    clampStackIndex(initialIndex, attachmentIds.length),
  );
  const [imageUrl, setImageUrl] = useState<string | null>(() => {
    const firstId = attachmentIds[clampStackIndex(initialIndex, attachmentIds.length)] ?? null;
    if (!firstId || !getCachedAttachmentUrl) return null;
    return (
      getCachedAttachmentUrl(firstId, "original") ??
      getCachedAttachmentUrl(firstId, "thumb")
    );
  });
  const [viewportSize, setViewportSize] = useState<{ width: number; height: number }>(() => ({
    width: typeof window !== "undefined" ? window.innerWidth : 1280,
    height: typeof window !== "undefined" ? window.innerHeight : 800,
  }));
  const [loading, setLoading] = useState(false);
  const [failed, setFailed] = useState(false);
  const [retrySeq, setRetrySeq] = useState(0);
  const [zoom, setZoom] = useState(GALLERY_MIN_ZOOM);
  const [offset, setOffset] = useState({ x: 0, y: 0 });
  const [dragging, setDragging] = useState(false);
  const [morphPhase, setMorphPhase] = useState<"opening" | "open" | "closing">("opening");
  const [closingOrigin, setClosingOrigin] = useState<{
    resolved: boolean;
    frame: ThumbnailFrameResult | null;
  }>({ resolved: false, frame: null });
  const [copySupported] = useState(
    () =>
      typeof navigator !== "undefined" &&
      typeof navigator.clipboard?.write === "function" &&
      typeof ClipboardItem !== "undefined",
  );
  const [busyAction, setBusyAction] = useState<"copy" | "download" | null>(null);
  const [liveVideoUrl, setLiveVideoUrl] = useState<string | null>(null);
  const [livePlaying, setLivePlaying] = useState(false);
  const [liveFailed, setLiveFailed] = useState(false);
  const [hasExplicitUserUnmute, setHasExplicitUserUnmute] = useState(false);
  const [hasExplicitUserMute, setHasExplicitUserMute] = useState(false);

  const dragStartRef = useRef<{ x: number; y: number; originX: number; originY: number } | null>(
    null,
  );
  const liveVideoRef = useRef<HTMLVideoElement | null>(null);
  const livePlayTokenRef = useRef(0);
  const currentIdRef = useRef<string | null>(null);
  const leasedLiveIdRef = useRef<string | null>(null);
  const releaseLiveVideoRef = useRef(onReleaseLiveVideoUrl);
  releaseLiveVideoRef.current = onReleaseLiveVideoUrl;
  const tempObjectUrlsRef = useRef<Map<string, ReturnType<typeof setTimeout>>>(new Map());
  const closeTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);
  const closingRef = useRef(false);
  const backdropRef = useRef<HTMLDivElement | null>(null);
  const viewportRef = useRef<HTMLDivElement | null>(null);
  const [morphOrigin, setMorphOrigin] = useState<QuickLookMorphOrigin | null>(null);
  const [loadedSize, setLoadedSize] = useState<{
    id: string;
    width: number;
    height: number;
  } | null>(null);

  const safeIndex = clampStackIndex(currentIndex, attachmentIds.length);
  const currentId = attachmentIds[safeIndex] ?? null;
  currentIdRef.current = currentId;
  const currentMeta = currentId ? metadataById[currentId] : undefined;
  const currentOriginalState = currentId ? originalDownloadStatesById?.[currentId] : undefined;
  const isExpired = currentOriginalState?.status === "expired";
  const isHdr = !isExpired && isHdrAttachment(currentMeta);
  const isLivePhoto = !isExpired && isLivePhotoAttachment(currentMeta);
  const copy = getExpiredMediaCopy(locale);
  const audioPolicy = resolveLivePhotoAudioPolicy({
    isVoiceCallActive,
    isDeafened,
    isHoverTriggered: false,
    hasExplicitUserUnmute,
    hasExplicitUserMute,
  });

  const prefersReducedMotion =
    typeof window !== "undefined" &&
    typeof window.matchMedia === "function" &&
    window.matchMedia("(prefers-reduced-motion: reduce)").matches;

  const prefetchedDims = currentId && getPrefetchedDimensions ? getPrefetchedDimensions(currentId) : null;
  const loadedDims = loadedSize?.id === currentId ? loadedSize : null;
  const knownWidth = prefetchedDims?.width || currentMeta?.width || loadedDims?.width || 0;
  const knownHeight = prefetchedDims?.height || currentMeta?.height || loadedDims?.height || 0;
  const quickLookFrame = computeQuickLookFrameSize(
    knownWidth,
    knownHeight,
    viewportSize.width,
    viewportSize.height,
  );

  const liveOpenFrame =
    currentId && resolveOriginFrame ? resolveOriginFrame(currentId) : null;
  const activeOriginFrame: ThumbnailFrameResult | null = closingOrigin.resolved
    ? closingOrigin.frame
    : (liveOpenFrame ??
        (originRect ? { rect: originRect, fillsBounds: originFillsBounds } : null));
  const activeFillsBounds = activeOriginFrame?.fillsBounds ?? false;

  // The frame rests centered in the viewport element, so its final rect is known
  // without waiting for the image to decode.
  const resolveMorph = (frame: ThumbnailFrameResult | null): QuickLookMorphOrigin | null => {
    const host = viewportRef.current?.getBoundingClientRect();
    if (prefersReducedMotion || !frame || !host) return null;
    const content = computeQuickLookContentSize(knownWidth, knownHeight, quickLookFrame);
    return computeQuickLookMorphOrigin(frame.rect, viewportSize, {
      fillsBounds: frame.fillsBounds,
      targetFrame: quickLookFrame,
      target: {
        left: host.left + (host.width - content.width) / 2,
        top: host.top + (host.height - content.height) / 2,
        width: content.width,
        height: content.height,
      },
    });
  };
  const resolveMorphRef = useRef(resolveMorph);
  resolveMorphRef.current = resolveMorph;

  useLayoutEffect(() => {
    const openFrame =
      (currentIdRef.current && resolveOriginFrame
        ? resolveOriginFrame(currentIdRef.current)
        : null) ?? (originRect ? { rect: originRect, fillsBounds: originFillsBounds } : null);
    setMorphOrigin(resolveMorphRef.current(openFrame));
    // Only the opening rect matters here; closing reads the live rect.
  }, []);

  useEffect(() => {
    if (typeof window === "undefined") return;
    const onResize = () => {
      setViewportSize({ width: window.innerWidth, height: window.innerHeight });
    };
    window.addEventListener("resize", onResize);
    return () => window.removeEventListener("resize", onResize);
  }, []);

  const stopLivePlayback = useCallback((targetId?: string | null) => {
    livePlayTokenRef.current += 1;
    const video = liveVideoRef.current;
    if (video) {
      try {
        video.pause();
        video.removeAttribute("src");
        video.load();
      } catch {
        // Ignore media teardown errors in headless or restricted runtimes.
      }
    }
    setLivePlaying(false);
    setLiveVideoUrl(null);
    setHasExplicitUserUnmute(false);
    setHasExplicitUserMute(false);
    const leasedId = leasedLiveIdRef.current;
    if (leasedId && (!targetId || leasedId === targetId)) {
      leasedLiveIdRef.current = null;
      releaseLiveVideoRef.current?.(leasedId);
    }
  }, []);

  const startLivePlayback = useCallback(() => {
    if (!currentId || !isLivePhoto || isExpired || !onLoadLiveVideoUrl) return;
    setLiveFailed(false);
    const token = ++livePlayTokenRef.current;
    const requestedId = currentId;
    void onLoadLiveVideoUrl(requestedId)
      .then((nextUrl) => {
        if (!nextUrl) {
          if (livePlayTokenRef.current === token && currentIdRef.current === requestedId) {
            setLiveFailed(true);
          }
          return;
        }
        if (livePlayTokenRef.current !== token || currentIdRef.current !== requestedId) {
          releaseLiveVideoRef.current?.(requestedId);
          return;
        }
        if (leasedLiveIdRef.current === requestedId) {
          releaseLiveVideoRef.current?.(requestedId);
        } else {
          if (leasedLiveIdRef.current) {
            releaseLiveVideoRef.current?.(leasedLiveIdRef.current);
          }
          leasedLiveIdRef.current = requestedId;
        }
        setLiveVideoUrl(nextUrl);
        setLivePlaying(true);
      })
      .catch(() => {
        if (livePlayTokenRef.current !== token || currentIdRef.current !== requestedId) return;
        setLiveFailed(true);
      });
  }, [currentId, isExpired, isLivePhoto, onLoadLiveVideoUrl]);

  const toggleLiveAudio = useCallback(() => {
    if (audioPolicy.effectiveMuted) {
      setHasExplicitUserUnmute(true);
      setHasExplicitUserMute(false);
    } else {
      setHasExplicitUserUnmute(false);
      setHasExplicitUserMute(true);
    }
  }, [audioPolicy.effectiveMuted]);

  const revokeAllTempUrls = useCallback(() => {
    for (const [url, timer] of tempObjectUrlsRef.current.entries()) {
      clearTimeout(timer);
      try {
        URL.revokeObjectURL(url);
      } catch {
        // Ignore revoke errors during close/teardown.
      }
    }
    tempObjectUrlsRef.current.clear();
  }, []);

  const requestClose = useCallback(() => {
    if (closingRef.current) return;
    closingRef.current = true;
    stopLivePlayback();
    revokeAllTempUrls();
    if (prefersReducedMotion) {
      onClose();
      return;
    }
    const closeTargetId = currentIdRef.current;
    const liveCloseFrame =
      closeTargetId && resolveOriginFrame
        ? resolveOriginFrame(closeTargetId)
        : originRect
          ? { rect: originRect, fillsBounds: originFillsBounds }
          : null;
    setClosingOrigin({ resolved: true, frame: liveCloseFrame });
    setMorphOrigin(resolveMorphRef.current(liveCloseFrame));
    setMorphPhase("closing");
    closeTimerRef.current = setTimeout(() => {
      closeTimerRef.current = null;
      onClose();
    }, QUICK_LOOK_MORPH_MS);
  }, [onClose, originFillsBounds, originRect, prefersReducedMotion, resolveOriginFrame, revokeAllTempUrls, stopLivePlayback]);

  // Clamp index smoothly if attachmentIds shrinks while open.
  useEffect(() => {
    if (currentIndex !== safeIndex) {
      setCurrentIndex(safeIndex);
    }
  }, [currentIndex, safeIndex]);

  // Opening scale-morph frame & unmount cleanup / focus restoration.
  useEffect(() => {
    const raf =
      typeof requestAnimationFrame === "function"
        ? requestAnimationFrame(() => setMorphPhase("open"))
        : undefined;
    if (raf === undefined) {
      setMorphPhase("open");
    }
    backdropRef.current?.focus({ preventScroll: true });
    return () => {
      if (raf !== undefined && typeof cancelAnimationFrame === "function") {
        cancelAnimationFrame(raf);
      }
      if (closeTimerRef.current) {
        clearTimeout(closeTimerRef.current);
        closeTimerRef.current = null;
      }
      stopLivePlayback();
      revokeAllTempUrls();
      onRequestRestoreFocus?.();
    };
  }, [onRequestRestoreFocus, revokeAllTempUrls, stopLivePlayback]);

  // Reset and stop Live Photo playback when switching images or expiring.
  useEffect(() => {
    setLiveFailed(false);
    return () => {
      stopLivePlayback(currentId);
    };
  }, [currentId, stopLivePlayback]);

  useEffect(() => {
    if (isExpired) {
      stopLivePlayback(currentId);
    }
  }, [currentId, isExpired, stopLivePlayback]);

  useEffect(() => {
    const video = liveVideoRef.current;
    if (!video) return;
    video.muted = audioPolicy.effectiveMuted;
  }, [audioPolicy.effectiveMuted, liveVideoUrl]);

  useEffect(() => {
    const video = liveVideoRef.current;
    if (!video || !livePlaying || !liveVideoUrl) return;
    video.muted = audioPolicy.effectiveMuted;
    const playPromise = video.play();
    if (playPromise && typeof playPromise.catch === "function") {
      playPromise.catch(() => {
        if (livePlaying) {
          setLivePlaying(false);
          setLiveFailed(true);
        }
      });
    }
  }, [audioPolicy.effectiveMuted, livePlaying, liveVideoUrl]);

  const resetTransform = () => {
    setZoom(GALLERY_MIN_ZOOM);
    setOffset({ x: 0, y: 0 });
    setDragging(false);
    dragStartRef.current = null;
  };

  const stepTo = (delta: number) => {
    setCurrentIndex((prev) => {
      const next = stepGalleryIndex(prev, delta, attachmentIds.length);
      if (next !== prev) {
        stopLivePlayback(attachmentIds[prev] ?? null);
        resetTransform();
      }
      return next;
    });
  };

  const adjustZoom = (nextScale: number) => {
    const clamped = clampGalleryZoom(nextScale);
    setZoom(clamped);
    if (clamped <= 1.01) {
      setOffset({ x: 0, y: 0 });
    }
  };

  useEffect(() => {
    if (!currentId) return;
    if (isExpired) {
      setLoading(false);
      setFailed(false);
      setImageUrl(null);
      return;
    }
    // Consume prefetched "original" URL synchronously to avoid two-stage flash.
    const cachedUrl =
      retrySeq === 0 && getCachedAttachmentUrl
        ? getCachedAttachmentUrl(currentId, "original")
        : null;
    if (cachedUrl) {
      setImageUrl(cachedUrl);
      setLoading(false);
      setFailed(false);
      return;
    }

    // Retain cached thumbnail during original decode/morph so zoom has zero blank flash.
    const thumbFallback = getCachedAttachmentUrl
      ? getCachedAttachmentUrl(currentId, "thumb")
      : null;

    let active = true;
    setLoading(true);
    setFailed(false);
    setImageUrl(thumbFallback);
    void onLoadAttachmentUrl(currentId, "original", retrySeq > 0 ? { forceRevalidate: true } : undefined)
      .then((url) => {
        if (!active) return;
        if (url) {
          setImageUrl(url);
          setFailed(false);
        } else if (!thumbFallback) {
          setFailed(true);
        }
      })
      .catch(() => {
        if (!active) return;
        if (!thumbFallback) {
          setFailed(true);
        }
      })
      .finally(() => {
        if (active) setLoading(false);
      });
    return () => {
      active = false;
    };
  }, [currentId, isExpired, retrySeq, getCachedAttachmentUrl, onLoadAttachmentUrl]);

  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      const action = shouldHandleGalleryKey({
        key: e.key,
        code: e.code,
        isComposing: e.isComposing,
        keyCode: e.keyCode,
        repeat: e.repeat,
        metaKey: e.metaKey,
        ctrlKey: e.ctrlKey,
        altKey: e.altKey,
      });
      if (action === "none") return;
      e.preventDefault();
      e.stopPropagation();
      switch (action) {
        case "close":
          requestClose();
          break;
        case "prev":
          stepTo(-1);
          break;
        case "next":
          stepTo(1);
          break;
        case "zoom_in":
          setZoom((z) => clampGalleryZoom(z + GALLERY_ZOOM_STEP));
          break;
        case "zoom_out":
          setZoom((z) => {
            const next = clampGalleryZoom(z - GALLERY_ZOOM_STEP);
            if (next <= 1.01) setOffset({ x: 0, y: 0 });
            return next;
          });
          break;
        case "zoom_reset":
          resetTransform();
          break;
      }
    };
    window.addEventListener("keydown", onKeyDown, true);
    return () => window.removeEventListener("keydown", onKeyDown, true);
  }, [attachmentIds.length, requestClose]);

  const handleDownload = async () => {
    if (!currentId || !onDownloadAttachment || busyAction) return;
    setBusyAction("download");
    try {
      const file = await onDownloadAttachment(currentId);
      if (!file) {
        onNotify?.("error", "Download failed", "Unable to fetch original image.");
        return;
      }
      const objectUrl = URL.createObjectURL(file.blob);
      try {
        const anchor = document.createElement("a");
        anchor.href = objectUrl;
        anchor.download = file.filename;
        anchor.style.display = "none";
        document.body.appendChild(anchor);
        anchor.click();
        anchor.remove();
      } finally {
        const timer = setTimeout(() => {
          tempObjectUrlsRef.current.delete(objectUrl);
          try {
            URL.revokeObjectURL(objectUrl);
          } catch {
            // Ignore revoke error.
          }
        }, 1000);
        tempObjectUrlsRef.current.set(objectUrl, timer);
      }
    } catch {
      onNotify?.("error", "Download failed", "Unable to save image.");
    } finally {
      setBusyAction(null);
    }
  };

  const handleCopy = async () => {
    if (!currentId || !onDownloadAttachment || !copySupported || busyAction) return;
    setBusyAction("copy");
    try {
      const file = await onDownloadAttachment(currentId);
      if (!file) {
        onNotify?.("error", "Copy failed", "Unable to fetch image.");
        return;
      }
      await navigator.clipboard.write([new ClipboardItem({ [file.mimeType]: file.blob })]);
      onNotify?.("success", "Image copied");
    } catch {
      onNotify?.("error", "Copy unavailable", "Browser blocked copying this image format.");
    } finally {
      setBusyAction(null);
    }
  };

  const handleWheel = (e: WheelEvent) => {
    e.preventDefault();
    const delta = e.deltaY < 0 ? GALLERY_ZOOM_STEP : -GALLERY_ZOOM_STEP;
    adjustZoom(zoom + delta);
  };

  const handleDoubleClick = () => {
    if (zoom > 1.05) {
      resetTransform();
    } else {
      adjustZoom(2.0);
    }
  };

  const handlePointerDown = (e: PointerEvent) => {
    if (zoom <= 1.05) return;
    e.preventDefault();
    (e.currentTarget as HTMLElement).setPointerCapture(e.pointerId);
    setDragging(true);
    dragStartRef.current = {
      x: e.clientX,
      y: e.clientY,
      originX: offset.x,
      originY: offset.y,
    };
  };

  const handlePointerMove = (e: PointerEvent) => {
    if (!dragging || !dragStartRef.current) return;
    const dx = e.clientX - dragStartRef.current.x;
    const dy = e.clientY - dragStartRef.current.y;
    setOffset({
      x: dragStartRef.current.originX + dx,
      y: dragStartRef.current.originY + dy,
    });
  };

  const handlePointerUp = () => {
    setDragging(false);
    dragStartRef.current = null;
  };

  const dimensionsLabel =
    knownWidth > 0 && knownHeight > 0
      ? formatAttachmentDimensions(knownWidth, knownHeight)
      : "";
  const sizeLabel = currentMeta ? formatAttachmentBytes(currentMeta.size_bytes) : "";

  const isMorphedOut = morphPhase === "opening" || morphPhase === "closing";
  const imageTransform = isMorphedOut && morphOrigin && zoom <= 1.05
    ? `translate3d(${morphOrigin.translateX}px, ${morphOrigin.translateY}px, 0) scale(${morphOrigin.scale})`
    : `translate3d(${offset.x}px, ${offset.y}px, 0) scale(${zoom})`;

  return (
    <div
      ref={backdropRef}
      tabIndex={-1}
      data-quicklook-modal="true"
      class={`image-gallery-backdrop phase-${morphPhase}${morphOrigin ? "" : " no-origin"}`}
      role="dialog"
      aria-modal="true"
      aria-label="Quick Look image preview"
      onClick={(e) => {
        if (e.target === e.currentTarget) requestClose();
      }}
    >
      <header class="image-gallery-topbar">
        <div class="image-gallery-meta-badges">
          <span
            class="image-gallery-counter"
            aria-live="polite"
            data-glass-surface="static-chrome"
            data-glass-role="floating-gallery-badge"
          >
            {attachmentIds.length > 0 ? `${safeIndex + 1} / ${attachmentIds.length}` : "Gallery"}
          </span>
          {isLivePhoto && (
            <span class={`chat-media-badge-live inline${livePlaying ? " playing" : ""}`} aria-hidden="true">
              {livePlaying ? <IconLivePhotoPlay size={11} /> : <IconLivePhoto size={11} />}
              <span>LIVE</span>
            </span>
          )}
          {isHdr && (
            <span class="chat-media-badge-hdr inline" aria-hidden="true">
              HDR
            </span>
          )}
        </div>

        <div class="image-gallery-actions">
          {isLivePhoto && onLoadLiveVideoUrl && !liveFailed && (
            <>
              <button
                type="button"
                class="image-gallery-circle-btn"
                onClick={() => {
                  if (livePlaying) {
                    stopLivePlayback(currentId);
                  } else {
                    startLivePlayback();
                  }
                }}
                aria-label={livePlaying ? "Pause Live Photo" : copy.replayLivePhotoLabel}
                title={livePlaying ? "Pause Live Photo" : copy.replayLivePhotoLabel}
              >
                {livePlaying ? <IconLivePhotoPlay size={15} /> : <IconLivePhoto size={15} />}
              </button>
              <button
                type="button"
                class="image-gallery-circle-btn"
                onClick={toggleLiveAudio}
                aria-label={audioPolicy.effectiveMuted ? copy.unmuteLivePhotoLabel : copy.muteLivePhotoLabel}
                aria-pressed={!audioPolicy.effectiveMuted}
                title={audioPolicy.effectiveMuted ? copy.unmuteLivePhotoLabel : copy.muteLivePhotoLabel}
              >
                {audioPolicy.effectiveMuted ? <IconSpeakerOff size={15} /> : <IconSpeaker size={15} />}
              </button>
            </>
          )}

          <div
            class="image-gallery-action-group"
            role="group"
            aria-label="Zoom controls"
            data-glass-surface="static-chrome"
            data-glass-role="floating-gallery-badge"
          >
            <button
              type="button"
              class="image-gallery-icon-btn"
              onClick={() => adjustZoom(zoom - GALLERY_ZOOM_STEP)}
              disabled={zoom <= GALLERY_MIN_ZOOM}
              aria-label="Zoom out"
              title="Zoom out (-)"
            >
              <IconZoomOut />
            </button>
            <button
              type="button"
              class="image-gallery-zoom-readout"
              onClick={resetTransform}
              title="Reset zoom (0)"
              aria-label={`Zoom ${Math.round(zoom * 100)}% — click to reset`}
            >
              {Math.round(zoom * 100)}%
            </button>
            <button
              type="button"
              class="image-gallery-icon-btn"
              onClick={() => adjustZoom(zoom + GALLERY_ZOOM_STEP)}
              disabled={zoom >= 4.0}
              aria-label="Zoom in"
              title="Zoom in (+)"
            >
              <IconZoomIn />
            </button>
          </div>

          {onDownloadAttachment && copySupported && (
            <button
              type="button"
              class="image-gallery-circle-btn"
              onClick={() => void handleCopy()}
              disabled={busyAction !== null || !imageUrl || isExpired}
              aria-label="Copy image"
              title="Copy image"
            >
              <IconCopy />
            </button>
          )}

          {onDownloadAttachment && (
            <button
              type="button"
              class="image-gallery-circle-btn"
              onClick={() => void handleDownload()}
              disabled={busyAction !== null || !imageUrl || isExpired}
              aria-label="Download image"
              title="Download original image"
            >
              <IconDownload />
            </button>
          )}

          <button
            type="button"
            class="image-gallery-circle-btn close"
            onClick={requestClose}
            aria-label="Close Quick Look"
            title="Close (Space / Esc)"
          >
            <IconClose size={16} />
          </button>
        </div>
      </header>

      <div
        class="image-gallery-stage"
        onWheel={handleWheel}
        onClick={(e) => {
          if (e.target === e.currentTarget) requestClose();
        }}
      >
        {attachmentIds.length > 1 && (
          <button
            type="button"
            class="image-gallery-nav prev"
            onClick={() => stepTo(-1)}
            disabled={safeIndex === 0}
            aria-label="Previous image"
            title="Previous (←)"
          >
            <IconChevronLeft size={20} />
          </button>
        )}

        <div class="image-gallery-viewport" ref={viewportRef}>
          {isExpired && (
            <div class="image-gallery-expired">
              <ExpiredMediaPlaceholder
                retentionSeconds={retentionSeconds}
                locale={locale}
              />
            </div>
          )}

          {!isExpired && loading && !imageUrl && (
            <div class="image-gallery-status" aria-label="Loading full-resolution image">
              <span class="chat-spinner light" aria-hidden="true" />
              <span>Loading full image…</span>
            </div>
          )}

          {!isExpired && !loading && failed && (
            <div class="image-gallery-status">
              <IconAlert size={28} />
              <span>Unable to load full-resolution image</span>
              <button
                type="button"
                class="btn-primary"
                onClick={() => setRetrySeq((s) => s + 1)}
              >
                <IconRefresh size={14} /> Retry
              </button>
            </div>
          )}

          {!isExpired && imageUrl && (
            <div
              class={`image-gallery-media-frame${zoom > 1.05 ? " zoomed" : ""}${dragging ? " dragging" : ""}`}
              style={{
                width: `${quickLookFrame.width}px`,
                height: `${quickLookFrame.height}px`,
                transform: imageTransform,
              }}
              onDblClick={handleDoubleClick}
              onPointerDown={handlePointerDown}
              onPointerMove={handlePointerMove}
              onPointerUp={handlePointerUp}
              onPointerCancel={handlePointerUp}
            >
              <img
                src={imageUrl}
                alt={dimensionsLabel ? `Image attachment (${dimensionsLabel})` : "Image attachment"}
                width={knownWidth > 0 ? knownWidth : undefined}
                height={knownHeight > 0 ? knownHeight : undefined}
                data-morph-fit={activeFillsBounds ? "cover" : "contain"}
                class={`image-gallery-img${isHdr ? " chat-hdr-media" : ""}${isMorphedOut && activeFillsBounds ? " morph-cover" : ""}${zoom > 1.05 ? " zoomed" : ""}${dragging ? " dragging" : ""}`}
                draggable={false}
                onLoad={(e) => {
                  const img = e.currentTarget as HTMLImageElement;
                  if (currentId && img.naturalWidth > 0) {
                    setLoadedSize({
                      id: currentId,
                      width: img.naturalWidth,
                      height: img.naturalHeight,
                    });
                  }
                }}
              />
              {isLivePhoto && (
                <video
                  ref={liveVideoRef}
                  src={liveVideoUrl ?? undefined}
                  class={`image-gallery-live-video${livePlaying && liveVideoUrl && !liveFailed ? " playing" : ""}`}
                  playsInline
                  muted={audioPolicy.effectiveMuted}
                  preload="none"
                  aria-hidden="true"
                  onError={() => {
                    setLiveFailed(true);
                    stopLivePlayback(currentId);
                  }}
                  onEnded={() => stopLivePlayback(currentId)}
                />
              )}
            </div>
          )}
        </div>

        {attachmentIds.length > 1 && (
          <button
            type="button"
            class="image-gallery-nav next"
            onClick={() => stepTo(1)}
            disabled={safeIndex >= attachmentIds.length - 1}
            aria-label="Next image"
            title="Next (→)"
          >
            <IconChevronRight size={20} />
          </button>
        )}
      </div>

      <footer class="image-gallery-footer">
        <div class="image-gallery-meta">
          {dimensionsLabel && <span>{dimensionsLabel}</span>}
          {dimensionsLabel && sizeLabel && <span class="sep">·</span>}
          {sizeLabel && <span>{sizeLabel}</span>}
        </div>
        <span class="image-gallery-hint">Double-click to zoom · Space / Esc to close</span>
      </footer>
    </div>
  );
}
