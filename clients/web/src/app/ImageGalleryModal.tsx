import { useCallback, useEffect, useRef, useState } from "preact/hooks";
import {
  GALLERY_MIN_ZOOM,
  GALLERY_ZOOM_STEP,
  clampGalleryZoom,
  formatAttachmentBytes,
  formatAttachmentDimensions,
  stepGalleryIndex,
} from "../attachments.ts";
import type { Attachment, AttachmentVariant } from "../attachments.ts";
import {
  clampStackIndex,
  computeQuickLookMorphOrigin,
  shouldHandleGalleryKey,
} from "./imessage.ts";
import type { RectLike } from "./imessage.ts";
import {
  IconAlert,
  IconChevronLeft,
  IconChevronRight,
  IconClose,
  IconCopy,
  IconDownload,
  IconRefresh,
  IconZoomIn,
  IconZoomOut,
} from "./Icons.tsx";

export interface ImageGalleryModalProps {
  attachmentIds: string[];
  initialIndex: number;
  metadataById: Record<string, Attachment>;
  originRect?: RectLike | null;
  onRequestRestoreFocus?: () => void;
  getCachedAttachmentUrl?: (attachmentId: string, variant: AttachmentVariant) => string | null;
  getPrefetchedDimensions?: (attachmentId: string) => { width: number; height: number } | null;
  onLoadAttachmentUrl: (
    attachmentId: string,
    variant: AttachmentVariant,
    options?: { forceRevalidate?: boolean },
  ) => Promise<string | null>;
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
  originRect,
  onRequestRestoreFocus,
  getCachedAttachmentUrl,
  getPrefetchedDimensions,
  onLoadAttachmentUrl,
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
    return getCachedAttachmentUrl(firstId, "original");
  });
  const [loading, setLoading] = useState(false);
  const [failed, setFailed] = useState(false);
  const [retrySeq, setRetrySeq] = useState(0);
  const [zoom, setZoom] = useState(GALLERY_MIN_ZOOM);
  const [offset, setOffset] = useState({ x: 0, y: 0 });
  const [dragging, setDragging] = useState(false);
  const [morphPhase, setMorphPhase] = useState<"opening" | "open" | "closing">("opening");
  const [copySupported] = useState(
    () =>
      typeof navigator !== "undefined" &&
      typeof navigator.clipboard?.write === "function" &&
      typeof ClipboardItem !== "undefined",
  );
  const [busyAction, setBusyAction] = useState<"copy" | "download" | null>(null);

  const dragStartRef = useRef<{ x: number; y: number; originX: number; originY: number } | null>(
    null,
  );
  const tempObjectUrlsRef = useRef<Map<string, ReturnType<typeof setTimeout>>>(new Map());
  const closeTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);
  const closingRef = useRef(false);
  const backdropRef = useRef<HTMLDivElement | null>(null);

  const safeIndex = clampStackIndex(currentIndex, attachmentIds.length);
  const currentId = attachmentIds[safeIndex] ?? null;
  const currentMeta = currentId ? metadataById[currentId] : undefined;

  const prefersReducedMotion =
    typeof window !== "undefined" &&
    typeof window.matchMedia === "function" &&
    window.matchMedia("(prefers-reduced-motion: reduce)").matches;

  const morphOrigin = !prefersReducedMotion && typeof window !== "undefined"
    ? computeQuickLookMorphOrigin(originRect, {
        width: window.innerWidth,
        height: window.innerHeight,
      })
    : null;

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
    revokeAllTempUrls();
    if (prefersReducedMotion) {
      onClose();
      return;
    }
    setMorphPhase("closing");
    closeTimerRef.current = setTimeout(() => {
      closeTimerRef.current = null;
      onClose();
    }, 180);
  }, [onClose, prefersReducedMotion, revokeAllTempUrls]);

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
      revokeAllTempUrls();
      onRequestRestoreFocus?.();
    };
  }, [onRequestRestoreFocus, revokeAllTempUrls]);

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

    let active = true;
    setLoading(true);
    setFailed(false);
    setImageUrl(null);
    void onLoadAttachmentUrl(currentId, "original", retrySeq > 0 ? { forceRevalidate: true } : undefined)
      .then((url) => {
        if (!active) return;
        if (url) {
          setImageUrl(url);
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
  }, [currentId, retrySeq, getCachedAttachmentUrl, onLoadAttachmentUrl]);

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

  const prefetchedDims = currentId && getPrefetchedDimensions ? getPrefetchedDimensions(currentId) : null;
  const knownWidth = prefetchedDims?.width || currentMeta?.width || 0;
  const knownHeight = prefetchedDims?.height || currentMeta?.height || 0;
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
      class={`image-gallery-backdrop phase-${morphPhase}`}
      role="dialog"
      aria-modal="true"
      aria-label="Quick Look image preview"
      onClick={(e) => {
        if (e.target === e.currentTarget) requestClose();
      }}
    >
      <header class="image-gallery-topbar">
        <span class="image-gallery-counter" aria-live="polite">
          {attachmentIds.length > 0 ? `${safeIndex + 1} / ${attachmentIds.length}` : "Gallery"}
        </span>

        <div class="image-gallery-actions">
          <div class="image-gallery-action-group" role="group" aria-label="Zoom controls">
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
              disabled={busyAction !== null || !imageUrl}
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
              disabled={busyAction !== null || !imageUrl}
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

        <div class="image-gallery-viewport">
          {loading && !imageUrl && (
            <div class="image-gallery-status" aria-label="Loading full-resolution image">
              <span class="chat-spinner light" aria-hidden="true" />
              <span>Loading full image…</span>
            </div>
          )}

          {!loading && failed && (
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

          {imageUrl && (
            <img
              src={imageUrl}
              alt={dimensionsLabel ? `Image attachment (${dimensionsLabel})` : "Image attachment"}
              width={knownWidth > 0 ? knownWidth : undefined}
              height={knownHeight > 0 ? knownHeight : undefined}
              class={`image-gallery-img${zoom > 1.05 ? " zoomed" : ""}${dragging ? " dragging" : ""}`}
              style={{
                transform: imageTransform,
                ...(knownWidth > 0 && knownHeight > 0
                  ? { aspectRatio: `${knownWidth} / ${knownHeight}` }
                  : {}),
              }}
              draggable={false}
              onDblClick={handleDoubleClick}
              onPointerDown={handlePointerDown}
              onPointerMove={handlePointerMove}
              onPointerUp={handlePointerUp}
              onPointerCancel={handlePointerUp}
            />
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
