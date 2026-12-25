import { useEffect, useRef, useState } from "preact/hooks";
import {
  IDLE_ORIGINAL_DOWNLOAD_STATE,
  evaluateQuickLookOpenGate,
  formatOriginalDownloadAriaLabel,
} from "../attachments.ts";
import type { Attachment, AttachmentVariant, OriginalDownloadState } from "../index.ts";
import { computeImagePreviewSize } from "./state.ts";
import {
  IMESSAGE_PHOTO_STACK_METRICS,
  clampStackIndex,
  cycleStackIndex,
  getPhotoStackLayerTransform,
  getVisibleStackLayers,
  shouldBlockQuickLookSpaceKey,
  shouldCommitStackSwipe,
} from "./imessage.ts";
import type { RectLike } from "./imessage.ts";
import {
  IconAlert,
  IconChevronLeft,
  IconChevronRight,
  IconGrid,
  IconRefresh,
  IconStack,
} from "./Icons.tsx";

export interface PhotoOpenPayload {
  attachmentId: string;
  groupIds?: readonly string[];
  originRect: RectLike | null;
  triggerElement: HTMLElement | null;
}

export interface PhotoStackViewProps {
  attachmentIds: readonly string[];
  metadataById: Record<string, Attachment>;
  originalDownloadStatesById?: Readonly<Record<string, OriginalDownloadState>>;
  cacheEpoch?: number;
  isSelf: boolean;
  onLoadAttachmentUrl?: (
    attachmentId: string,
    variant: AttachmentVariant,
    options?: { forceRevalidate?: boolean },
  ) => Promise<string | null>;
  onPrefetchOriginal?: (attachmentId: string) => void;
  onEnqueueOriginal?: (attachmentId: string) => void;
  onRetryOriginal?: (attachmentId: string) => void;
  onOpen: (payload: PhotoOpenPayload) => void;
  onStackDragChange?: (dragging: boolean) => void;
  onStackInteractionLockChange?: (locked: boolean) => void;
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

function OriginalDownloadBadge({
  state,
  compact = false,
  onRetry,
}: {
  state: OriginalDownloadState;
  compact?: boolean;
  onRetry?: () => void;
}) {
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
): { url: string | null; loading: boolean; failed: boolean } {
  const [url, setUrl] = useState<string | null>(null);
  const [loading, setLoading] = useState(Boolean(onLoadAttachmentUrl));
  const [failed, setFailed] = useState(false);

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
  }, [attachmentId, onLoadAttachmentUrl, retrySeq, cacheEpoch]);

  return { url, loading, failed };
}

function SinglePhotoCard({
  attachmentId,
  metadata,
  originalState,
  cacheEpoch = 0,
  onLoadAttachmentUrl,
  onEnqueueOriginal,
  onRetryOriginal,
  onOpen,
  tileClassName,
  showCaptionOverlay = false,
}: {
  attachmentId: string;
  metadata?: Attachment;
  originalState: OriginalDownloadState;
  cacheEpoch?: number;
  onLoadAttachmentUrl?: PhotoStackViewProps["onLoadAttachmentUrl"];
  onEnqueueOriginal?: (attachmentId: string) => void;
  onRetryOriginal?: (attachmentId: string) => void;
  onOpen: (payload: PhotoOpenPayload) => void;
  tileClassName?: string;
  showCaptionOverlay?: boolean;
}) {
  const [retrySeq, setRetrySeq] = useState(0);
  const { url: thumbUrl, loading, failed } = useAttachmentThumbUrl(
    attachmentId,
    onLoadAttachmentUrl,
    retrySeq,
    cacheEpoch,
  );
  const triggerRef = useRef<HTMLButtonElement | null>(null);
  const displayUrl = originalState.status === "ready" ? originalState.objectUrl : thumbUrl;

  const boundedSize = showCaptionOverlay
    ? null
    : computeImagePreviewSize(metadata?.width, metadata?.height);

  const cardStyle = !displayUrl && boundedSize
    ? { width: `${boundedSize.width}px`, height: `${boundedSize.height}px` }
    : undefined;

  const openOrHandleGate = (el: HTMLElement | null) => {
    const gate = evaluateQuickLookOpenGate(originalState);
    if (gate.kind === "allowed") {
      const rect = el ? el.getBoundingClientRect() : null;
      onOpen({
        attachmentId,
        originRect: rect
          ? { left: rect.left, top: rect.top, width: rect.width, height: rect.height }
          : null,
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

  const isDownloading = originalState.status === "downloading";

  return (
    <div
      class={`chat-attachment-card${tileClassName ? ` ${tileClassName}` : ""}${displayUrl ? " loaded" : " placeholder"}`}
      style={cardStyle}
      data-original-state={originalState.status}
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
          aria-label={formatOriginalDownloadAriaLabel("Image attachment", originalState)}
        >
          <img
            src={displayUrl}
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

      {/* Non-nested sibling badge so Retry <button> never nests inside open <button>. */}
      {displayUrl && (
        <OriginalDownloadBadge
          state={originalState}
          compact={showCaptionOverlay}
          onRetry={() => onRetryOriginal?.(attachmentId)}
        />
      )}
    </div>
  );
}

function StackLayerImage({
  attachmentId,
  originalState,
  cacheEpoch = 0,
  onLoadAttachmentUrl,
}: {
  attachmentId: string;
  originalState: OriginalDownloadState;
  cacheEpoch?: number;
  onLoadAttachmentUrl?: PhotoStackViewProps["onLoadAttachmentUrl"];
}) {
  const [retrySeq, setRetrySeq] = useState(0);
  const { url: thumbUrl, loading, failed } = useAttachmentThumbUrl(
    attachmentId,
    onLoadAttachmentUrl,
    retrySeq,
    cacheEpoch,
  );
  const displayUrl = originalState.status === "ready" ? originalState.objectUrl : thumbUrl;
  if (displayUrl) {
    return (
      <img
        src={displayUrl}
        alt="Image attachment"
        class="chat-stack-img"
        loading="lazy"
        draggable={false}
      />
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

export function PhotoStackView({
  attachmentIds,
  metadataById,
  originalDownloadStatesById,
  cacheEpoch = 0,
  isSelf,
  onLoadAttachmentUrl,
  onEnqueueOriginal,
  onRetryOriginal,
  onOpen,
  onStackDragChange,
  onStackInteractionLockChange,
}: PhotoStackViewProps) {
  const [mode, setMode] = useState<"stack" | "grid">("stack");
  const [activeIndex, setActiveIndex] = useState(0);
  const [dragOffsetX, setDragOffsetX] = useState(0);
  const [isDragging, setIsDragging] = useState(false);

  const reducedMotion = usePrefersReducedMotion();
  const frontCardRef = useRef<HTMLDivElement | null>(null);
  const dragStartRef = useRef<{ x: number; y: number; pointerId: number } | null>(null);
  const didSwipeRef = useRef(false);

  const count = attachmentIds.length;
  const safeIndex = clampStackIndex(activeIndex, count);

  useEffect(() => {
    if (activeIndex !== safeIndex) {
      setActiveIndex(safeIndex);
    }
  }, [activeIndex, safeIndex]);

  useEffect(() => {
    return () => {
      onStackDragChange?.(false);
      onStackInteractionLockChange?.(false);
    };
  }, [onStackDragChange, onStackInteractionLockChange]);

  if (count === 0) return null;

  // Single image: frameless edge-to-edge card preserving true aspect ratio + 0.75px inner stroke.
  if (count === 1) {
    const id = attachmentIds[0];
    return (
      <div class={`chat-single-photo${isSelf ? " self" : " peer"}`}>
        <SinglePhotoCard
          attachmentId={id}
          metadata={metadataById[id]}
          originalState={resolveOriginalState(id, originalDownloadStatesById)}
          cacheEpoch={cacheEpoch}
          onLoadAttachmentUrl={onLoadAttachmentUrl}
          onEnqueueOriginal={onEnqueueOriginal}
          onRetryOriginal={onRetryOriginal}
          onOpen={onOpen}
        />
      </div>
    );
  }

  // Grid mode: 2-column 6px gap, 12px radius tiles with count pill & Stack toggle.
  if (mode === "grid") {
    return (
      <div class={`chat-photo-grid-wrap${isSelf ? " self" : " peer"}`}>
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
              onLoadAttachmentUrl={onLoadAttachmentUrl}
              onEnqueueOriginal={onEnqueueOriginal}
              onRetryOriginal={onRetryOriginal}
              onOpen={(payload) =>
                onOpen({ ...payload, groupIds: attachmentIds })
              }
              tileClassName="chat-photo-grid-tile"
              showCaptionOverlay
            />
          ))}
        </div>
      </div>
    );
  }

  // Stack mode: fanned deck (max 4 visible layers, ±3°–6° alternating tilt).
  const frontId = attachmentIds[safeIndex];
  const frontOriginalState = frontId
    ? resolveOriginalState(frontId, originalDownloadStatesById)
    : IDLE_ORIGINAL_DOWNLOAD_STATE;
  const layers = getVisibleStackLayers(
    attachmentIds,
    safeIndex,
    IMESSAGE_PHOTO_STACK_METRICS.maxVisibleLayers,
  );
  // Render back-to-front so depth 0 is stacked last (on top).
  const orderedBackToFront = [...layers].reverse();

  const cycleBy = (delta: number) => {
    setActiveIndex((prev) => cycleStackIndex(prev, delta, count, true));
  };

  const openFrontInQuickLook = () => {
    if (!frontId) return;
    const gate = evaluateQuickLookOpenGate(frontOriginalState);
    if (gate.kind === "allowed") {
      const el = frontCardRef.current;
      const rect = el ? el.getBoundingClientRect() : null;
      onOpen({
        attachmentId: frontId,
        groupIds: attachmentIds,
        originRect: rect
          ? { left: rect.left, top: rect.top, width: rect.width, height: rect.height }
          : null,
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
    if (!isDragging && Math.abs(dx) > 6 && Math.abs(dx) > Math.abs(dy) * 0.9) {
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
    onStackInteractionLockChange?.(false);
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
    <div class={`chat-photo-stack-wrap${isSelf ? " self" : " peer"}`}>
      <div
        ref={frontCardRef}
        class={`chat-photo-stack${isDragging ? " dragging" : ""}`}
        role="group"
        tabIndex={0}
        data-quicklook-trigger="true"
        data-original-state={frontOriginalState.status}
        aria-label={formatOriginalDownloadAriaLabel(
          `Photo stack, ${count} images, showing ${safeIndex + 1} of ${count}`,
          frontOriginalState,
        )}
        onPointerEnter={() => {
          onStackInteractionLockChange?.(true);
        }}
        onPointerLeave={() => {
          if (!isDragging) onStackInteractionLockChange?.(false);
        }}
        onPointerDown={handlePointerDown}
        onPointerMove={handlePointerMove}
        onPointerUp={finishDrag}
        onPointerCancel={finishDrag}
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
                originalState={resolveOriginalState(layer.id, originalDownloadStatesById)}
                cacheEpoch={cacheEpoch}
                onLoadAttachmentUrl={onLoadAttachmentUrl}
              />
            </div>
          );
        })}

        <div class="chat-stack-overlay" aria-hidden="false">
          <span class="chat-stack-counter" aria-live="polite">
            {safeIndex + 1} / {count}
          </span>

          <button
            type="button"
            class="chat-stack-grid-btn"
            onClick={(e) => {
              e.stopPropagation();
              setMode("grid");
            }}
            aria-label="Switch to grid view"
            title="Switch to grid view"
          >
            <IconGrid size={13} />
          </button>
        </div>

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
    </div>
  );
}
