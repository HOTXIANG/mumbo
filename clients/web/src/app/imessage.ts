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
  hoverTimestampDelayMs: 80,
  hoverBubbleMaxWidthRatio: 0.9,
});

export const TYPING_UI_TOKENS = Object.freeze({
  miniAvatarSizePx: 18,
  miniAvatarOverlapPx: -4,
  miniAvatarRingWidthPx: 1.5,
  maxVisibleMiniAvatars: 3,
  heartbeatIntervalMs: 3000,
  idleTimeoutMs: 4000,
  defaultTtlMs: 6000,
  minTtlMs: 2000,
  maxTtlMs: 10000,
});

export interface TypingTarget {
  scope: "channel" | "direct";
  id: string;
}

export type TypingStopReason =
  | "send"
  | "empty"
  | "switch"
  | "blur"
  | "idle"
  | "disconnect";

export interface TypingComposerEmitterOptions {
  onEmit: (target: TypingTarget, isTyping: boolean) => void;
  heartbeatIntervalMs?: number;
  idleTimeoutMs?: number;
  nowMs?: () => number;
  setTimeoutFn?: (fn: () => void, delayMs: number) => unknown;
  clearTimeoutFn?: (handle: unknown) => void;
}

/**
 * Clock-injectable composer typing emitter:
 * - Immediate `true` on first non-empty edit for a target
 * - `3.0s` heartbeat while active (no per-keystroke flood)
 * - Immediate `false` on send, clearing to empty, channel/DM switch, blur,
 *   disconnect, or `4.0s` idle after the last edit (no duplicate stops)
 */
export class TypingComposerEmitter {
  private readonly onEmit: (target: TypingTarget, isTyping: boolean) => void;
  private readonly heartbeatIntervalMs: number;
  private readonly idleTimeoutMs: number;
  private readonly nowMs: () => number;
  private readonly setTimeoutFn: (fn: () => void, delayMs: number) => unknown;
  private readonly clearTimeoutFn: (handle: unknown) => void;

  private activeTarget: TypingTarget | null = null;
  private isActive = false;
  private lastEmitMs = 0;
  private heartbeatTimer: unknown = null;
  private idleTimer: unknown = null;

  constructor(options: TypingComposerEmitterOptions) {
    this.onEmit = options.onEmit;
    this.heartbeatIntervalMs = Math.max(
      1,
      options.heartbeatIntervalMs ?? TYPING_UI_TOKENS.heartbeatIntervalMs,
    );
    this.idleTimeoutMs = Math.max(
      1,
      options.idleTimeoutMs ?? TYPING_UI_TOKENS.idleTimeoutMs,
    );
    this.nowMs = options.nowMs ?? (() => Date.now());
    this.setTimeoutFn =
      options.setTimeoutFn ?? ((fn: () => void, delayMs: number) => setTimeout(fn, delayMs));
    this.clearTimeoutFn =
      options.clearTimeoutFn ??
      ((handle: unknown) => {
        clearTimeout(handle as ReturnType<typeof setTimeout>);
      });
  }

  getActiveTarget(): TypingTarget | null {
    return this.activeTarget ? { ...this.activeTarget } : null;
  }

  isTypingActive(): boolean {
    return this.isActive;
  }

  notifyChanged(text: string, target: TypingTarget | null): void {
    const trimmedId = target?.id.trim() ?? "";
    if (!target || !trimmedId) {
      this.stop("switch");
      return;
    }
    const normalized: TypingTarget = { scope: target.scope, id: trimmedId };
    if (text.trim().length === 0) {
      if (this.isActive && this.activeTarget) {
        const sameTarget =
          this.activeTarget.scope === normalized.scope &&
          this.activeTarget.id === normalized.id;
        this.stop(sameTarget ? "empty" : "switch");
      }
      return;
    }

    if (
      this.isActive &&
      this.activeTarget &&
      (this.activeTarget.scope !== normalized.scope ||
        this.activeTarget.id !== normalized.id)
    ) {
      this.stop("switch");
    }

    const now = this.nowMs();
    if (!this.isActive) {
      this.activeTarget = normalized;
      this.isActive = true;
      this.lastEmitMs = now;
      this.onEmit(normalized, true);
      this.scheduleHeartbeat();
    } else if (now - this.lastEmitMs >= this.heartbeatIntervalMs) {
      this.lastEmitMs = now;
      this.onEmit(normalized, true);
      this.scheduleHeartbeat();
    }
    this.scheduleIdle();
  }

  stop(_reason: TypingStopReason = "empty"): void {
    if (!this.isActive || !this.activeTarget) {
      this.clearTimers();
      return;
    }
    const prev = this.activeTarget;
    this.activeTarget = null;
    this.isActive = false;
    this.lastEmitMs = 0;
    this.clearTimers();
    this.onEmit(prev, false);
  }

  dispose(): void {
    this.activeTarget = null;
    this.isActive = false;
    this.lastEmitMs = 0;
    this.clearTimers();
  }

  private scheduleHeartbeat(): void {
    this.clearHeartbeatTimer();
    this.heartbeatTimer = this.setTimeoutFn(() => {
      this.heartbeatTimer = null;
      if (!this.isActive || !this.activeTarget) return;
      this.lastEmitMs = this.nowMs();
      this.onEmit(this.activeTarget, true);
      this.scheduleHeartbeat();
    }, this.heartbeatIntervalMs);
  }

  private scheduleIdle(): void {
    this.clearIdleTimer();
    this.idleTimer = this.setTimeoutFn(() => {
      this.idleTimer = null;
      this.stop("idle");
    }, this.idleTimeoutMs);
  }

  private clearHeartbeatTimer(): void {
    if (this.heartbeatTimer !== null) {
      this.clearTimeoutFn(this.heartbeatTimer);
      this.heartbeatTimer = null;
    }
  }

  private clearIdleTimer(): void {
    if (this.idleTimer !== null) {
      this.clearTimeoutFn(this.idleTimer);
      this.idleTimer = null;
    }
  }

  private clearTimers(): void {
    this.clearHeartbeatTimer();
    this.clearIdleTimer();
  }
}

/**
 * Slices typing participants to at most `maxVisible` (default `3`) mini-avatars
 * and computes the overflow count.
 */
export function sliceTypingAvatarStack<T>(
  participants: readonly T[],
  maxVisible: number = TYPING_UI_TOKENS.maxVisibleMiniAvatars,
): { visible: T[]; overflowCount: number } {
  const cap = Math.max(1, Math.floor(maxVisible));
  if (participants.length <= cap) {
    return { visible: [...participants], overflowCount: 0 };
  }
  return {
    visible: participants.slice(0, cap),
    overflowCount: participants.length - cap,
  };
}

/**
 * Formats a localized who-is-typing caption matching Apple
 * `IMessageTypingIndicatorBubble.localizedCaption`:
 * - ZH: `Alice 正在输入…` / `Alice、Bob 正在输入…` / `Alice、Bob 等 4 人正在输入…`
 * - EN: `Alice is typing…` / `Alice and Bob are typing…` / `Alice, Bob, and 2 more are typing…`
 */
export function formatTypingSummary(
  names: readonly string[],
  locale: string = "en",
): string {
  const cleaned = names
    .map((n) => n.trim())
    .filter((n) => n.length > 0);
  if (cleaned.length === 0) return "";

  const tag = (locale ?? "").trim().toLowerCase();
  const isZh = tag === "zh" || tag.startsWith("zh-") || tag.startsWith("zh_");

  if (cleaned.length === 1) {
    return isZh ? `${cleaned[0]} 正在输入…` : `${cleaned[0]} is typing…`;
  }
  if (cleaned.length === 2) {
    return isZh
      ? `${cleaned[0]}、${cleaned[1]} 正在输入…`
      : `${cleaned[0]} and ${cleaned[1]} are typing…`;
  }
  return isZh
    ? `${cleaned[0]}、${cleaned[1]} 等 ${cleaned.length} 人正在输入…`
    : `${cleaned[0]}, ${cleaned[1]}, and ${cleaned.length - 2} more are typing…`;
}

export const CHAT_HOVER_TIMESTAMP_DELAY_MS = IMESSAGE_BUBBLE_METRICS.hoverTimestampDelayMs;
export const CHAT_HOVER_BUBBLE_MAX_WIDTH_RATIO = IMESSAGE_BUBBLE_METRICS.hoverBubbleMaxWidthRatio;

export const SCROLL_EDGE_EPSILON_PX = 2;
export const SCROLL_EDGE_FADE_SPAN_PX = 36;

export const QUICK_LOOK_METRICS = Object.freeze({
  minWidthPx: 360,
  minHeightPx: 280,
  maxViewportFraction: 0.78,
  fallbackWidthPx: 640,
  fallbackHeightPx: 480,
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
  swipeAxisRatio: 0.9,
  timestampSwipeAxisRatio: 1.4,
  wheelFlipThresholdPx: 42,
  wheelFlipCooldownMs: 260,
  wheelFlipIdleResetMs: 180,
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
 * Tail placement for one message, matching Apple `MessagesView.messageRow`.
 * Attachments render above the body text, so the text bubble is always the
 * bottom element when present and owns the tail; an image only carries the
 * tail when the message has no body.
 */
export function resolveMessageTails(
  position: BubblePosition,
  hasBody: boolean,
): { showsTextTail: boolean; showsImageTail: boolean } {
  const showsTail = bubbleShowsTail(position);
  return {
    showsTextTail: showsTail,
    showsImageTail: !hasBody && showsTail,
  };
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
  if (Math.abs(dx) < Math.abs(dy) * IMESSAGE_PHOTO_STACK_METRICS.swipeAxisRatio) {
    return 0;
  }
  if (dx <= -thresholdPx) return 1;
  if (dx >= thresholdPx) return -1;
  return 0;
}

/**
 * Determines whether the Photo Stack drag gesture should engage based on the
 * unified axis ratio shared with `shouldCommitStackSwipe`.
 */
export function shouldEngageStackDrag(dx: number, dy: number, minDistancePx = 6): boolean {
  if (!Number.isFinite(dx) || !Number.isFinite(dy)) return false;
  return (
    Math.abs(dx) > minDistancePx &&
    Math.abs(dx) >= Math.abs(dy) * IMESSAGE_PHOTO_STACK_METRICS.swipeAxisRatio
  );
}

/**
 * After drag end/cancel, preserve the interaction lock whenever the pointer
 * remains hovered inside the Photo Stack so outer timeline swipes stay blocked.
 */
export function nextStackInteractionLockAfterDragEnd(isPointerHovered: boolean): boolean {
  return Boolean(isPointerHovered);
}

export interface WheelFlipAccumulatorState {
  accumulatedX: number;
  lastEventAtMs: number;
  lastFlipAtMs: number;
}

export const INITIAL_WHEEL_FLIP_STATE: Readonly<WheelFlipAccumulatorState> = Object.freeze({
  accumulatedX: 0,
  lastEventAtMs: 0,
  lastFlipAtMs: -Infinity,
});

export interface PhotoStackWheelFlipResult {
  state: WheelFlipAccumulatorState;
  step: -1 | 0 | 1;
  consumed: boolean;
}

/**
 * Pure horizontal trackpad/wheel card-flip reducer for `.chat-photo-stack`.
 * Accumulates horizontal-dominant deltas, enforces idle reset & direction reversal
 * reset, and emits at most 1 card step per cooldown window so a single flick flips
 * exactly 1 card smoothly.
 */
export function reducePhotoStackWheelFlip(
  state: WheelFlipAccumulatorState,
  input: {
    deltaX: number;
    deltaY: number;
    nowMs: number;
    thresholdPx?: number;
    cooldownMs?: number;
    idleResetMs?: number;
  },
): PhotoStackWheelFlipResult {
  const { deltaX, deltaY, nowMs } = input;
  const thresholdPx = input.thresholdPx ?? IMESSAGE_PHOTO_STACK_METRICS.wheelFlipThresholdPx;
  const cooldownMs = input.cooldownMs ?? IMESSAGE_PHOTO_STACK_METRICS.wheelFlipCooldownMs;
  const idleResetMs = input.idleResetMs ?? IMESSAGE_PHOTO_STACK_METRICS.wheelFlipIdleResetMs;

  if (!Number.isFinite(deltaX) || !Number.isFinite(deltaY) || !Number.isFinite(nowMs)) {
    return { state, step: 0, consumed: false };
  }
  if (Math.abs(deltaX) <= Math.abs(deltaY) || deltaX === 0) {
    return { state, step: 0, consumed: false };
  }

  // Always consume horizontal-dominant wheel events on the stack so the timeline doesn't scroll sideways.
  if (nowMs - state.lastFlipAtMs < cooldownMs) {
    return {
      state: {
        accumulatedX: 0,
        lastEventAtMs: nowMs,
        lastFlipAtMs: state.lastFlipAtMs,
      },
      step: 0,
      consumed: true,
    };
  }

  const idleExpired = state.lastEventAtMs > 0 && nowMs - state.lastEventAtMs > idleResetMs;
  const reversed = state.accumulatedX !== 0 && Math.sign(deltaX) !== Math.sign(state.accumulatedX);
  const baseAccum = idleExpired || reversed ? 0 : state.accumulatedX;
  const nextAccum = baseAccum + deltaX;

  if (Math.abs(nextAccum) >= thresholdPx) {
    return {
      state: {
        accumulatedX: 0,
        lastEventAtMs: nowMs,
        lastFlipAtMs: nowMs,
      },
      step: nextAccum > 0 ? 1 : -1,
      consumed: true,
    };
  }

  return {
    state: {
      accumulatedX: nextAccum,
      lastEventAtMs: nowMs,
      lastFlipAtMs: state.lastFlipAtMs,
    },
    step: 0,
    consumed: true,
  };
}

export function shouldTrackTimestampSwipe(
  dx: number,
  dy: number,
  isStackDragging: boolean,
  isPointerInsideStack = false,
): boolean {
  if (isStackDragging || isPointerInsideStack) return false;
  if (!Number.isFinite(dx) || !Number.isFinite(dy)) return false;
  return dx < 0 && Math.abs(dx) > Math.abs(dy) * IMESSAGE_PHOTO_STACK_METRICS.timestampSwipeAxisRatio;
}

/**
 * Start-point-latched swipe arbitration deconflicted from Photo Stack drags,
 * hovered Photo Stacks, and active text selection.
 */
export function shouldAllowTimelineSwipeStart(params: {
  isStackDragging: boolean;
  isStackInteractionLocked: boolean;
  startedInPhotoStack: boolean;
  hasActiveTextSelection: boolean;
}): boolean {
  if (params.isStackDragging) return false;
  if (params.isStackInteractionLocked) return false;
  if (params.startedInPhotoStack) return false;
  if (params.hasActiveTextSelection) return false;
  return true;
}

/**
 * Soft scroll-edge blur/fade opacity math (`#549` parity).
 * Strictly returns `0` at exact top (`scrollTop <= 2`) or bottom
 * (`scrollHeight - scrollTop - clientHeight <= 2`) and when `hasContent` is false.
 */
export function computeScrollEdgeOpacities(metrics: {
  scrollTop: number;
  scrollHeight: number;
  clientHeight: number;
  hasContent?: boolean;
  epsilonPx?: number;
  fadeSpanPx?: number;
}): { topEdgeOpacity: number; bottomEdgeOpacity: number; hasOverflow: boolean } {
  if (metrics.hasContent === false) {
    return { topEdgeOpacity: 0, bottomEdgeOpacity: 0, hasOverflow: false };
  }
  const { scrollTop, scrollHeight, clientHeight } = metrics;
  if (
    !Number.isFinite(scrollTop) ||
    !Number.isFinite(scrollHeight) ||
    !Number.isFinite(clientHeight) ||
    clientHeight <= 0
  ) {
    return { topEdgeOpacity: 0, bottomEdgeOpacity: 0, hasOverflow: false };
  }
  const epsilon = metrics.epsilonPx ?? SCROLL_EDGE_EPSILON_PX;
  const span = Math.max(1, metrics.fadeSpanPx ?? SCROLL_EDGE_FADE_SPAN_PX);
  const maxScroll = Math.max(0, scrollHeight - clientHeight);
  if (maxScroll <= epsilon) {
    return { topEdgeOpacity: 0, bottomEdgeOpacity: 0, hasOverflow: false };
  }

  const topDist = Math.max(0, scrollTop);
  const bottomDist = Math.max(0, maxScroll - topDist);
  const round3 = (n: number) => Math.round(n * 1000) / 1000;

  const topEdgeOpacity =
    topDist <= epsilon ? 0 : round3(Math.min(1, (topDist - epsilon) / span));
  const bottomEdgeOpacity =
    bottomDist <= epsilon ? 0 : round3(Math.min(1, (bottomDist - epsilon) / span));

  return {
    topEdgeOpacity,
    bottomEdgeOpacity,
    hasOverflow: true,
  };
}

/**
 * Samples the bottom corner `min(16, width) × min(16, height)` RGBA patch
 * (matching Apple's `MumboImageCornerColorSampler`) and splits it into top/bottom
 * halves for vertical single-image bubble tail gradient fill.
 */
export function sampleCornerPatchGradient(
  pixels: ArrayLike<number>,
  width: number,
  height: number,
  options: { isSelf?: boolean; rtl?: boolean } = {},
): { topColor: string; bottomColor: string } | null {
  if (
    !Number.isFinite(width) ||
    !Number.isFinite(height) ||
    width <= 0 ||
    height <= 0
  ) {
    return null;
  }
  const w = Math.floor(width);
  const h = Math.floor(height);
  if (pixels.length < w * h * 4) return null;

  const patchW = Math.min(16, w);
  const patchH = Math.min(16, h);
  const isSelf = options.isSelf ?? false;
  const rtl = options.rtl ?? false;
  const onRightEdge = rtl ? !isSelf : isSelf;
  const startX = onRightEdge ? w - patchW : 0;
  const startY = h - patchH;
  const splitY = Math.max(1, Math.floor(patchH / 2));

  let topR = 0;
  let topG = 0;
  let topB = 0;
  let topCount = 0;
  let botR = 0;
  let botG = 0;
  let botB = 0;
  let botCount = 0;

  for (let py = 0; py < patchH; py += 1) {
    const y = startY + py;
    for (let px = 0; px < patchW; px += 1) {
      const x = startX + px;
      const idx = (y * w + x) * 4;
      const a = pixels[idx + 3] ?? 0;
      if (a < 16) continue;
      const r = pixels[idx] ?? 0;
      const g = pixels[idx + 1] ?? 0;
      const b = pixels[idx + 2] ?? 0;
      if (py < splitY) {
        topR += r;
        topG += g;
        topB += b;
        topCount += 1;
      } else {
        botR += r;
        botG += g;
        botB += b;
        botCount += 1;
      }
    }
  }

  if (topCount === 0 && botCount === 0) return null;
  const top = topCount > 0
    ? [Math.round(topR / topCount), Math.round(topG / topCount), Math.round(topB / topCount)]
    : [Math.round(botR / botCount), Math.round(botG / botCount), Math.round(botB / botCount)];
  const bot = botCount > 0
    ? [Math.round(botR / botCount), Math.round(botG / botCount), Math.round(botB / botCount)]
    : top;

  return {
    topColor: `rgb(${top[0]}, ${top[1]}, ${top[2]})`,
    bottomColor: `rgb(${bot[0]}, ${bot[1]}, ${bot[2]})`,
  };
}

export function clampContextMenuPosition(
  x: number,
  y: number,
  menuWidth: number,
  menuHeight: number,
  viewportWidth: number,
  viewportHeight: number,
  margin = 8,
): { left: number; top: number } {
  const safeVw = Number.isFinite(viewportWidth) && viewportWidth > 0 ? viewportWidth : 1024;
  const safeVh = Number.isFinite(viewportHeight) && viewportHeight > 0 ? viewportHeight : 768;
  const maxLeft = Math.max(margin, safeVw - menuWidth - margin);
  const maxTop = Math.max(margin, safeVh - menuHeight - margin);
  return {
    left: Math.round(Math.max(margin, Math.min(maxLeft, Number.isFinite(x) ? x : margin))),
    top: Math.round(Math.max(margin, Math.min(maxTop, Number.isFinite(y) ? y : margin))),
  };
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

export interface ThumbnailFrameResult {
  rect: RectLike;
  fillsBounds: boolean;
}

export interface ThumbnailFrameRegistry {
  setResolver: (
    attachmentId: string,
    owner: object,
    options: {
      fillsBounds: boolean;
      resolver: () => RectLike | null;
      isFallback?: boolean;
    },
  ) => void;
  unregisterOwner: (owner: object) => void;
  resolve: (attachmentId: string) => ThumbnailFrameResult | null;
}

interface ThumbnailFrameEntry {
  owner: object;
  fillsBounds: boolean;
  resolver: () => RectLike | null;
}

export function isValidThumbnailRect(rect: RectLike | null | undefined): rect is RectLike {
  return Boolean(
    rect &&
      Number.isFinite(rect.left) &&
      Number.isFinite(rect.top) &&
      Number.isFinite(rect.width) &&
      Number.isFinite(rect.height) &&
      rect.width > 1 &&
      rect.height > 1,
  );
}

/**
 * Intersects a thumbnail rect with the visible scroll-container/window viewport.
 * Returns `null` when the rect is invalid or completely scrolled out of view.
 */
export function clipRectToViewport(
  rect: RectLike | null | undefined,
  viewportRect: RectLike | null | undefined,
): RectLike | null {
  if (!isValidThumbnailRect(rect)) return null;
  if (!viewportRect) return rect;
  if (!isValidThumbnailRect(viewportRect)) return null;

  const left = Math.max(rect.left, viewportRect.left);
  const top = Math.max(rect.top, viewportRect.top);
  const right = Math.min(rect.left + rect.width, viewportRect.left + viewportRect.width);
  const bottom = Math.min(rect.top + rect.height, viewportRect.top + viewportRect.height);
  const width = right - left;
  const height = bottom - top;
  if (width <= 1 || height <= 1) return null;
  return { left, top, width, height };
}

/**
 * Owner-scoped live thumbnail frame registry (matching Apple's
 * `MumboQuickLookFrameStore`). Individual mounted image/stack views unregister
 * themselves by owner token on unmount so channel switches never wipe newly
 * mounted target-channel refs.
 */
export function createThumbnailFrameRegistry(
  options: { getViewportRect?: () => RectLike | null } = {},
): ThumbnailFrameRegistry {
  const primaryById = new Map<string, ThumbnailFrameEntry[]>();
  const fallbackById = new Map<string, ThumbnailFrameEntry[]>();

  const setEntry = (
    map: Map<string, ThumbnailFrameEntry[]>,
    attachmentId: string,
    owner: object,
    fillsBounds: boolean,
    resolver: () => RectLike | null,
  ) => {
    const existing = map.get(attachmentId) ?? [];
    const next = existing.filter((entry) => entry.owner !== owner);
    next.push({ owner, fillsBounds, resolver });
    map.set(attachmentId, next);
  };

  const removeOwnerFromMap = (map: Map<string, ThumbnailFrameEntry[]>, owner: object) => {
    for (const [id, entries] of map.entries()) {
      const next = entries.filter((entry) => entry.owner !== owner);
      if (next.length === 0) {
        map.delete(id);
      } else if (next.length !== entries.length) {
        map.set(id, next);
      }
    }
  };

  const resolveFromList = (
    entries: ThumbnailFrameEntry[] | undefined,
    viewportRect: RectLike | null,
  ): ThumbnailFrameResult | null => {
    if (!entries || entries.length === 0) return null;
    for (let i = entries.length - 1; i >= 0; i -= 1) {
      const entry = entries[i];
      const clipped = clipRectToViewport(entry.resolver(), viewportRect);
      if (clipped) {
        return { rect: clipped, fillsBounds: entry.fillsBounds };
      }
    }
    return null;
  };

  return {
    setResolver(attachmentId, owner, entryOptions) {
      if (!attachmentId) return;
      const targetMap = entryOptions.isFallback ? fallbackById : primaryById;
      setEntry(targetMap, attachmentId, owner, entryOptions.fillsBounds, entryOptions.resolver);
    },
    unregisterOwner(owner) {
      removeOwnerFromMap(primaryById, owner);
      removeOwnerFromMap(fallbackById, owner);
    },
    resolve(attachmentId) {
      if (!attachmentId) return null;
      const viewportRect = options.getViewportRect ? options.getViewportRect() : null;
      const primary = resolveFromList(primaryById.get(attachmentId), viewportRect);
      if (primary) return primary;
      return resolveFromList(fallbackById.get(attachmentId), viewportRect);
    },
  };
}

export interface QuickLookMorphOrigin {
  translateX: number;
  translateY: number;
  scale: number;
}

export interface QuickLookMorphOriginOptions {
  /** `true` for `object-cover` stack/grid tiles; `false` for `object-contain` single images. */
  fillsBounds?: boolean;
  /** Target preview frame size in CSS px; falls back to viewport * maxViewportFraction. */
  targetFrame?: { width: number; height: number } | null;
  /** Exact resting rect of the preview image in viewport coordinates. */
  target?: RectLike | null;
}

/**
 * Computes the proportional Quick Look preview frame bounds clamped to
 * `[360×280, floor(viewport * 0.78)]`, matching Apple `MacQuickLookPanelController`.
 * Preserves aspect ratio and never upscales past 1× unless below minimum bounds.
 */
export function computeQuickLookFrameSize(
  naturalWidth: number | null | undefined,
  naturalHeight: number | null | undefined,
  viewportWidth: number,
  viewportHeight: number,
): { width: number; height: number } {
  const safeVw = Number.isFinite(viewportWidth) && viewportWidth > 0 ? viewportWidth : 1280;
  const safeVh = Number.isFinite(viewportHeight) && viewportHeight > 0 ? viewportHeight : 800;
  const maxW = Math.max(1, Math.floor(safeVw * QUICK_LOOK_METRICS.maxViewportFraction));
  const maxH = Math.max(1, Math.floor(safeVh * QUICK_LOOK_METRICS.maxViewportFraction));
  const effMinW = Math.min(QUICK_LOOK_METRICS.minWidthPx, maxW);
  const effMinH = Math.min(QUICK_LOOK_METRICS.minHeightPx, maxH);

  if (
    typeof naturalWidth !== "number" ||
    typeof naturalHeight !== "number" ||
    !Number.isFinite(naturalWidth) ||
    !Number.isFinite(naturalHeight) ||
    naturalWidth <= 0 ||
    naturalHeight <= 0
  ) {
    return {
      width: Math.max(effMinW, Math.min(QUICK_LOOK_METRICS.fallbackWidthPx, maxW)),
      height: Math.max(effMinH, Math.min(QUICK_LOOK_METRICS.fallbackHeightPx, maxH)),
    };
  }

  const nw = naturalWidth;
  const nh = naturalHeight;
  const fitScale = Math.min(1.0, maxW / nw, maxH / nh);
  let width = Math.round(nw * fitScale);
  let height = Math.round(nh * fitScale);

  if (width < effMinW || height < effMinH) {
    const targetUpScale = Math.max(effMinW / nw, effMinH / nh);
    const maxAllowedScale = Math.min(maxW / nw, maxH / nh);
    const scale = Math.min(targetUpScale, maxAllowedScale);
    width = Math.round(nw * scale);
    height = Math.round(nh * scale);
  }

  return {
    width: Math.max(effMinW, Math.min(maxW, width)),
    height: Math.max(effMinH, Math.min(maxH, height)),
  };
}

/**
 * Size at which an image is drawn inside the Quick Look frame: 100% scale,
 * shrunk proportionally only when it exceeds the frame. Falls back to the whole
 * frame while the natural size is unknown.
 */
export function computeQuickLookContentSize(
  naturalWidth: number | null | undefined,
  naturalHeight: number | null | undefined,
  frame: { width: number; height: number },
): { width: number; height: number } {
  if (!naturalWidth || !naturalHeight || !(naturalWidth > 0) || !(naturalHeight > 0)) {
    return { width: frame.width, height: frame.height };
  }
  const scale = Math.min(1, frame.width / naturalWidth, frame.height / naturalHeight);
  return { width: naturalWidth * scale, height: naturalHeight * scale };
}

/**
 * Transform that places the Quick Look image over the clicked thumbnail.
 * With `target` (the image's resting rect, passed directly or via options)
 * the result lands exactly on `sourceRect`; without it the scale is
 * approximated from `targetFrame` or the viewport.
 */
export function computeQuickLookMorphOrigin(
  sourceRect: RectLike | null | undefined,
  viewport: { width: number; height: number },
  targetOrOptions?: RectLike | QuickLookMorphOriginOptions | null,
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
  const directTarget =
    targetOrOptions && "left" in targetOrOptions ? targetOrOptions : null;
  const options =
    targetOrOptions && !("left" in targetOrOptions) ? targetOrOptions : undefined;
  const target = directTarget ?? options?.target ?? null;
  const srcCenterX = sourceRect.left + sourceRect.width / 2;
  const srcCenterY = sourceRect.top + sourceRect.height / 2;
  if (target && target.width > 0 && target.height > 0) {
    const ratioW = sourceRect.width / target.width;
    const ratioH = sourceRect.height / target.height;
    return {
      translateX: srcCenterX - (target.left + target.width / 2),
      translateY: srcCenterY - (target.top + target.height / 2),
      scale: options?.fillsBounds ? Math.max(ratioW, ratioH) : Math.min(ratioW, ratioH),
    };
  }
  const vpCenterX = viewport.width / 2;
  const vpCenterY = viewport.height / 2;
  const hasTarget =
    options?.targetFrame &&
    Number.isFinite(options.targetFrame.width) &&
    Number.isFinite(options.targetFrame.height) &&
    options.targetFrame.width > 0 &&
    options.targetFrame.height > 0;
  const refW = hasTarget
    ? options.targetFrame!.width
    : Math.max(1, viewport.width * QUICK_LOOK_METRICS.maxViewportFraction);
  const refH = hasTarget
    ? options.targetFrame!.height
    : Math.max(1, viewport.height * QUICK_LOOK_METRICS.maxViewportFraction);
  const ratioW = sourceRect.width / refW;
  const ratioH = sourceRect.height / refH;
  const rawScale = options?.fillsBounds
    ? Math.max(ratioW, ratioH)
    : Math.min(ratioW, ratioH);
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

// ---------------------------------------------------------------------------
// Message bubble copy action & selection scoping (#866 / Apple #863 parity)
// ---------------------------------------------------------------------------

export type MessageCopyActionKind = "copy_message" | "copy_selected_text" | "none";

export interface MessageCopyLabels {
  copyMenuItem: string;
  copySelectedMenuItem: string;
}

export function getMessageCopyLabels(locale: string = "en"): MessageCopyLabels {
  const tag = (locale ?? "").trim().toLowerCase();
  const isZh = tag === "zh" || tag.startsWith("zh-") || tag.startsWith("zh_");
  if (isZh) {
    return {
      copyMenuItem: "复制",
      copySelectedMenuItem: "复制所选文本",
    };
  }
  return {
    copyMenuItem: "Copy",
    copySelectedMenuItem: "Copy Selected Text",
  };
}

export interface BubbleNodeLike {
  contains(node: unknown): boolean;
}

export interface BubbleRangeLike {
  startContainer?: unknown;
  endContainer?: unknown;
  intersectsNode?(node: unknown): boolean;
}

export interface BubbleSelectionLike {
  isCollapsed: boolean;
  anchorNode: unknown;
  focusNode: unknown;
  rangeCount?: number;
  getRangeAt?(index: number): BubbleRangeLike;
  toString(): string;
}

/**
 * Extracts selected text strictly scoped within `bubbleEl` without altering
 * or clearing the DOM selection. Rejects collapsed, empty, out-of-bubble,
 * and cross-bubble selections so unrelated text never leaks into
 * "Copy Selected Text".
 */
export function extractBubbleSelectedText(
  selection: BubbleSelectionLike | null | undefined,
  bubbleEl: BubbleNodeLike | null | undefined,
): string {
  if (!selection || !bubbleEl || selection.isCollapsed) return "";
  const text = selection.toString();
  if (text.length === 0) return "";

  if (selection.anchorNode != null && !bubbleEl.contains(selection.anchorNode)) {
    return "";
  }
  if (selection.focusNode != null && !bubbleEl.contains(selection.focusNode)) {
    return "";
  }

  const hasAnchorAndFocus =
    selection.anchorNode != null && selection.focusNode != null;

  if (typeof selection.rangeCount === "number" && selection.rangeCount <= 0) {
    return "";
  }

  let hasVerifiedRangeEndpoints = false;
  if (
    typeof selection.rangeCount === "number" &&
    selection.rangeCount > 0 &&
    typeof selection.getRangeAt === "function"
  ) {
    hasVerifiedRangeEndpoints = true;
    for (let i = 0; i < selection.rangeCount; i += 1) {
      let range: BubbleRangeLike | null | undefined;
      try {
        range = selection.getRangeAt(i);
      } catch {
        return "";
      }
      if (!range) return "";
      if (typeof range.intersectsNode === "function") {
        let intersects = false;
        try {
          intersects = range.intersectsNode(bubbleEl);
        } catch {
          return "";
        }
        if (!intersects) return "";
      }
      if (range.startContainer != null && !bubbleEl.contains(range.startContainer)) {
        return "";
      }
      if (range.endContainer != null && !bubbleEl.contains(range.endContainer)) {
        return "";
      }
      if (range.startContainer == null || range.endContainer == null) {
        hasVerifiedRangeEndpoints = false;
      }
    }
  }

  if (!hasAnchorAndFocus && !hasVerifiedRangeEndpoints) {
    return "";
  }
  return text;
}

/**
 * Resolves the effective in-bubble selection when executing the context-menu
 * copy action: prefers the live in-bubble selection if present, refuses to
 * fall back to a stale snapshot when a non-collapsed foreign/cross-bubble
 * selection exists, and falls back to the open-time snapshot only when the
 * selection collapsed during button activation.
 */
export function resolveEffectiveBubbleSelectedText(
  selection: BubbleSelectionLike | null | undefined,
  bubbleEl: BubbleNodeLike | null | undefined,
  snapshotSelectedText: string,
): string {
  const liveSelectedText = bubbleEl
    ? extractBubbleSelectedText(selection, bubbleEl)
    : "";
  if (liveSelectedText.length > 0) {
    return liveSelectedText;
  }
  const hasActiveForeignSelection = Boolean(
    selection &&
      !selection.isCollapsed &&
      (typeof selection.rangeCount !== "number" || selection.rangeCount > 0),
  );
  if (hasActiveForeignSelection) {
    return "";
  }
  return snapshotSelectedText;
}

export interface ResolveMessageCopyActionInput {
  body: string;
  deletedAt?: string | null;
  selectedText?: string | null;
  locale?: string;
}

export interface MessageCopyAction {
  kind: MessageCopyActionKind;
  label: string;
  text: string;
}

export function resolveMessageCopyAction(
  input: ResolveMessageCopyActionInput,
): MessageCopyAction {
  if (input.deletedAt || input.body.length === 0) {
    return { kind: "none", label: "", text: "" };
  }
  const labels = getMessageCopyLabels(input.locale);
  const selected = input.selectedText ?? "";
  if (selected.length > 0) {
    return {
      kind: "copy_selected_text",
      label: labels.copySelectedMenuItem,
      text: selected,
    };
  }
  return {
    kind: "copy_message",
    label: labels.copyMenuItem,
    text: input.body,
  };
}
