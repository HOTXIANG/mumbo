/**
 * Pure, zero-dependency iMessage grouped-bubble geometry, time-separator,
 * Photo Stack transform/bounds, Quick Look keyboard gating, paste
 * classification, and blank-area blur helpers for Mumbo Web.
 *
 * Mirrors docs/ui-reference/imessage-chat/README.md (Apple benchmark #507/#515).
 * Compatible with TypeScript `strict: true` + `verbatimModuleSyntax: true`
 * and Node 22+/24+ native type stripping.
 */

import { isAllowedAttachmentMimeType } from "../attachments.ts";

export type BubblePosition = "single" | "first" | "middle" | "last";

export const IMESSAGE_BUBBLE_METRICS = Object.freeze({
  outerCornerRadiusPx: 18,
  groupedCornerRadiusPx: 5,
  tailWidthPx: 7,
  tailHeightPx: 11,
  timestampGapMs: 900 * 1000,
  swipeTimestampRevealMaxPx: 56,
  typingDotDiameterPx: 6.5,
  typingDotSpacingPx: 4,
  typingDotWaveOffsetPx: -3.5,
  typingDotStaggerSec: 0.16,
  typingDotCycleSec: 0.96,
  scrollToBottomButtonSizePx: 36,
});

export const IMESSAGE_PHOTO_STACK_METRICS = Object.freeze({
  maxVisibleLayers: 4,
  fanAnglesDegrees: Object.freeze([0.0, -4.5, 4.8, -3.2] as const),
  layerOffsets: Object.freeze([
    Object.freeze({ x: 0, y: 0 }),
    Object.freeze({ x: -10, y: 3 }),
    Object.freeze({ x: 11, y: 4 }),
    Object.freeze({ x: -6, y: 6 }),
  ] as const),
  layerScales: Object.freeze([1.0, 0.96, 0.92, 0.88] as const),
  swipeCommitThresholdPx: 48,
  swipeAxisRatio: 1.4,
  stackCornerRadiusPx: 18,
  stackCardMaxWidthPx: 248,
  stackCardMaxHeightPx: 212,
  gridSpacingPx: 6,
  gridCornerRadiusPx: 12,
  gridTileWidthPx: 136,
  gridTileHeightPx: 120,
  singleImageCornerRadiusPx: 16,
  singleImageInnerStrokePx: 0.75,
});

export interface BubbleCornerRadii {
  topLeft: number;
  topRight: number;
  bottomLeft: number;
  bottomRight: number;
}

export function computeBubblePosition(index: number, count: number): BubblePosition {
  if (!Number.isFinite(count) || count <= 1) return "single";
  const lastIndex = Math.floor(count) - 1;
  const idx = Number.isFinite(index) ? Math.floor(index) : 0;
  if (idx <= 0) return "first";
  if (idx >= lastIndex) return "last";
  return "middle";
}

export function bubbleShowsTail(position: BubblePosition): boolean {
  return position === "single" || position === "last";
}

/**
 * Tail suppression rule from docs/ui-reference/imessage-chat/README.md §2:
 * When a text bubble is immediately followed by one or more image attachments
 * inside the same message, the text bubble omits its tail.
 */
export function computeEffectiveShowsTail(
  position: BubblePosition,
  hasAttachmentsInMessage: boolean,
): boolean {
  return bubbleShowsTail(position) && !hasAttachmentsInMessage;
}

/**
 * Returns uniform corner radii `[TL, TR, BL, BR]` matching the Apple
 * `docs/ui-reference/imessage-chat-v2/` benchmark (all four corners identical
 * across `single`/`first`/`middle`/`last` on both incoming and outgoing sides,
 * in both LTR and RTL).
 */
export function getBubbleCornerRadii(
  _position: BubblePosition,
  _isSelf: boolean,
  _rtl = false,
): BubbleCornerRadii {
  const outer = IMESSAGE_BUBBLE_METRICS.outerCornerRadiusPx;
  return {
    topLeft: outer,
    topRight: outer,
    bottomLeft: outer,
    bottomRight: outer,
  };
}

function isSameCalendarDay(a: Date, b: Date): boolean {
  return (
    a.getFullYear() === b.getFullYear() &&
    a.getMonth() === b.getMonth() &&
    a.getDate() === b.getDate()
  );
}

/**
 * Returns true when a centered time separator should be inserted before `currIso`
 * (first message, calendar day change, or gap >= 15 min).
 */
export function shouldInsertTimeSeparator(
  prevIso: string | null | undefined,
  currIso: string,
  gapMs: number = IMESSAGE_BUBBLE_METRICS.timestampGapMs,
): boolean {
  const curr = new Date(currIso);
  if (Number.isNaN(curr.getTime())) return false;
  if (!prevIso) return true;
  const prev = new Date(prevIso);
  if (Number.isNaN(prev.getTime())) return true;
  if (!isSameCalendarDay(prev, curr)) return true;
  return curr.getTime() - prev.getTime() >= gapMs;
}

const WEEKDAY_NAMES = [
  "Sunday",
  "Monday",
  "Tuesday",
  "Wednesday",
  "Thursday",
  "Friday",
  "Saturday",
] as const;

const SHORT_MONTH_NAMES = [
  "Jan",
  "Feb",
  "Mar",
  "Apr",
  "May",
  "Jun",
  "Jul",
  "Aug",
  "Sep",
  "Oct",
  "Nov",
  "Dec",
] as const;

function pad2(n: number): string {
  return String(n).padStart(2, "0");
}

/**
 * Formats a centered iMessage time separator matching Apple's convention:
 * `Today HH:mm` / `Yesterday HH:mm` / `<Weekday> HH:mm` / `<MMM d>, HH:mm`.
 */
export function formatTimeSeparatorLabel(iso: string, now: Date = new Date()): string {
  const date = new Date(iso);
  if (Number.isNaN(date.getTime())) return "";
  const time = `${pad2(date.getHours())}:${pad2(date.getMinutes())}`;

  const startOfToday = new Date(now.getFullYear(), now.getMonth(), now.getDate()).getTime();
  const startOfMsgDay = new Date(date.getFullYear(), date.getMonth(), date.getDate()).getTime();
  const dayDiff = Math.round((startOfToday - startOfMsgDay) / 86_400_000);

  if (dayDiff === 0) return `Today ${time}`;
  if (dayDiff === 1) return `Yesterday ${time}`;
  if (dayDiff > 1 && dayDiff < 7) {
    return `${WEEKDAY_NAMES[date.getDay()]} ${time}`;
  }
  return `${SHORT_MONTH_NAMES[date.getMonth()]} ${date.getDate()}, ${time}`;
}

export function formatTimeSeparatorClock(iso: string): string {
  const date = new Date(iso);
  if (Number.isNaN(date.getTime())) return "";
  return `${pad2(date.getHours())}:${pad2(date.getMinutes())}`;
}

// ---------------------------------------------------------------------------
// Photo Stack bounds, clamping, layering & swipe math
// ---------------------------------------------------------------------------

export function clampStackIndex(index: number, count: number): number {
  if (!Number.isFinite(count) || count <= 0) return 0;
  const total = Math.floor(count);
  if (!Number.isFinite(index)) return 0;
  return Math.max(0, Math.min(total - 1, Math.floor(index)));
}

export function cycleStackIndex(
  current: number,
  delta: number,
  count: number,
  wrap = true,
): number {
  if (!Number.isFinite(count) || count <= 0) return 0;
  const total = Math.floor(count);
  const safeCurrent = clampStackIndex(current, total);
  const step = Number.isFinite(delta) ? Math.trunc(delta) : 0;
  if (total === 1 || step === 0) return safeCurrent;
  if (wrap) {
    return (((safeCurrent + step) % total) + total) % total;
  }
  return Math.max(0, Math.min(total - 1, safeCurrent + step));
}

export interface PhotoStackLayer {
  id: string;
  index: number;
  depth: number;
  isFront: boolean;
}

/**
 * Returns visible Photo Stack card layers ordered from front (`depth = 0`)
 * to back (`depth <= maxVisibleLayers - 1`), safely clamping out-of-bounds indices
 * when attachment arrays shrink.
 */
export function getVisibleStackLayers(
  ids: readonly string[],
  activeIndex: number,
  maxLayers: number = IMESSAGE_PHOTO_STACK_METRICS.maxVisibleLayers,
): PhotoStackLayer[] {
  const count = ids.length;
  if (count === 0) return [];
  const cap = Math.max(1, Math.min(count, Math.floor(maxLayers)));
  const frontIdx = clampStackIndex(activeIndex, count);
  const layers: PhotoStackLayer[] = [];
  for (let depth = 0; depth < cap; depth += 1) {
    const index = (frontIdx + depth) % count;
    layers.push({
      id: ids[index],
      index,
      depth,
      isFront: depth === 0,
    });
  }
  return layers;
}

export interface PhotoStackLayerTransform {
  rotateDeg: number;
  translateX: number;
  translateY: number;
  scale: number;
}

export function getPhotoStackLayerTransform(
  depth: number,
  reducedMotion = false,
): PhotoStackLayerTransform {
  const safeDepth = Math.max(
    0,
    Math.min(
      IMESSAGE_PHOTO_STACK_METRICS.maxVisibleLayers - 1,
      Number.isFinite(depth) ? Math.floor(depth) : 0,
    ),
  );
  if (reducedMotion) {
    return {
      rotateDeg: 0,
      translateX: safeDepth * 4,
      translateY: safeDepth * 3,
      scale: 1,
    };
  }
  const offset = IMESSAGE_PHOTO_STACK_METRICS.layerOffsets[safeDepth];
  return {
    rotateDeg: IMESSAGE_PHOTO_STACK_METRICS.fanAnglesDegrees[safeDepth],
    translateX: offset.x,
    translateY: offset.y,
    scale: IMESSAGE_PHOTO_STACK_METRICS.layerScales[safeDepth],
  };
}

export function shouldCommitStackSwipe(
  dx: number,
  dy: number,
  thresholdPx: number = IMESSAGE_PHOTO_STACK_METRICS.swipeCommitThresholdPx,
): -1 | 0 | 1 {
  if (!Number.isFinite(dx) || !Number.isFinite(dy)) return 0;
  if (Math.abs(dx) <= Math.abs(dy) * IMESSAGE_PHOTO_STACK_METRICS.swipeAxisRatio) {
    return 0;
  }
  if (dx <= -thresholdPx) return 1;
  if (dx >= thresholdPx) return -1;
  return 0;
}

export function shouldTrackTimestampSwipe(
  dx: number,
  dy: number,
  isStackDragging: boolean,
  isPointerInsideStack = false,
): boolean {
  if (isStackDragging || isPointerInsideStack) return false;
  if (!Number.isFinite(dx) || !Number.isFinite(dy)) return false;
  return dx < 0 && Math.abs(dx) > Math.abs(dy) * IMESSAGE_PHOTO_STACK_METRICS.swipeAxisRatio;
}

/**
 * iMessage v2 composer rule: embedded trailing send button (`↑`) is visible
 * only when trimmed text is non-empty or at least one attachment is queued.
 */
export function shouldShowInlineSendButton(
  draft: string,
  pendingAttachmentCount: number,
): boolean {
  if (draft.trim().length > 0) return true;
  return Number.isFinite(pendingAttachmentCount) && pendingAttachmentCount > 0;
}

/**
 * Caps unread badge text at `99+` matching `docs/ui-reference/imessage-chat-v2/`.
 */
export function formatUnreadBadgeCount(count: number | null | undefined): string | null {
  if (typeof count !== "number" || !Number.isFinite(count) || count <= 0) {
    return null;
  }
  const n = Math.floor(count);
  if (n <= 0) return null;
  return n > 99 ? "99+" : String(n);
}

export interface SendFileCandidate {
  name: string;
  type?: string;
  size?: number;
}

export interface SendFileValidationResult<F extends SendFileCandidate = SendFileCandidate> {
  supportedImages: F[];
  unsupportedFiles: F[];
  errorMessage: string | null;
}

/**
 * Validates files chosen via the distinct "Send File" action.
 * Currently the server attachment endpoint only supports PNG, JPEG, WebP, and
 * GIF images — unsupported non-image files return a clear user-facing error.
 */
export function validateSendFileSelection<F extends SendFileCandidate>(
  files: readonly F[],
): SendFileValidationResult<F> {
  const supportedImages: F[] = [];
  const unsupportedFiles: F[] = [];
  for (const file of files) {
    if (isAllowedAttachmentMimeType((file.type ?? "").trim())) {
      supportedImages.push(file);
    } else {
      unsupportedFiles.push(file);
    }
  }
  if (unsupportedFiles.length === 0) {
    return { supportedImages, unsupportedFiles, errorMessage: null };
  }
  const sample = unsupportedFiles[0];
  const label = (sample.type ?? "").trim() || sample.name || "unknown";
  const errorMessage =
    unsupportedFiles.length === 1
      ? `Unsupported file (${label}). Generic file attachments are not yet supported; choose a PNG, JPEG, WebP, or GIF image.`
      : `${unsupportedFiles.length} unsupported files skipped (including ${label}). Generic file attachments are not yet supported; choose PNG, JPEG, WebP, or GIF images.`;
  return { supportedImages, unsupportedFiles, errorMessage };
}

export const IMESSAGE_COMPOSER_V2_METRICS = Object.freeze({
  plusButtonSizePx: 34,
  fieldCornerRadiusPx: 20,
  embeddedSendButtonSizePx: 28,
  horizontalPaddingPx: 14,
  verticalPaddingPx: 10,
});

export function clampTimestampSwipeOffset(
  dx: number,
  maxPx: number = IMESSAGE_BUBBLE_METRICS.swipeTimestampRevealMaxPx,
): number {
  if (!Number.isFinite(dx)) return 0;
  return Math.max(-Math.max(0, maxPx), Math.min(0, dx));
}

// ---------------------------------------------------------------------------
// Quick Look keyboard gating & scale-morph geometry
// ---------------------------------------------------------------------------

export interface QuickLookSpaceGateInput {
  isComposing?: boolean;
  keyCode?: number;
  targetTag?: string | null;
  targetIsContentEditable?: boolean;
  targetRole?: string | null;
  hasModifier?: boolean;
}

const EDITABLE_TAGS = new Set(["input", "textarea", "select"]);
const EDITABLE_ROLES = new Set(["textbox", "searchbox", "combobox"]);

/**
 * Returns true when Spacebar must NOT trigger Quick Look open/toggle
 * (composer, search input, text fields, contentEditable, IME composition, modifiers).
 */
export function shouldBlockQuickLookSpaceKey(input: QuickLookSpaceGateInput): boolean {
  if (input.isComposing || input.keyCode === 229) return true;
  if (input.hasModifier) return true;
  if (input.targetIsContentEditable) return true;
  const tag = (input.targetTag ?? "").trim().toLowerCase();
  if (EDITABLE_TAGS.has(tag)) return true;
  const role = (input.targetRole ?? "").trim().toLowerCase();
  if (EDITABLE_ROLES.has(role)) return true;
  return false;
}

export type GalleryKeyAction =
  | "close"
  | "prev"
  | "next"
  | "zoom_in"
  | "zoom_out"
  | "zoom_reset"
  | "none";

export interface GalleryKeyEventLike {
  key: string;
  code?: string;
  isComposing?: boolean;
  keyCode?: number;
  repeat?: boolean;
  metaKey?: boolean;
  ctrlKey?: boolean;
  altKey?: boolean;
}

export function shouldHandleGalleryKey(e: GalleryKeyEventLike): GalleryKeyAction {
  if (e.isComposing || e.keyCode === 229) return "none";
  if (e.key === "Escape") return "close";
  if (
    (e.key === " " || e.code === "Space") &&
    !e.repeat &&
    !e.metaKey &&
    !e.ctrlKey &&
    !e.altKey
  ) {
    return "close";
  }
  if (e.key === "ArrowLeft") return "prev";
  if (e.key === "ArrowRight") return "next";
  if (e.key === "+" || e.key === "=") return "zoom_in";
  if (e.key === "-") return "zoom_out";
  if (e.key === "0") return "zoom_reset";
  return "none";
}

export interface RectLike {
  left: number;
  top: number;
  width: number;
  height: number;
}

export interface QuickLookMorphOrigin {
  translateX: number;
  translateY: number;
  scale: number;
}

export function computeQuickLookMorphOrigin(
  sourceRect: RectLike | null | undefined,
  viewport: { width: number; height: number },
): QuickLookMorphOrigin | null {
  if (!sourceRect) return null;
  if (
    !Number.isFinite(sourceRect.left) ||
    !Number.isFinite(sourceRect.top) ||
    !Number.isFinite(sourceRect.width) ||
    !Number.isFinite(sourceRect.height) ||
    sourceRect.width <= 0 ||
    sourceRect.height <= 0 ||
    viewport.width <= 0 ||
    viewport.height <= 0
  ) {
    return null;
  }
  const srcCenterX = sourceRect.left + sourceRect.width / 2;
  const srcCenterY = sourceRect.top + sourceRect.height / 2;
  const vpCenterX = viewport.width / 2;
  const vpCenterY = viewport.height / 2;
  const rawScale = Math.min(
    sourceRect.width / Math.max(1, viewport.width * 0.72),
    sourceRect.height / Math.max(1, viewport.height * 0.72),
  );
  const scale = Math.max(0.18, Math.min(0.95, rawScale));
  return {
    translateX: Math.round(srcCenterX - vpCenterX),
    translateY: Math.round(srcCenterY - vpCenterY),
    scale: Math.round(scale * 1000) / 1000,
  };
}

// ---------------------------------------------------------------------------
// Clipboard paste classification & deduplication
// ---------------------------------------------------------------------------

export interface PasteFileLike {
  name: string;
  size: number;
  type: string;
  lastModified?: number;
}

export interface PasteItemLike<F extends PasteFileLike = PasteFileLike> {
  kind: string;
  type: string;
  getAsFile(): F | null;
}

export interface PasteClipboardLike<F extends PasteFileLike = PasteFileLike> {
  items?: ArrayLike<PasteItemLike<F>>;
  files?: ArrayLike<F>;
  getData?(format: string): string;
}

export interface PasteClassification<F extends PasteFileLike = PasteFileLike> {
  imageFiles: F[];
  nonImageFiles: F[];
  hasPlainText: boolean;
  plainText: string;
  shouldPreventDefault: boolean;
}

function fileDedupSignature(file: PasteFileLike): string {
  const name = (file.name || "").trim().toLowerCase();
  const type = (file.type || "").trim().toLowerCase();
  const size = Number.isFinite(file.size) ? file.size : 0;
  const lastMod = typeof file.lastModified === "number" && Number.isFinite(file.lastModified)
    ? file.lastModified
    : -1;
  return `${name}|${size}|${type}|${lastMod}`;
}

function isImageCandidate(file: PasteFileLike): boolean {
  const type = (file.type || "").trim().toLowerCase();
  return type.startsWith("image/") || isAllowedAttachmentMimeType(type);
}

/**
 * Classifies a composer paste event while:
 * - Deduplicating files mirrored across `clipboardData.items` and `clipboardData.files`
 * - Preserving plain text when clipboard carries mixed text + non-image files
 * - Only preventing default when image(s) should be queued without dropping real text
 */
export function classifyClipboardPaste<F extends PasteFileLike = PasteFileLike>(
  clipboard: PasteClipboardLike<F> | null | undefined,
): PasteClassification<F> {
  if (!clipboard) {
    return {
      imageFiles: [],
      nonImageFiles: [],
      hasPlainText: false,
      plainText: "",
      shouldPreventDefault: false,
    };
  }

  const imageFiles: F[] = [];
  const nonImageFiles: F[] = [];
  const seen = new Set<string>();
  let hasTextItem = false;

  const pushFile = (file: F | null) => {
    if (!file) return;
    const sig = fileDedupSignature(file);
    if (seen.has(sig)) return;
    seen.add(sig);
    if (isImageCandidate(file)) {
      imageFiles.push(file);
    } else {
      nonImageFiles.push(file);
    }
  };

  if (clipboard.items) {
    for (let i = 0; i < clipboard.items.length; i += 1) {
      const item = clipboard.items[i];
      if (!item) continue;
      if (item.kind === "string" && item.type.toLowerCase() === "text/plain") {
        hasTextItem = true;
      } else if (item.kind === "file") {
        pushFile(item.getAsFile());
      }
    }
  }

  if (clipboard.files) {
    for (let i = 0; i < clipboard.files.length; i += 1) {
      const file = clipboard.files[i];
      if (file) pushFile(file);
    }
  }

  let plainText = "";
  if (typeof clipboard.getData === "function") {
    try {
      plainText = clipboard.getData("text/plain") ?? "";
    } catch {
      plainText = "";
    }
  }

  const trimmedText = plainText.trim();
  const hasPlainText = trimmedText.length > 0 || (hasTextItem && plainText.length > 0);

  // Some desktop file managers put the pasted image's filename in text/plain.
  // Treat that as image-only so we don't drop "photo.png" into the composer draft.
  const isFilenameOnlyEcho =
    imageFiles.length > 0 &&
    trimmedText.length > 0 &&
    imageFiles.every((f) => {
      const base = (f.name || "").trim();
      return base.length > 0 && (trimmedText === base || trimmedText.includes(base));
    }) &&
    trimmedText.replace(/\s+/g, "") ===
      imageFiles.map((f) => (f.name || "").trim()).join("");

  const shouldPreventDefault =
    imageFiles.length > 0 && (!hasPlainText || isFilenameOnlyEcho);

  return {
    imageFiles,
    nonImageFiles,
    hasPlainText,
    plainText,
    shouldPreventDefault,
  };
}

// ---------------------------------------------------------------------------
// Blank-area blur classification
// ---------------------------------------------------------------------------

export const BLANK_AREA_INTERACTIVE_SELECTOR = [
  "button",
  "a",
  "input",
  "textarea",
  "select",
  "label",
  "summary",
  "[contenteditable='true']",
  "[role='button']",
  "[role='link']",
  "[role='menuitem']",
  "[role='menu']",
  "[role='dialog']",
  "[role='treeitem']",
  "[data-quicklook-trigger='true']",
  ".chat-bubble",
  ".chat-sender",
  ".chat-attachment-card",
  ".chat-photo-stack",
  ".chat-attachment-grid",
  ".chat-composer-dock",
  ".chat-composer",
  ".chat-pending-strip",
  ".chat-intake-error",
  ".chat-scroll-to-bottom",
  ".image-gallery-backdrop",
  ".channel-context-menu",
  ".toolbar-more-menu",
  ".channel-row",
  ".participant-row",
  ".pane-search-wrap",
  ".live-stage",
].join(", ");

export interface BlankAreaTargetInput {
  isElement: boolean;
  matchesInteractiveSelector: boolean;
  hasActiveTextSelection: boolean;
  dragDistancePx?: number;
}

export function shouldBlurOnBlankAreaClick(input: BlankAreaTargetInput): boolean {
  if (!input.isElement) return false;
  if (input.matchesInteractiveSelector) return false;
  if (input.hasActiveTextSelection) return false;
  if (typeof input.dragDistancePx === "number" && input.dragDistancePx >= 5) {
    return false;
  }
  return true;
}

export function isBlankAreaDomTarget(target: EventTarget | null): boolean {
  if (typeof Element === "undefined" || !(target instanceof Element)) {
    return false;
  }
  return target.closest(BLANK_AREA_INTERACTIVE_SELECTOR) === null;
}
