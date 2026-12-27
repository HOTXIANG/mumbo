export type EmojiOnlyKind = "standard" | "single-large" | "multi-medium";

export const EMOJI_SINGLE_LARGE_PX = 56;
export const EMOJI_MULTI_MEDIUM_PX = 40;
export const EMOJI_VERTICAL_SPACING_PX = 2;

export interface EmojiOnlyClassifyOptions {
  isDeleted?: boolean;
  hasAttachments?: boolean;
  isFailed?: boolean;
}

const VS15_CODE_POINT = 0xfe0e;
const VS16_CODE_POINT = 0xfe0f;
const ZWJ_CODE_POINT = 0x200d;
const COMBINING_ENCLOSING_KEYCAP_CODE_POINT = 0x20e3;
const REGIONAL_INDICATOR_START = 0x1f1e6;
const REGIONAL_INDICATOR_END = 0x1f1ff;
const TAG_FLAG_START = 0x1f3f4;
const TAG_MIDDLE_START = 0xe0020;
const TAG_MIDDLE_END = 0xe007e;
const TAG_FLAG_END = 0xe007f;

const WHITESPACE_ONLY_RE = /^\s+$/u;
const ALL_WHITESPACE_RE = /\s+/gu;
const EMOJI_RE = /\p{Emoji}/u;
const EMOJI_PRESENTATION_RE = /\p{Emoji_Presentation}/u;
const EMOJI_MODIFIER_RE = /\p{Emoji_Modifier}/u;

/**
 * Pure Unicode-property regex fallback for runtimes without `Intl.Segmenter`.
 * Segments subdivision tag flags, regional indicator pairs, keycaps,
 * ZWJ/VS16/VS15/skin-tone emoji sequences, or single Unicode code points.
 */
const GRAPHEME_FALLBACK_RE =
  /\u{1F3F4}[\u{E0020}-\u{E007E}]+\u{E007F}|[\u{1F1E6}-\u{1F1FF}]{2}|[0-9#*]\uFE0F?\u20E3|\p{Extended_Pictographic}(?:[\uFE0E\uFE0F]|\p{Emoji_Modifier})*(?:\u200D\p{Extended_Pictographic}(?:[\uFE0E\uFE0F]|\p{Emoji_Modifier})*)*|[\s\S]/gu;

let cachedSegmenterCtor: typeof Intl.Segmenter | null = null;
let cachedSegmenter: Intl.Segmenter | null = null;

function getGraphemeSegmenter(): Intl.Segmenter | null {
  if (typeof Intl === "undefined" || typeof Intl.Segmenter !== "function") {
    return null;
  }
  if (cachedSegmenterCtor !== Intl.Segmenter || cachedSegmenter === null) {
    cachedSegmenterCtor = Intl.Segmenter;
    cachedSegmenter = new Intl.Segmenter(undefined, { granularity: "grapheme" });
  }
  return cachedSegmenter;
}

/**
 * Fallback grapheme cluster splitter used when `Intl.Segmenter` is unavailable.
 * Exported for unit-test parity checks against `Intl.Segmenter`.
 */
export function segmentGraphemesFallback(text: string): string[] {
  if (text.length === 0) {
    return [];
  }
  return text.match(GRAPHEME_FALLBACK_RE) ?? [];
}

function segmentGraphemes(text: string): string[] {
  if (text.length === 0) {
    return [];
  }
  const segmenter = getGraphemeSegmenter();
  if (segmenter) {
    const segments: string[] = [];
    for (const part of segmenter.segment(text)) {
      segments.push(part.segment);
    }
    return segments;
  }
  return segmentGraphemesFallback(text);
}

function isKeycapBase(codePoint: number): boolean {
  return (
    (codePoint >= 0x30 && codePoint <= 0x39) ||
    codePoint === 0x23 ||
    codePoint === 0x2a
  );
}

function isRegionalIndicator(codePoint: number): boolean {
  return (
    codePoint >= REGIONAL_INDICATOR_START && codePoint <= REGIONAL_INDICATOR_END
  );
}

function isTagMiddle(codePoint: number): boolean {
  return codePoint >= TAG_MIDDLE_START && codePoint <= TAG_MIDDLE_END;
}

function isValidEmojiCluster(cluster: string): boolean {
  const codePoints: number[] = [];
  for (const ch of cluster) {
    const cp = ch.codePointAt(0);
    if (cp !== undefined) {
      codePoints.push(cp);
    }
  }
  if (codePoints.length === 0) {
    return false;
  }

  // VS15 forces text presentation and disqualifies the cluster.
  if (codePoints.includes(VS15_CODE_POINT)) {
    return false;
  }

  // Keycap sequence: [0-9#*] + optional U+FE0F + U+20E3 (length 2 or 3).
  if (
    codePoints.length === 2 &&
    isKeycapBase(codePoints[0]) &&
    codePoints[1] === COMBINING_ENCLOSING_KEYCAP_CODE_POINT
  ) {
    return true;
  }
  if (
    codePoints.length === 3 &&
    isKeycapBase(codePoints[0]) &&
    codePoints[1] === VS16_CODE_POINT &&
    codePoints[2] === COMBINING_ENCLOSING_KEYCAP_CODE_POINT
  ) {
    return true;
  }

  // Regional indicator flag pair: exactly 2 code points in U+1F1E6..U+1F1FF.
  if (codePoints.some(isRegionalIndicator)) {
    return (
      codePoints.length === 2 &&
      isRegionalIndicator(codePoints[0]) &&
      isRegionalIndicator(codePoints[1])
    );
  }

  // Subdivision tag sequence flag: U+1F3F4 + 1+ U+E0020..U+E007E + U+E007F.
  if (
    codePoints.length >= 3 &&
    codePoints[0] === TAG_FLAG_START &&
    codePoints[codePoints.length - 1] === TAG_FLAG_END &&
    codePoints.slice(1, -1).every(isTagMiddle)
  ) {
    return true;
  }

  // General emoji cluster: require at least one emoji-presentation scalar or VS16,
  // at least one actual emoji scalar (rejecting lone VS16/ZWJ), and every scalar
  // must belong to the valid emoji component set.
  let hasEmojiPresentationOrVS16 = false;
  let hasEmojiScalar = false;

  for (const cp of codePoints) {
    const ch = String.fromCodePoint(cp);
    const isEmoji = EMOJI_RE.test(ch);
    const isEmojiPresentation = EMOJI_PRESENTATION_RE.test(ch);
    const isEmojiModifier = EMOJI_MODIFIER_RE.test(ch);
    const isComponent =
      isEmoji ||
      isEmojiPresentation ||
      isEmojiModifier ||
      cp === ZWJ_CODE_POINT ||
      cp === VS16_CODE_POINT;
    if (!isComponent) {
      return false;
    }
    if (isEmojiPresentation || cp === VS16_CODE_POINT) {
      hasEmojiPresentationOrVS16 = true;
    }
    if (isEmoji || isEmojiPresentation) {
      hasEmojiScalar = true;
    }
  }

  return hasEmojiPresentationOrVS16 && hasEmojiScalar;
}

/**
 * Classifies a chat message body into `"single-large"` (1 emoji, 56 px),
 * `"multi-medium"` (2-3 emoji, 40 px), or `"standard"` (bubble presentation).
 *
 * Parity with `clients/apple/Sources/MumboCore/EmojiOnlyMessageClassifier.swift`.
 */
export function classifyEmojiOnlyMessage(
  body: string,
  options?: EmojiOnlyClassifyOptions,
): EmojiOnlyKind {
  if (options?.isDeleted || options?.hasAttachments || options?.isFailed) {
    return "standard";
  }

  let emojiClusterCount = 0;
  for (const cluster of segmentGraphemes(body)) {
    if (WHITESPACE_ONLY_RE.test(cluster)) {
      continue;
    }
    if (!isValidEmojiCluster(cluster)) {
      return "standard";
    }
    emojiClusterCount += 1;
    if (emojiClusterCount >= 4) {
      return "standard";
    }
  }

  if (emojiClusterCount === 1) {
    return "single-large";
  }
  if (emojiClusterCount >= 2 && emojiClusterCount <= 3) {
    return "multi-medium";
  }
  return "standard";
}

/**
 * Strips outer and inter-emoji Unicode whitespace for bubbleless display only.
 * Never mutates stored `entry.body`, so Copy always preserves exact raw text.
 */
export function normalizeEmojiOnlyDisplay(body: string): string {
  return body.replace(ALL_WHITESPACE_RE, "");
}
