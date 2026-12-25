import { useEffect, useRef, useState } from "preact/hooks";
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
  onLoadAttachmentUrl,
  onDownloadAttachment,
  onNotify,
  onClose,
}: ImageGalleryModalProps) {
  const [currentIndex, setCurrentIndex] = useState(() =>
    stepGalleryIndex(initialIndex, 0, attachmentIds.length),
  );
  const [imageUrl, setImageUrl] = useState<string | null>(null);
  const [loading, setLoading] = useState(false);
  const [failed, setFailed] = useState(false);
  const [retrySeq, setRetrySeq] = useState(0);
  const [zoom, setZoom] = useState(GALLERY_MIN_ZOOM);
  const [offset, setOffset] = useState({ x: 0, y: 0 });
  const [dragging, setDragging] = useState(false);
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

  const currentId = attachmentIds[currentIndex] ?? null;
  const currentMeta = currentId ? metadataById[currentId] : undefined;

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
  }, [currentId, retrySeq, onLoadAttachmentUrl]);

  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        e.preventDefault();
        onClose();
        return;
      }
      if (e.key === "ArrowLeft") {
        e.preventDefault();
        stepTo(-1);
        return;
      }
      if (e.key === "ArrowRight") {
        e.preventDefault();
        stepTo(1);
        return;
      }
      if (e.key === "+" || e.key === "=") {
        e.preventDefault();
        setZoom((z) => clampGalleryZoom(z + GALLERY_ZOOM_STEP));
        return;
      }
      if (e.key === "-") {
        e.preventDefault();
        setZoom((z) => {
          const next = clampGalleryZoom(z - GALLERY_ZOOM_STEP);
          if (next <= 1.01) setOffset({ x: 0, y: 0 });
          return next;
        });
        return;
      }
      if (e.key === "0") {
        e.preventDefault();
        resetTransform();
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [attachmentIds.length, onClose]);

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
        setTimeout(() => URL.revokeObjectURL(objectUrl), 1000);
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

  const dimensionsLabel = currentMeta
    ? formatAttachmentDimensions(currentMeta.width, currentMeta.height)
    : "";
  const sizeLabel = currentMeta ? formatAttachmentBytes(currentMeta.size_bytes) : "";

  return (
    <div
      class="image-gallery-backdrop"
      role="dialog"
      aria-modal="true"
      aria-label="Image gallery"
      onClick={(e) => {
        if (e.target === e.currentTarget) onClose();
      }}
    >
      <header class="image-gallery-topbar">
        <span class="image-gallery-counter" aria-live="polite">
          {attachmentIds.length > 0 ? `${currentIndex + 1} / ${attachmentIds.length}` : "Gallery"}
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
            onClick={onClose}
            aria-label="Close gallery"
            title="Close (Esc)"
          >
            <IconClose size={16} />
          </button>
        </div>
      </header>

      <div
        class="image-gallery-stage"
        onWheel={handleWheel}
        onClick={(e) => {
          if (e.target === e.currentTarget) onClose();
        }}
      >
        {attachmentIds.length > 1 && (
          <button
            type="button"
            class="image-gallery-nav prev"
            onClick={() => stepTo(-1)}
            disabled={currentIndex === 0}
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
              class={`image-gallery-img${zoom > 1.05 ? " zoomed" : ""}${dragging ? " dragging" : ""}`}
              style={{
                transform: `translate3d(${offset.x}px, ${offset.y}px, 0) scale(${zoom})`,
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
            disabled={currentIndex >= attachmentIds.length - 1}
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
        <span class="image-gallery-hint">Double-click to zoom · Esc to close</span>
      </footer>
    </div>
  );
}
