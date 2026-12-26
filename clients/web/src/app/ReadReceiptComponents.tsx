import { useEffect, useLayoutEffect, useRef, useState } from "preact/hooks";
import type {
  MessageReaderInfo,
  ReaderInspectorModel,
} from "./state.ts";
import {
  READ_RECEIPT_UI_STYLE,
  formatReadTimestampHHmm,
  formatReaderSummary,
  getAvatarInitialFallbackColor,
  getAvatarSingleInitial,
  getReadReceiptLabels,
  sanitizeAvatarUrl,
  sliceReaderAvatarStack,
} from "./state.ts";
import { IconClose, IconMessageCheck } from "./Icons.tsx";

export interface ReaderAvatarProps {
  identity: string;
  displayName: string;
  size: number;
  hasAvatar?: boolean;
  avatarETag?: string;
  presenceAvatarUrl?: string | null;
  withRing?: boolean;
  getCachedUserAvatarUrl?: (userId: string, knownETag?: string) => string | null;
  onLoadUserAvatarUrl?: (userId: string, knownETag?: string) => Promise<string | null>;
}

/**
 * Circular reader/participant avatar replicating Apple `MumboAvatarView`:
 * - When `hasAvatar === false`, skips remote avatar fetches and renders the
 *   6-color WCAG AA initial-letter fallback directly at 100% opacity.
 * - Otherwise reuses cached/presence avatar URLs and falls back immediately on
 *   missing data or load error.
 */
export function ReaderAvatar({
  identity,
  displayName,
  size,
  hasAvatar,
  avatarETag,
  presenceAvatarUrl,
  withRing = false,
  getCachedUserAvatarUrl,
  onLoadUserAvatarUrl,
}: ReaderAvatarProps) {
  const safePresenceUrl = hasAvatar === false ? null : sanitizeAvatarUrl(presenceAvatarUrl);
  const initialCached =
    hasAvatar === false
      ? null
      : (safePresenceUrl ?? getCachedUserAvatarUrl?.(identity, avatarETag) ?? null);
  const [resolvedUrl, setResolvedUrl] = useState<string | null>(initialCached);
  const [failedUrl, setFailedUrl] = useState<string | null>(null);

  useEffect(() => {
    if (hasAvatar === false) {
      setResolvedUrl(null);
      setFailedUrl(null);
      return;
    }
    if (safePresenceUrl) {
      setResolvedUrl(safePresenceUrl);
      setFailedUrl(null);
      return;
    }
    const cached = getCachedUserAvatarUrl?.(identity, avatarETag) ?? null;
    if (cached) {
      setResolvedUrl(cached);
      setFailedUrl(null);
    } else {
      setResolvedUrl(null);
    }
    if (!onLoadUserAvatarUrl || !identity.trim()) {
      return;
    }
    let cancelled = false;
    void onLoadUserAvatarUrl(identity, avatarETag).then((url) => {
      if (cancelled) return;
      if (url) {
        setResolvedUrl(url);
        setFailedUrl(null);
      }
    });
    return () => {
      cancelled = true;
    };
  }, [identity, hasAvatar, avatarETag, safePresenceUrl, getCachedUserAvatarUrl, onLoadUserAvatarUrl]);

  const showImage = Boolean(resolvedUrl && resolvedUrl !== failedUrl);
  const bgColor = getAvatarInitialFallbackColor(identity || displayName);
  const initial = getAvatarSingleInitial(displayName, identity);
  const fontSize = Math.max(8, Math.round(size * 0.5));

  return (
    <span
      class={`reader-avatar${withRing ? " has-ring" : ""}${showImage ? " has-image" : " is-initial"}`}
      style={{
        width: `${size}px`,
        height: `${size}px`,
        backgroundColor: showImage ? undefined : bgColor,
        fontSize: `${fontSize}px`,
      }}
      aria-hidden="true"
    >
      {showImage && resolvedUrl ? (
        <img
          src={resolvedUrl}
          alt=""
          class="reader-avatar-img"
          draggable={false}
          onError={() => setFailedUrl(resolvedUrl)}
        />
      ) : (
        <span class="reader-avatar-initial">{initial}</span>
      )}
    </span>
  );
}

export interface ReaderAvatarStackProps {
  readers: readonly MessageReaderInfo[];
  locale: string;
  presenceAvatarUrlByIdentity: Readonly<Record<string, string | undefined>>;
  inlineSummary?: string;
  testId?: string;
  onOpen: (anchorEl: HTMLElement) => void;
  getCachedUserAvatarUrl?: (userId: string, knownETag?: string) => string | null;
  onLoadUserAvatarUrl?: (userId: string, knownETag?: string) => Promise<string | null>;
}

/**
 * Watermark mini-avatar stack replicating Apple `MumboReaderAvatarStackView`:
 * - 16px circular mini-avatars, -4px overlap, 1.5px canvas-colored ring
 * - Max 5 visible avatars + `+N` capsule (minWidth 20px, height 16px, 9px semibold)
 * - Combined single accessible button announcing the formatted reader summary.
 */
export function ReaderAvatarStack({
  readers,
  locale,
  presenceAvatarUrlByIdentity,
  inlineSummary,
  onOpen,
  getCachedUserAvatarUrl,
  onLoadUserAvatarUrl,
}: ReaderAvatarStackProps) {
  if (readers.length === 0) return null;
  const labels = getReadReceiptLabels(locale);
  const summary = inlineSummary ?? formatReaderSummary(readers, locale);
  const { visible, overflowCount } = sliceReaderAvatarStack(
    readers,
    READ_RECEIPT_UI_STYLE.maxVisibleMiniAvatars,
  );

  return (
    <button
      type="button"
      class="reader-avatar-stack-btn"
      aria-label={summary}
      title={`${summary} — ${labels.showsWhoReadHint}`}
      onClick={(e) => {
        e.stopPropagation();
        onOpen(e.currentTarget);
      }}
    >
      <span class="reader-avatar-stack" aria-hidden="true">
        {visible.map((reader, idx) => (
          <span
            key={reader.identity}
            class="reader-avatar-stack-slot"
            style={{
              marginLeft: idx === 0 ? "0px" : `${READ_RECEIPT_UI_STYLE.miniAvatarOverlap}px`,
              zIndex: visible.length - idx,
            }}
          >
            <ReaderAvatar
              identity={reader.identity}
              displayName={reader.displayName}
              size={READ_RECEIPT_UI_STYLE.miniAvatarSize}
              hasAvatar={reader.hasAvatar}
              avatarETag={reader.avatarETag}
              presenceAvatarUrl={presenceAvatarUrlByIdentity[reader.identity]}
              withRing
              getCachedUserAvatarUrl={getCachedUserAvatarUrl}
              onLoadUserAvatarUrl={onLoadUserAvatarUrl}
            />
          </span>
        ))}
        {overflowCount > 0 && (
          <span
            class="reader-overflow-capsule"
            style={{
              marginLeft: `${READ_RECEIPT_UI_STYLE.miniAvatarOverlap}px`,
              zIndex: 0,
            }}
          >
            +{overflowCount}
          </span>
        )}
      </span>
      {inlineSummary && (
        <span class="chat-delivery-read" aria-hidden="true">
          {inlineSummary}
        </span>
      )}
    </button>
  );
}

export interface ReaderInspectorPopoverProps {
  model: ReaderInspectorModel;
  anchorRect: { top: number; left: number; bottom: number; right: number } | null;
  locale: string;
  presenceAvatarUrlByIdentity: Readonly<Record<string, string | undefined>>;
  onClose: () => void;
  getCachedUserAvatarUrl?: (userId: string, knownETag?: string) => string | null;
  onLoadUserAvatarUrl?: (userId: string, knownETag?: string) => Promise<string | null>;
}

/**
 * Floating accessible Reader Inspector popover replicating Apple `MumboMessageReaderInspectorView`:
 * - Fixed width `280px`, scrollable max height `340px`
 * - `role="dialog"`, `Escape` & outside-click dismiss
 * - Live reactive rendering from parent state for instant SSE updates while open.
 */
export function ReaderInspectorPopover({
  model,
  anchorRect,
  locale,
  presenceAvatarUrlByIdentity,
  onClose,
  getCachedUserAvatarUrl,
  onLoadUserAvatarUrl,
}: ReaderInspectorPopoverProps) {
  const labels = getReadReceiptLabels(locale);
  const popoverRef = useRef<HTMLDivElement | null>(null);
  const closeBtnRef = useRef<HTMLButtonElement | null>(null);
  const [coords, setCoords] = useState<{ top: number; left: number }>(() => {
    const fallbackW = READ_RECEIPT_UI_STYLE.popoverWidth;
    const vw = typeof window !== "undefined" ? window.innerWidth : 1024;
    const vh = typeof window !== "undefined" ? window.innerHeight : 768;
    const left = anchorRect
      ? Math.max(12, Math.min(vw - fallbackW - 12, anchorRect.right - fallbackW))
      : Math.max(12, Math.round((vw - fallbackW) / 2));
    const top = anchorRect
      ? Math.max(12, Math.min(vh - READ_RECEIPT_UI_STYLE.popoverMaxHeight - 12, anchorRect.bottom + 6))
      : Math.max(12, Math.round((vh - READ_RECEIPT_UI_STYLE.popoverMaxHeight) / 2));
    return { top, left };
  });

  useLayoutEffect(() => {
    const el = popoverRef.current;
    if (!el || typeof window === "undefined") return;
    const rect = el.getBoundingClientRect();
    const w = rect.width || READ_RECEIPT_UI_STYLE.popoverWidth;
    const h = rect.height || READ_RECEIPT_UI_STYLE.popoverMaxHeight;
    const vw = window.innerWidth;
    const vh = window.innerHeight;
    const margin = 12;

    let left = anchorRect ? anchorRect.right - w : (vw - w) / 2;
    if (left < margin && anchorRect) {
      left = anchorRect.left;
    }
    left = Math.max(margin, Math.min(vw - w - margin, left));

    let top = anchorRect ? anchorRect.bottom + 6 : (vh - h) / 2;
    if (anchorRect && top + h + margin > vh) {
      const aboveTop = anchorRect.top - h - 6;
      top = aboveTop >= margin ? aboveTop : Math.max(margin, vh - h - margin);
    } else {
      top = Math.max(margin, Math.min(vh - h - margin, top));
    }
    setCoords({ top: Math.round(top), left: Math.round(left) });
  }, [anchorRect, model.readers.length, model.unreadParticipants.length]);

  useEffect(() => {
    closeBtnRef.current?.focus({ preventScroll: true });
  }, []);

  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        e.preventDefault();
        e.stopPropagation();
        onClose();
      }
    };
    const onPointerDown = (e: MouseEvent) => {
      const target = e.target;
      if (target instanceof Node && popoverRef.current?.contains(target)) {
        return;
      }
      onClose();
    };
    window.addEventListener("keydown", onKeyDown, true);
    window.addEventListener("mousedown", onPointerDown, true);
    return () => {
      window.removeEventListener("keydown", onKeyDown, true);
      window.removeEventListener("mousedown", onPointerDown, true);
    };
  }, [onClose]);

  return (
    <div
      ref={popoverRef}
      class="reader-inspector-popover"
      role="dialog"
      aria-modal="false"
      aria-label={labels.readReceiptsLabel}
      style={{
        top: `${coords.top}px`,
        left: `${coords.left}px`,
        width: `${READ_RECEIPT_UI_STYLE.popoverWidth}px`,
        maxHeight: `${READ_RECEIPT_UI_STYLE.popoverMaxHeight}px`,
      }}
    >
      <div class="reader-inspector-header">
        <span class="reader-inspector-title">{labels.readReceiptsLabel}</span>
        <button
          ref={closeBtnRef}
          type="button"
          class="reader-inspector-close"
          onClick={onClose}
          aria-label={labels.close}
          title={labels.close}
        >
          <IconClose size={13} />
        </button>
      </div>

      <div class="reader-inspector-scroll">
        <div class="reader-inspector-section">
          <h3 class="reader-inspector-section-header">
            {labels.readBySection(model.readers.length)}
          </h3>

          {model.isEmpty ? (
            <div class="reader-inspector-empty">
              <IconMessageCheck size={16} />
              <span>{labels.emptyReaders}</span>
            </div>
          ) : (
            <ul class="reader-inspector-list">
              {model.readers.map((reader) => {
                const hhmm = formatReadTimestampHHmm(reader.readAt);
                const rowAria = hhmm
                  ? `${reader.displayName}, @${reader.identity}, ${hhmm}`
                  : `${reader.displayName}, @${reader.identity}`;
                return (
                  <li key={reader.identity} class="reader-inspector-row" aria-label={rowAria}>
                    <ReaderAvatar
                      identity={reader.identity}
                      displayName={reader.displayName}
                      size={READ_RECEIPT_UI_STYLE.inspectorAvatarSize}
                      hasAvatar={reader.hasAvatar}
                      avatarETag={reader.avatarETag}
                      presenceAvatarUrl={presenceAvatarUrlByIdentity[reader.identity]}
                      getCachedUserAvatarUrl={getCachedUserAvatarUrl}
                      onLoadUserAvatarUrl={onLoadUserAvatarUrl}
                    />
                    <div class="reader-inspector-row-text">
                      <span class="reader-inspector-name">{reader.displayName}</span>
                      <span class="reader-inspector-handle">@{reader.identity}</span>
                    </div>
                    {hhmm && <span class="reader-inspector-time">{hhmm}</span>}
                  </li>
                );
              })}
            </ul>
          )}
        </div>

        {!model.isDirectMessage && model.unreadParticipants.length > 0 && (
          <>
            <div class="reader-inspector-divider" role="separator" />
            <div class="reader-inspector-section">
              <h3 class="reader-inspector-section-header">
                {labels.notYetReadSection(model.unreadParticipants.length)}
              </h3>
              <ul class="reader-inspector-list">
                {model.unreadParticipants.map((member) => (
                  <li
                    key={member.identity}
                    class="reader-inspector-row"
                    aria-label={`${member.displayName}, @${member.identity}`}
                  >
                    <ReaderAvatar
                      identity={member.identity}
                      displayName={member.displayName}
                      size={READ_RECEIPT_UI_STYLE.inspectorAvatarSize}
                      presenceAvatarUrl={presenceAvatarUrlByIdentity[member.identity]}
                      getCachedUserAvatarUrl={getCachedUserAvatarUrl}
                      onLoadUserAvatarUrl={onLoadUserAvatarUrl}
                    />
                    <div class="reader-inspector-row-text">
                      <span class="reader-inspector-name">{member.displayName}</span>
                      <span class="reader-inspector-handle">@{member.identity}</span>
                    </div>
                  </li>
                ))}
              </ul>
            </div>
          </>
        )}
      </div>
    </div>
  );
}
