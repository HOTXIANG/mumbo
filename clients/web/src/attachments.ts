/**
 * Zero-dependency image attachment validation, filename sanitization, compression
 * planning, bounded LRU object-URL cache, and gallery navigation math for Mumbo Web.
 *
 * Compatible with TypeScript `strict: true` + `verbatimModuleSyntax: true`
 * and Node 22+/24+ native type stripping.
 */

export type AttachmentVariant = "original" | "thumb" | "live_video";

export type AllowedAttachmentMimeType =
  | "image/png"
  | "image/jpeg"
  | "image/webp"
  | "image/gif";

export type AllowedLiveVideoMimeType = "video/mp4" | "video/quicktime";

export const ALLOWED_LIVE_VIDEO_MIME_TYPES: readonly AllowedLiveVideoMimeType[] = Object.freeze([
  "video/mp4",
  "video/quicktime",
] as const);

export const MAX_LIVE_VIDEO_BYTES = 15 * 1024 * 1024;
export const MAX_LIVE_VIDEO_DURATION_MS = 6000;

/** Mirrors `AttachmentResponse` in protocol/openapi.yaml 1:1. */
export interface Attachment {
  id: string;
  mime_type: AllowedAttachmentMimeType | string;
  width: number;
  height: number;
  size_bytes: number;
  url: string;
  thumb_url: string;
  encrypted?: boolean;
  is_hdr?: boolean;
  hdr_format?: string;
  media_kind?: "image" | "live_photo" | string;
  live_video_mime_type?: string;
  live_video_size_bytes?: number;
  live_video_etag?: string;
  live_video_duration_ms?: number;
  live_video_url?: string;
  created_at: string;
  expires_at?: string;
}

export interface AttachmentUploadLimits {
  readonly maxUploadBytes: number;
  readonly maxImageDimension: number;
  readonly defaultJpegQuality: number;
  readonly maxAttachmentsPerMessage: number;
  readonly allowedMimeTypes: readonly AllowedAttachmentMimeType[];
}

export const ATTACHMENT_ID_PATTERN = /^att_[0-9a-f]{32}$/;

export const ATTACHMENT_UPLOAD_LIMITS: AttachmentUploadLimits = Object.freeze({
  maxUploadBytes: 10 * 1024 * 1024,
  maxImageDimension: 2048,
  defaultJpegQuality: 0.82,
  maxAttachmentsPerMessage: 10,
  allowedMimeTypes: Object.freeze([
    "image/png",
    "image/jpeg",
    "image/webp",
    "image/gif",
  ] as const),
});

export type AttachmentDownloadResult =
  | {
      status: "ok";
      attachmentId: string;
      variant: AttachmentVariant;
      data: ArrayBuffer;
      blob?: Blob;
      mimeType: string;
      eTag: string | null;
      isPartial?: boolean;
      contentRange?: string | null;
    }
  | {
      status: "not_modified";
      attachmentId: string;
      variant: AttachmentVariant;
      eTag: string | null;
    };

/** Mirrors `CreateMessageRequest` in protocol/openapi.yaml 1:1. */
export interface SendChannelMessageRequest {
  client_msg_id: string;
  sender_identity?: string;
  sender_display_name?: string;
  body?: string;
  format?: "plain" | "markdown";
  reply_to_id?: string;
  attachment_ids?: string[];
  mention_identities?: string[];
  mention_all?: boolean;
}

/** Mirrors `UpdateMessageRequest` in protocol/openapi.yaml 1:1. */
export interface UpdateMessageRequest {
  body: string;
  format?: "plain" | "markdown";
  mention_identities?: string[];
  mention_all?: boolean;
}

/** Mirrors `ReactionSummary` in protocol/openapi.yaml 1:1. */
export interface ReactionSummary {
  emoji: string;
  count: number;
  reacted_by_me: boolean;
}

/** Mirrors `MessageReactionResponse` in protocol/openapi.yaml 1:1. */
export interface MessageReactionResponse {
  message_id: string;
  scope: "channel" | "direct";
  channel_id?: string;
  emoji: string;
  count: number;
  action: "added" | "removed";
  changed: boolean;
  reactions: ReactionSummary[];
}

/** Mirrors `MessageReactionsUpdatedPayload` in protocol/openapi.yaml 1:1. */
export interface MessageReactionsUpdatedPayload {
  message_id: string;
  scope: "channel" | "direct";
  channel_id?: string;
  peer_identity?: string;
  emoji: string;
  count: number;
  actor: string;
  action: "added" | "removed";
  updated_at: string;
}

/** Mirrors `Message` in protocol/openapi.yaml 1:1. */
export interface ChannelMessageDTO {
  id: string;
  seq: number;
  client_msg_id: string;
  scope: string;
  channel_id?: string;
  sender_identity: string;
  sender_display_name?: string;
  recipient_identity?: string;
  body: string;
  format: "plain" | "markdown";
  reply_to_id?: string;
  tree_root_id?: string;
  attachment_ids?: string[];
  mention_identities?: string[];
  mention_all?: boolean;
  created_at: string;
  edited_at?: string;
  deleted_at?: string;
  reactions?: ReactionSummary[];
}

/** Mirrors `MessageMutationResponse` in protocol/openapi.yaml 1:1. */
export interface MessageMutationResponse {
  message: ChannelMessageDTO;
  deduplicated: boolean;
}

/** Mirrors `MessageDeleteResponse` in protocol/openapi.yaml 1:1. */
export interface MessageDeleteResponse {
  message: ChannelMessageDTO;
  already_deleted: boolean;
}

/** Canonical quick-reaction emojis matching Apple `MumboReactionPolicy.quickEmojis`. */
export const QUICK_REACTION_EMOJIS = Object.freeze([
  "👍",
  "❤️",
  "😂",
  "🎉",
  "😮",
  "😢",
] as const);

export const MAX_REACTIONS_PER_MESSAGE = 20;
export const MAX_REACTION_EMOJI_BYTES = 64;

const REACTION_CONTROL_OR_SPACE_RE = /[\s\u0000-\u001F\u007F]/;
const REACTION_EMOJI_CHAR_RE = /\p{Extended_Pictographic}|\p{Emoji_Presentation}|[0-9#*]\uFE0F?\u20E3|[\u{1F1E6}-\u{1F1FF}]{2}/u;
const REACTION_GRAPHEME_FALLBACK_RE =
  /\u{1F3F4}[\u{E0020}-\u{E007E}]+\u{E007F}|[\u{1F1E6}-\u{1F1FF}]{2}|[0-9#*]\uFE0F?\u20E3|\p{Extended_Pictographic}(?:[\uFE0E\uFE0F]|\p{Emoji_Modifier})*(?:\u200D\p{Extended_Pictographic}(?:[\uFE0E\uFE0F]|\p{Emoji_Modifier})*)*|[\s\S]/gu;
const reactionTextEncoder = typeof TextEncoder !== "undefined" ? new TextEncoder() : null;

/**
 * Validates that `raw` is a single Unicode emoji grapheme sequence within the
 * 64-byte UTF-8 protocol cap (`protocol/openapi.yaml`).
 */
export function isValidReactionEmoji(raw: string): boolean {
  if (typeof raw !== "string") return false;
  const trimmed = raw.trim();
  if (!trimmed || REACTION_CONTROL_OR_SPACE_RE.test(trimmed)) return false;
  const byteLen = reactionTextEncoder
    ? reactionTextEncoder.encode(trimmed).byteLength
    : Buffer.byteLength(trimmed, "utf8");
  if (byteLen < 1 || byteLen > MAX_REACTION_EMOJI_BYTES) return false;
  if (!REACTION_EMOJI_CHAR_RE.test(trimmed)) return false;

  if (typeof Intl !== "undefined" && typeof Intl.Segmenter === "function") {
    const seg = new Intl.Segmenter("en", { granularity: "grapheme" });
    let count = 0;
    for (const _ of seg.segment(trimmed)) {
      count += 1;
      if (count > 1) return false;
    }
    return count === 1;
  }

  const parts = trimmed.match(REACTION_GRAPHEME_FALLBACK_RE) ?? [];
  return parts.length === 1;
}

/**
 * Validates and normalizes `ReactionSummary[]` from server responses or SSE events.
 */
export function sanitizeReactionSummaries(
  raw: unknown,
  maxCount: number = MAX_REACTIONS_PER_MESSAGE,
): ReactionSummary[] {
  if (!Array.isArray(raw) || maxCount <= 0) return [];
  const seen = new Set<string>();
  const out: ReactionSummary[] = [];
  for (const item of raw) {
    if (!item || typeof item !== "object" || Array.isArray(item)) continue;
    const obj = item as Record<string, unknown>;
    const emoji = typeof obj.emoji === "string" ? obj.emoji.trim() : "";
    if (!emoji || seen.has(emoji) || !isValidReactionEmoji(emoji)) continue;
    const count =
      typeof obj.count === "number" && Number.isFinite(obj.count) ? Math.floor(obj.count) : 0;
    if (count < 1) continue;
    seen.add(emoji);
    out.push({
      emoji,
      count,
      reacted_by_me: obj.reacted_by_me === true,
    });
    if (out.length >= maxCount) break;
  }
  return out;
}

export const DEFAULT_ATTACHMENT_CACHE_MAX_BYTES = 64 * 1024 * 1024;
export const DEFAULT_ATTACHMENT_CACHE_MAX_ENTRIES = 128;
export const GALLERY_MIN_ZOOM = 1.0;
export const GALLERY_MAX_ZOOM = 4.0;
export const GALLERY_ZOOM_STEP = 0.25;
export const MAX_MENTION_IDENTITIES = 50;
export const MAX_MENTION_IDENTITY_LENGTH = 128;

const MENTION_CONTROL_CHAR_RE = /[\u0000-\u001F\u007F]/;

/**
 * Normalizes optional structured `@user` mention identities per `protocol/openapi.yaml`:
 * trims entries, rejects empty/control/overlength (>128 UTF-16 code units),
 * deduplicates preserving insertion order, and caps at 50 entries.
 */
export function sanitizeMentionIdentities(
  raw: readonly unknown[] | null | undefined,
  maxCount: number = MAX_MENTION_IDENTITIES,
): string[] {
  if (!Array.isArray(raw) || maxCount <= 0) return [];
  const seen = new Set<string>();
  const out: string[] = [];
  for (const item of raw) {
    if (typeof item !== "string") continue;
    const trimmed = item.trim();
    if (!trimmed) continue;
    if (MENTION_CONTROL_CHAR_RE.test(trimmed)) continue;
    if (Array.from(trimmed).length > MAX_MENTION_IDENTITY_LENGTH) continue;
    if (seen.has(trimmed)) continue;
    seen.add(trimmed);
    out.push(trimmed);
    if (out.length >= maxCount) break;
  }
  return out;
}

export function isValidAttachmentId(id: string): boolean {
  return typeof id === "string" && ATTACHMENT_ID_PATTERN.test(id);
}

/**
 * Filters, deduplicates (preserving order), and caps attachment IDs at `maxCount`.
 */
export function validateAttachmentIds(
  ids: readonly string[] | null | undefined,
  maxCount: number = ATTACHMENT_UPLOAD_LIMITS.maxAttachmentsPerMessage,
): string[] {
  if (!Array.isArray(ids) || maxCount <= 0) return [];
  const seen = new Set<string>();
  const out: string[] = [];
  for (const raw of ids) {
    if (typeof raw !== "string" || !ATTACHMENT_ID_PATTERN.test(raw)) continue;
    if (seen.has(raw)) continue;
    seen.add(raw);
    out.push(raw);
    if (out.length >= maxCount) break;
  }
  return out;
}

export function normalizeMimeType(mimeType: string): string {
  const base = mimeType.split(";", 1)[0] ?? "";
  return base.trim().toLowerCase();
}

export function isAllowedAttachmentMimeType(
  mimeType: string,
  allowed: readonly string[] = ATTACHMENT_UPLOAD_LIMITS.allowedMimeTypes,
): mimeType is AllowedAttachmentMimeType {
  const normalized = normalizeMimeType(mimeType);
  return allowed.includes(normalized);
}

export function isAllowedLiveVideoMimeType(
  mimeType: string,
): mimeType is AllowedLiveVideoMimeType {
  const normalized = normalizeMimeType(mimeType);
  return (ALLOWED_LIVE_VIDEO_MIME_TYPES as readonly string[]).includes(normalized);
}

export function isHdrAttachment(attachment?: Partial<Attachment> | null): boolean {
  return Boolean(attachment && attachment.encrypted !== true && attachment.is_hdr === true);
}

export function isLivePhotoAttachment(attachment?: Partial<Attachment> | null): boolean {
  if (!attachment || attachment.encrypted === true || attachment.media_kind !== "live_photo") {
    return false;
  }
  if (
    typeof attachment.live_video_mime_type === "string" &&
    attachment.live_video_mime_type.trim().length > 0 &&
    !isAllowedLiveVideoMimeType(attachment.live_video_mime_type)
  ) {
    return false;
  }
  return true;
}

export interface LivePhotoAudioPolicyInput {
  isVoiceCallActive: boolean;
  isDeafened: boolean;
  isHoverTriggered?: boolean;
  hasExplicitUserUnmute?: boolean;
  hasExplicitUserMute?: boolean;
}

export interface LivePhotoAudioPolicy {
  defaultMuted: boolean;
  effectiveMuted: boolean;
}

/**
 * Resolves mute-by-default Live Photo audio playback policy matching the Apple reference:
 * - Always starts muted during active voice calls, when deafened, or during hover previews.
 * - Explicit user audio toggle overrides the default for the active playback session only.
 */
export function resolveLivePhotoAudioPolicy(
  input: LivePhotoAudioPolicyInput,
): LivePhotoAudioPolicy {
  const defaultMuted = Boolean(
    input.isVoiceCallActive || input.isDeafened || input.isHoverTriggered,
  );
  if (input.hasExplicitUserMute === true) {
    return { defaultMuted, effectiveMuted: true };
  }
  if (input.hasExplicitUserUnmute === true) {
    return { defaultMuted, effectiveMuted: false };
  }
  return { defaultMuted, effectiveMuted: defaultMuted };
}

export function isAttachmentExpiredError(error: unknown): boolean {
  if (!error || typeof error !== "object") return false;
  const record = error as { status?: unknown; statusCode?: unknown; code?: unknown };
  if (record.status === 410 || record.statusCode === 410) return true;
  if (typeof record.code === "string" && record.code.trim().toLowerCase() === "attachment_expired") {
    return true;
  }
  return false;
}

export interface ExpiredMediaCopy {
  title: string;
  ariaLabel: string;
  muteLivePhotoLabel: string;
  unmuteLivePhotoLabel: string;
  replayLivePhotoLabel: string;
  livePhotoHoverHint: string;
  formatRetention: (seconds: number | null | undefined) => string | null;
}

export function formatRetentionDuration(
  seconds: number | null | undefined,
  locale?: string,
): string | null {
  if (typeof seconds !== "number" || !Number.isFinite(seconds) || seconds <= 0) {
    return null;
  }
  const isZh = typeof locale === "string" && locale.toLowerCase().startsWith("zh");
  const totalSeconds = Math.floor(seconds);
  if (totalSeconds >= 86_400) {
    const days = Math.max(1, Math.round(totalSeconds / 86_400));
    return isZh ? `保留期：${days} 天` : `Retention: ${days}d`;
  }
  if (totalSeconds >= 3_600) {
    const hours = Math.max(1, Math.round(totalSeconds / 3_600));
    return isZh ? `保留期：${hours} 小时` : `Retention: ${hours}h`;
  }
  const minutes = Math.max(1, Math.round(totalSeconds / 60));
  return isZh ? `保留期：${minutes} 分钟` : `Retention: ${minutes}m`;
}

export function getExpiredMediaCopy(locale?: string): ExpiredMediaCopy {
  const isZh = typeof locale === "string" && locale.toLowerCase().startsWith("zh");
  if (isZh) {
    return {
      title: "图片已过期",
      ariaLabel: "图片已过期",
      muteLivePhotoLabel: "静音实况照片",
      unmuteLivePhotoLabel: "取消静音实况照片",
      replayLivePhotoLabel: "重播实况照片",
      livePhotoHoverHint: "悬停播放实况照片",
      formatRetention: (seconds) => formatRetentionDuration(seconds, "zh-Hans"),
    };
  }
  return {
    title: "Media expired",
    ariaLabel: "Media expired",
    muteLivePhotoLabel: "Mute Live Photo",
    unmuteLivePhotoLabel: "Unmute Live Photo",
    replayLivePhotoLabel: "Replay Live Photo",
    livePhotoHoverHint: "Hover to play Live Photo",
    formatRetention: (seconds) => formatRetentionDuration(seconds, "en"),
  };
}

export function extensionForAttachmentMime(mimeType: string): string {
  switch (normalizeMimeType(mimeType)) {
    case "image/png":
      return "png";
    case "image/webp":
      return "webp";
    case "image/gif":
      return "gif";
    case "image/jpeg":
    default:
      return "jpg";
  }
}

/**
 * Strips directory paths, control characters, quotes, and unsafe filename characters,
 * capping stem length and applying a safe image extension.
 */
export function sanitizeUploadFilename(name: string, fallbackExt = "jpg"): string {
  const safeExt = fallbackExt.toLowerCase().replace(/[^a-z0-9]/g, "") || "jpg";
  const raw = typeof name === "string" ? name : "";
  // Extract basename across both POSIX and Windows separators.
  const withoutDirs = raw.split(/[\\/]+/).pop() ?? "";
  // Strip control chars, quotes, wildcards, and path-unsafe characters.
  let cleaned = "";
  for (const ch of withoutDirs) {
    const code = ch.codePointAt(0) ?? 0;
    if (code < 0x20 || code === 0x7f) {
      cleaned += "_";
    } else if ('"<>:|?*\\/\''.includes(ch)) {
      cleaned += "_";
    } else {
      cleaned += ch;
    }
  }
  cleaned = cleaned.replace(/\s+/g, " ").replace(/_+/g, "_").trim();

  const dotIdx = cleaned.lastIndexOf(".");
  let stem = dotIdx >= 0 ? cleaned.slice(0, dotIdx) : cleaned;
  let ext = dotIdx >= 0 ? cleaned.slice(dotIdx + 1).toLowerCase() : "";

  stem = stem.replace(/^[.\s_-]+/g, "").replace(/[.\s_-]+$/g, "").slice(0, 96);
  if (!stem) {
    stem = "image";
  }

  const allowedExts = new Set(["png", "jpg", "jpeg", "webp", "gif"]);
  if (!allowedExts.has(ext)) {
    ext = safeExt;
  }
  return `${stem}.${ext}`;
}

export function replaceFilenameExtension(filename: string, ext: string): string {
  const safeExt = ext.toLowerCase().replace(/[^a-z0-9]/g, "") || "jpg";
  const sanitized = sanitizeUploadFilename(filename, safeExt);
  const dotIdx = sanitized.lastIndexOf(".");
  const stem = dotIdx > 0 ? sanitized.slice(0, dotIdx) : sanitized;
  return `${stem}.${safeExt}`;
}

/**
 * Computes aspect-preserving downscaled pixel dimensions bounded by `maxDimension`
 * without ever upscaling smaller images.
 */
export function computeScaledDimensions(
  width: number,
  height: number,
  maxDimension: number = ATTACHMENT_UPLOAD_LIMITS.maxImageDimension,
): { width: number; height: number } {
  const safeW = Number.isFinite(width) && width > 0 ? Math.floor(width) : 1;
  const safeH = Number.isFinite(height) && height > 0 ? Math.floor(height) : 1;
  const boundedMax = Math.max(64, Number.isFinite(maxDimension) ? Math.floor(maxDimension) : 2048);

  const longest = Math.max(safeW, safeH);
  if (longest <= boundedMax) {
    return { width: safeW, height: safeH };
  }

  const ratio = boundedMax / longest;
  return {
    width: Math.max(1, Math.round(safeW * ratio)),
    height: Math.max(1, Math.round(safeH * ratio)),
  };
}

/**
 * Builds the 4-step JPEG quality step-down schedule matching Apple's
 * `MumboImageCompressor` (clamped to `[0.35, 0.95]`, stepping down by `0.15`).
 */
export function buildJpegQualitySchedule(
  initialQuality: number = ATTACHMENT_UPLOAD_LIMITS.defaultJpegQuality,
): number[] {
  const base = Number.isFinite(initialQuality)
    ? Math.min(0.95, Math.max(0.35, initialQuality))
    : ATTACHMENT_UPLOAD_LIMITS.defaultJpegQuality;
  const steps: number[] = [];
  let candidate = base;
  for (let i = 0; i < 4; i += 1) {
    steps.push(Math.round(candidate * 100) / 100);
    candidate = Math.max(0.35, candidate - 0.15);
  }
  return steps;
}

export type CompressionPlan =
  | {
      mode: "passthrough";
      outputMimeType: AllowedAttachmentMimeType;
      outputExtension: string;
      qualitySteps: readonly number[];
    }
  | {
      mode: "reencode_jpeg";
      outputMimeType: "image/jpeg";
      outputExtension: "jpg";
      qualitySteps: readonly number[];
      maxDimension: number;
    };

/**
 * Selects upload compression strategy matching Apple's `MumboImageCompressor`:
 * - Animated GIFs within `maxUploadBytes` pass through untouched.
 * - All other supported images are re-encoded as JPEG with quality step-down.
 */
export function selectCompressionPlan(
  mimeType: string,
  byteLength: number,
  isAnimatedGif: boolean,
  limits: Partial<AttachmentUploadLimits> = {},
): CompressionPlan {
  const allowed = limits.allowedMimeTypes ?? ATTACHMENT_UPLOAD_LIMITS.allowedMimeTypes;
  const normalized = normalizeMimeType(mimeType);
  if (!isAllowedAttachmentMimeType(normalized, allowed)) {
    throw new Error(`Unsupported image type: ${mimeType || "unknown"}`);
  }

  const maxUploadBytes = limits.maxUploadBytes ?? ATTACHMENT_UPLOAD_LIMITS.maxUploadBytes;
  const maxImageDimension = Math.max(
    64,
    limits.maxImageDimension ?? ATTACHMENT_UPLOAD_LIMITS.maxImageDimension,
  );
  const defaultJpegQuality =
    limits.defaultJpegQuality ?? ATTACHMENT_UPLOAD_LIMITS.defaultJpegQuality;

  if (normalized === "image/gif" && isAnimatedGif && byteLength <= maxUploadBytes) {
    return {
      mode: "passthrough",
      outputMimeType: "image/gif",
      outputExtension: "gif",
      qualitySteps: [],
    };
  }

  return {
    mode: "reencode_jpeg",
    outputMimeType: "image/jpeg",
    outputExtension: "jpg",
    qualitySteps: buildJpegQualitySchedule(defaultJpegQuality),
    maxDimension: maxImageDimension,
  };
}

/**
 * Minimal zero-dependency GIF frame counter to detect animated GIFs (>1 image block).
 */
export function detectAnimatedGif(bytes: Uint8Array): boolean {
  if (bytes.length < 14) return false;
  // Header must be "GIF87a" or "GIF89a".
  const isGifHeader =
    bytes[0] === 0x47 &&
    bytes[1] === 0x49 &&
    bytes[2] === 0x46 &&
    bytes[3] === 0x38 &&
    (bytes[4] === 0x37 || bytes[4] === 0x39) &&
    bytes[5] === 0x61;
  if (!isGifHeader) return false;

  const packed = bytes[10];
  let offset = 13;
  if ((packed & 0x80) !== 0) {
    const gctSize = 3 * (1 << ((packed & 0x07) + 1));
    offset += gctSize;
  }

  let frameCount = 0;
  let guard = 0;
  while (offset < bytes.length && guard < 200_000) {
    guard += 1;
    const introducer = bytes[offset++];
    if (introducer === 0x3b) {
      // Trailer
      break;
    }
    if (introducer === 0x2c) {
      // Image descriptor
      frameCount += 1;
      if (frameCount > 1) return true;
      if (offset + 9 > bytes.length) break;
      const imgPacked = bytes[offset + 8];
      offset += 9;
      if ((imgPacked & 0x80) !== 0) {
        offset += 3 * (1 << ((imgPacked & 0x07) + 1));
      }
      if (offset >= bytes.length) break;
      // Skip LZW min code size byte then sub-blocks.
      offset += 1;
      offset = skipGifSubBlocks(bytes, offset);
    } else if (introducer === 0x21) {
      // Extension block
      if (offset >= bytes.length) break;
      offset += 1; // Skip label byte
      offset = skipGifSubBlocks(bytes, offset);
    } else {
      break;
    }
  }
  return false;
}

function skipGifSubBlocks(bytes: Uint8Array, start: number): number {
  let offset = start;
  let guard = 0;
  while (offset < bytes.length && guard < 200_000) {
    guard += 1;
    const blockSize = bytes[offset++];
    if (blockSize === 0) break;
    offset += blockSize;
  }
  return offset;
}

function readGifDimensions(bytes: Uint8Array): { width: number; height: number } {
  if (bytes.length < 10) return { width: 1, height: 1 };
  const width = bytes[6] | (bytes[7] << 8);
  const height = bytes[8] | (bytes[9] << 8);
  return { width: Math.max(1, width), height: Math.max(1, height) };
}

export interface CompressedImageResult {
  blob: Blob;
  mimeType: AllowedAttachmentMimeType;
  filename: string;
  width: number;
  height: number;
}

export interface ImageCompressionBitmapLike {
  readonly width: number;
  readonly height: number;
  close(): void;
}

export interface ImageCompressionDeps {
  createImageBitmap?: (blob: Blob) => Promise<ImageCompressionBitmapLike>;
  encodeCanvasJpeg?: (
    bitmap: ImageCompressionBitmapLike,
    targetWidth: number,
    targetHeight: number,
    quality: number,
  ) => Promise<Blob>;
}

async function encodeViaBrowserCanvas(
  bitmap: ImageCompressionBitmapLike,
  targetWidth: number,
  targetHeight: number,
  quality: number,
): Promise<Blob> {
  if (typeof OffscreenCanvas !== "undefined") {
    const canvas = new OffscreenCanvas(targetWidth, targetHeight);
    const ctx = canvas.getContext("2d");
    if (!ctx) {
      throw new Error("Unable to initialize 2D canvas context.");
    }
    ctx.drawImage(bitmap as unknown as CanvasImageSource, 0, 0, targetWidth, targetHeight);
    return canvas.convertToBlob({ type: "image/jpeg", quality });
  }

  if (typeof document !== "undefined" && typeof document.createElement === "function") {
    const canvas = document.createElement("canvas");
    canvas.width = targetWidth;
    canvas.height = targetHeight;
    const ctx = canvas.getContext("2d");
    if (!ctx) {
      throw new Error("Unable to initialize 2D canvas context.");
    }
    ctx.drawImage(bitmap as unknown as CanvasImageSource, 0, 0, targetWidth, targetHeight);
    return new Promise<Blob>((resolve, reject) => {
      canvas.toBlob(
        (result) => {
          if (result) {
            resolve(result);
          } else {
            reject(new Error("Failed to compress image for upload."));
          }
        },
        "image/jpeg",
        quality,
      );
    });
  }

  throw new Error("Canvas image encoding is unavailable in this environment.");
}

/**
 * Compresses and downscales an image blob in the browser using `createImageBitmap`
 * and `OffscreenCanvas` / `HTMLCanvasElement`. Preserves animated GIFs within the
 * upload limit and safely falls back when running outside a browser canvas runtime.
 */
export async function compressImageBlob(
  blob: Blob,
  filename: string = "image.jpg",
  limits: Partial<AttachmentUploadLimits> = {},
  deps: ImageCompressionDeps = {},
): Promise<CompressedImageResult> {
  const maxUploadBytes = limits.maxUploadBytes ?? ATTACHMENT_UPLOAD_LIMITS.maxUploadBytes;
  const normalizedMime = normalizeMimeType(blob.type);
  if (!isAllowedAttachmentMimeType(normalizedMime, limits.allowedMimeTypes)) {
    throw new Error("Unsupported image type. Use PNG, JPEG, WebP, or GIF.");
  }

  let isAnimated = false;
  let gifDims = { width: 1, height: 1 };
  if (normalizedMime === "image/gif") {
    const bytes = new Uint8Array(await blob.arrayBuffer());
    isAnimated = detectAnimatedGif(bytes);
    gifDims = readGifDimensions(bytes);
  }

  const plan = selectCompressionPlan(normalizedMime, blob.size, isAnimated, limits);
  if (plan.mode === "passthrough") {
    return {
      blob,
      mimeType: plan.outputMimeType,
      filename: replaceFilenameExtension(filename, plan.outputExtension),
      width: gifDims.width,
      height: gifDims.height,
    };
  }

  const createBitmap =
    deps.createImageBitmap ??
    (typeof globalThis.createImageBitmap === "function"
      ? (b: Blob) => globalThis.createImageBitmap(b)
      : undefined);

  const hasBrowserCanvas =
    typeof OffscreenCanvas !== "undefined" ||
    (typeof document !== "undefined" && typeof document.createElement === "function");
  const encodeJpeg =
    deps.encodeCanvasJpeg ?? (hasBrowserCanvas ? encodeViaBrowserCanvas : undefined);

  if (!createBitmap || !encodeJpeg) {
    if (blob.size > maxUploadBytes) {
      throw new Error(
        `Image is too large (${formatAttachmentBytes(blob.size)}; max ${formatAttachmentBytes(maxUploadBytes)}).`,
      );
    }
    return {
      blob,
      mimeType: normalizedMime,
      filename: replaceFilenameExtension(filename, extensionForAttachmentMime(normalizedMime)),
      width: gifDims.width,
      height: gifDims.height,
    };
  }

  const bitmap = await createBitmap(blob);
  try {
    const scaled = computeScaledDimensions(bitmap.width, bitmap.height, plan.maxDimension);
    let lastEncoded: Blob | null = null;
    for (const quality of plan.qualitySteps) {
      const candidate = await encodeJpeg(bitmap, scaled.width, scaled.height, quality);
      lastEncoded = candidate;
      if (candidate.size <= maxUploadBytes) {
        return {
          blob: candidate,
          mimeType: "image/jpeg",
          filename: replaceFilenameExtension(filename, "jpg"),
          width: scaled.width,
          height: scaled.height,
        };
      }
    }
    if (lastEncoded && lastEncoded.size > maxUploadBytes) {
      throw new Error(
        `Image is too large (${formatAttachmentBytes(lastEncoded.size)}; max ${formatAttachmentBytes(maxUploadBytes)}).`,
      );
    }
    throw new Error("Failed to compress image for upload.");
  } finally {
    bitmap.close();
  }
}

export interface AttachmentCacheScope {
  serverUrl: string;
  identity: string;
  attachmentId: string;
  variant: AttachmentVariant;
}

export interface CachedAttachmentObjectUrlEntry {
  key: string;
  serverUrl: string;
  identity: string;
  attachmentId: string;
  variant: AttachmentVariant;
  objectUrl: string;
  byteLength: number;
  mimeType: string;
  eTag: string | null;
  metadata?: Attachment;
  lastAccessSeq: number;
}

export interface BoundedAttachmentObjectUrlCacheOptions {
  maxBytes?: number;
  maxEntries?: number;
  revokeObjectUrl?: (url: string) => void;
  /**
   * Invoked strictly AFTER internal map/byte-count updates and URL revocation
   * complete during LRU eviction (not during explicit clearAll/clearForSession).
   */
  onEvict?: (entry: CachedAttachmentObjectUrlEntry) => void;
}

export function normalizeCacheServerUrl(serverUrl: string): string {
  const trimmed = serverUrl.trim().replace(/\/+$/, "");
  try {
    const parsed = new URL(trimmed);
    const pathname = parsed.pathname.replace(/\/+$/, "");
    return `${parsed.protocol.toLowerCase()}//${parsed.host.toLowerCase()}${pathname}`;
  } catch {
    return trimmed.toLowerCase();
  }
}

/**
 * Builds a collision-free cache key scoped by `(serverUrl, identity, attachmentId, variant)`.
 * Never embeds auth tokens or credentials.
 */
export function buildAttachmentCacheKey(scope: AttachmentCacheScope): string {
  return JSON.stringify([
    normalizeCacheServerUrl(scope.serverUrl),
    scope.identity,
    scope.attachmentId,
    scope.variant,
  ]);
}

/**
 * Byte- and entry-bounded LRU cache for `blob:` ObjectURLs that guarantees
 * deterministic revocation via `revokeObjectUrl` on overwrite, eviction,
 * session teardown, and `clearAll()`.
 */
export class BoundedAttachmentObjectUrlCache {
  private readonly maxBytes: number;
  private readonly maxEntries: number;
  private readonly revokeObjectUrl: (url: string) => void;
  private readonly onEvict?: (entry: CachedAttachmentObjectUrlEntry) => void;
  private readonly entries = new Map<string, CachedAttachmentObjectUrlEntry>();
  private totalBytes = 0;
  private accessSeq = 0;
  private revokedCount = 0;

  constructor(options: BoundedAttachmentObjectUrlCacheOptions = {}) {
    this.maxBytes = Math.max(1, options.maxBytes ?? DEFAULT_ATTACHMENT_CACHE_MAX_BYTES);
    this.maxEntries = Math.max(1, options.maxEntries ?? DEFAULT_ATTACHMENT_CACHE_MAX_ENTRIES);
    this.onEvict = options.onEvict;
    this.revokeObjectUrl =
      options.revokeObjectUrl ??
      ((url: string) => {
        if (typeof URL !== "undefined" && typeof URL.revokeObjectURL === "function") {
          URL.revokeObjectURL(url);
        }
      });
  }

  get(scope: AttachmentCacheScope): CachedAttachmentObjectUrlEntry | undefined {
    const key = buildAttachmentCacheKey(scope);
    const existing = this.entries.get(key);
    if (!existing) return undefined;
    // Promote to MRU by deleting and re-inserting at the tail.
    this.entries.delete(key);
    existing.lastAccessSeq = ++this.accessSeq;
    this.entries.set(key, existing);
    return existing;
  }

  getETag(scope: AttachmentCacheScope): string | null {
    const key = buildAttachmentCacheKey(scope);
    return this.entries.get(key)?.eTag ?? null;
  }

  set(
    scope: AttachmentCacheScope,
    value: {
      objectUrl: string;
      byteLength: number;
      mimeType: string;
      eTag?: string | null;
      metadata?: Attachment;
    },
  ): CachedAttachmentObjectUrlEntry {
    const key = buildAttachmentCacheKey(scope);
    const normalizedServer = normalizeCacheServerUrl(scope.serverUrl);
    const byteLength = Math.max(0, Math.floor(value.byteLength));
    const prev = this.entries.get(key);
    if (prev) {
      this.entries.delete(key);
      this.totalBytes -= prev.byteLength;
      if (prev.objectUrl !== value.objectUrl) {
        this.safeRevoke(prev.objectUrl);
      }
    }

    const entry: CachedAttachmentObjectUrlEntry = {
      key,
      serverUrl: normalizedServer,
      identity: scope.identity,
      attachmentId: scope.attachmentId,
      variant: scope.variant,
      objectUrl: value.objectUrl,
      byteLength,
      mimeType: value.mimeType,
      eTag: value.eTag ?? null,
      metadata: value.metadata,
      lastAccessSeq: ++this.accessSeq,
    };

    this.entries.set(key, entry);
    this.totalBytes += byteLength;
    this.evictIfNeeded(key);
    return entry;
  }

  touchETag(scope: AttachmentCacheScope, eTag: string | null): CachedAttachmentObjectUrlEntry | undefined {
    const entry = this.get(scope);
    if (!entry) return undefined;
    if (eTag !== null) {
      entry.eTag = eTag;
    }
    return entry;
  }

  delete(scope: AttachmentCacheScope): boolean {
    const key = buildAttachmentCacheKey(scope);
    const existing = this.entries.get(key);
    if (!existing) return false;
    this.entries.delete(key);
    this.totalBytes -= existing.byteLength;
    this.safeRevoke(existing.objectUrl);
    return true;
  }

  deleteAllVariants(serverUrl: string, identity: string, attachmentId: string): number {
    const variants: readonly AttachmentVariant[] = ["original", "thumb", "live_video"];
    let removed = 0;
    for (const variant of variants) {
      if (this.delete({ serverUrl, identity, attachmentId, variant })) {
        removed += 1;
      }
    }
    return removed;
  }

  clearForSession(serverUrl: string, identity: string): number {
    const normalizedServer = normalizeCacheServerUrl(serverUrl);
    let removed = 0;
    for (const [key, entry] of this.entries.entries()) {
      if (entry.serverUrl === normalizedServer && entry.identity === identity) {
        this.entries.delete(key);
        this.totalBytes -= entry.byteLength;
        this.safeRevoke(entry.objectUrl);
        removed += 1;
      }
    }
    return removed;
  }

  clearAll(): number {
    let removed = 0;
    for (const entry of this.entries.values()) {
      this.safeRevoke(entry.objectUrl);
      removed += 1;
    }
    this.entries.clear();
    this.totalBytes = 0;
    return removed;
  }

  getStats(): {
    entries: number;
    totalBytes: number;
    maxBytes: number;
    maxEntries: number;
    revokedCount: number;
  } {
    return {
      entries: this.entries.size,
      totalBytes: this.totalBytes,
      maxBytes: this.maxBytes,
      maxEntries: this.maxEntries,
      revokedCount: this.revokedCount,
    };
  }

  private evictIfNeeded(keepKey: string): void {
    const evicted: CachedAttachmentObjectUrlEntry[] = [];
    for (const [key, entry] of this.entries.entries()) {
      if (this.entries.size <= this.maxEntries && this.totalBytes <= this.maxBytes) {
        break;
      }
      if (key === keepKey && this.entries.size === 1) {
        break;
      }
      if (key === keepKey) {
        continue;
      }
      this.entries.delete(key);
      this.totalBytes -= entry.byteLength;
      this.safeRevoke(entry.objectUrl);
      evicted.push(entry);
    }
    if (this.onEvict && evicted.length > 0) {
      for (const entry of evicted) {
        this.onEvict(entry);
      }
    }
  }

  private safeRevoke(url: string): void {
    if (!url) return;
    this.revokedCount += 1;
    try {
      this.revokeObjectUrl(url);
    } catch {
      // Ignore revoke errors during teardown.
    }
  }
}

export function stepGalleryIndex(current: number, delta: number, total: number): number {
  if (!Number.isFinite(total) || total <= 0) return 0;
  const maxIdx = Math.floor(total) - 1;
  const base = Number.isFinite(current) ? Math.floor(current) : 0;
  const step = Number.isFinite(delta) ? Math.trunc(delta) : 0;
  return Math.max(0, Math.min(maxIdx, base + step));
}

export function clampGalleryZoom(scale: number): number {
  if (!Number.isFinite(scale)) return GALLERY_MIN_ZOOM;
  const clamped = Math.max(GALLERY_MIN_ZOOM, Math.min(GALLERY_MAX_ZOOM, scale));
  return Math.round(clamped * 100) / 100;
}

export function formatAttachmentBytes(bytes: number): string {
  if (!Number.isFinite(bytes) || bytes < 0) return "0 B";
  if (bytes < 1024) return `${Math.round(bytes)} B`;
  if (bytes < 1024 * 1024) return `${Math.round(bytes / 1024)} KB`;
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
}

export function formatAttachmentDimensions(width: number, height: number): string {
  const safeW = Number.isFinite(width) && width > 0 ? Math.round(width) : 0;
  const safeH = Number.isFinite(height) && height > 0 ? Math.round(height) : 0;
  if (safeW === 0 || safeH === 0) return "";
  return `${safeW.toLocaleString("en-US")} × ${safeH.toLocaleString("en-US")}`;
}

const SECRET_KV_RE =
  /((?:^|[\s?&#;,{(\[])["']?(?:x-api-key|access_token|refresh_token|id_token|client_secret|api_secret|api_key|stream_key|invite_code|passphrase|token|jwt|secret|password|key|sig)["']?\s*[:=]\s*)("[^"]*"|'[^']*'|[^\s&"',;})\]#]+)/gi;

/**
 * Redacts raw bearer JWTs, URL query/fragment/key-value secrets, or explicitly
 * supplied secret strings from error messages.
 */
export function redactSecretsFromError(
  message: string,
  secrets: readonly (string | null | undefined)[] = [],
): string {
  let out = message;
  for (const secret of secrets) {
    if (secret && secret.length > 0 && out.includes(secret)) {
      out = out.split(secret).join("[REDACTED]");
    }
  }
  // Redact any accidental "Bearer <token>" values.
  out = out.replace(/Bearer\s+[A-Za-z0-9\-._~+/]+=*/gi, "Bearer [REDACTED]");
  // Redact JWT-like three-segment tokens.
  out = out.replace(/eyJ[A-Za-z0-9_-]*\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]*/g, "[REDACTED]");
  // Redact URL query/fragment and key-value secrets (?token=, #sig=, [token=], token="a b", etc.).
  out = out.replace(SECRET_KV_RE, (_match, prefix: string, value: string) => {
    if (
      value.length >= 2 &&
      ((value.startsWith('"') && value.endsWith('"')) ||
        (value.startsWith("'") && value.endsWith("'")))
    ) {
      const q = value[0];
      return `${prefix}${q}[REDACTED]${q}`;
    }
    return `${prefix}[REDACTED]`;
  });
  return out;
}

export function generateClientMessageUuid(): string {
  if (typeof globalThis.crypto?.randomUUID === "function") {
    return globalThis.crypto.randomUUID();
  }
  const bytes = new Uint8Array(16);
  if (typeof globalThis.crypto?.getRandomValues === "function") {
    globalThis.crypto.getRandomValues(bytes);
  } else {
    for (let i = 0; i < 16; i += 1) {
      bytes[i] = Math.floor(Math.random() * 256);
    }
  }
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  const hex = Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join("");
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
}

// MARK: - Eager `.original` Download Queue & Open Gate (#555 / #556)

export const DEFAULT_MAX_CONCURRENT_EAGER_DOWNLOADS = 4;

export type OriginalDownloadState =
  | { status: "idle" }
  | { status: "downloading" }
  | { status: "ready"; objectUrl: string }
  | { status: "failed"; errorMessage: string }
  | { status: "expired" };

export interface OriginalDownloadStateChange {
  attachmentId: string;
  state: OriginalDownloadState;
}

export type QuickLookOpenGate =
  | { kind: "allowed"; objectUrl: string }
  | { kind: "blocked_downloading" }
  | { kind: "blocked_not_ready" }
  | { kind: "blocked_expired" }
  | { kind: "retry_required"; errorMessage: string };

export const IDLE_ORIGINAL_DOWNLOAD_STATE: Readonly<OriginalDownloadState> = Object.freeze({
  status: "idle",
});

function sameOriginalDownloadState(
  a: OriginalDownloadState | undefined,
  b: OriginalDownloadState,
): boolean {
  if (!a || a.status !== b.status) return false;
  if (a.status === "ready" && b.status === "ready") {
    return a.objectUrl === b.objectUrl;
  }
  if (a.status === "failed" && b.status === "failed") {
    return a.errorMessage === b.errorMessage;
  }
  return true;
}

/**
 * Pure policy governing click/tap and Spacebar opening of the full-resolution viewer,
 * mirroring Apple's `MumboQuickLookOpenGate`.
 */
export function evaluateQuickLookOpenGate(state: OriginalDownloadState): QuickLookOpenGate {
  switch (state.status) {
    case "ready":
      return { kind: "allowed", objectUrl: state.objectUrl };
    case "downloading":
      return { kind: "blocked_downloading" };
    case "idle":
      return { kind: "blocked_not_ready" };
    case "expired":
      return { kind: "blocked_expired" };
    case "failed":
      return { kind: "retry_required", errorMessage: state.errorMessage };
  }
}

/**
 * Maps arbitrary download errors to concise, strictly zero-secret user-facing strings.
 * Never embeds URLs, tokens, headers, or raw server error text.
 */
export function sanitizeOriginalDownloadError(error: unknown): string {
  if (!error) return "Download failed";
  if (isAttachmentExpiredError(error)) {
    return "Media expired";
  }
  const name =
    typeof error === "object" && "name" in error && typeof error.name === "string"
      ? error.name.toLowerCase()
      : "";
  const msg =
    error instanceof Error
      ? error.message.toLowerCase()
      : typeof error === "string"
        ? error.toLowerCase()
        : "";
  const status =
    typeof error === "object" && "status" in error && typeof error.status === "number"
      ? error.status
      : undefined;

  if (
    name === "timeouterror" ||
    msg.includes("timed out") ||
    msg.includes("timeout") ||
    msg.includes("etimedout") ||
    status === 408 ||
    status === 504
  ) {
    return "Request timed out";
  }
  if (
    msg.includes("network") ||
    msg.includes("offline") ||
    msg.includes("connection lost") ||
    msg.includes("connection reset") ||
    msg.includes("failed to fetch") ||
    msg.includes("load failed") ||
    msg.includes("econnreset")
  ) {
    return "Network connection lost";
  }
  if (
    msg.includes("enotfound") ||
    msg.includes("econnrefused") ||
    msg.includes("dns") ||
    msg.includes("unreachable") ||
    msg.includes("unable to reach") ||
    status === 502 ||
    status === 503
  ) {
    return "Unable to reach server";
  }
  return "Download failed";
}

/**
 * Builds VoiceOver/ARIA labels matching docs/ui-reference/imessage-chat/README.md §6.
 */
export function formatOriginalDownloadAriaLabel(
  baseLabel: string,
  state: OriginalDownloadState,
  locale?: string,
): string {
  switch (state.status) {
    case "downloading":
      return `${baseLabel}. Downloading full-resolution image`;
    case "expired":
      return `${baseLabel}. ${getExpiredMediaCopy(locale).title}`;
    case "failed":
      return `${baseLabel}. Full-resolution download failed (${state.errorMessage}). Activate to retry downloading full-resolution image`;
    case "ready":
      return `${baseLabel}. Click or press Space to open in Quick Look`;
    case "idle":
      return `${baseLabel}. Activate to download full-resolution image`;
  }
}

/**
 * Collects unique valid attachment IDs from messages ordered newest-first,
 * preserving intra-message photo order so stack front cards download first.
 */
export function collectNewestFirstAttachmentIds(
  messages: readonly { attachmentIds?: readonly string[] }[],
): string[] {
  const seen = new Set<string>();
  const out: string[] = [];
  for (let i = messages.length - 1; i >= 0; i -= 1) {
    const ids = messages[i]?.attachmentIds;
    if (!ids || ids.length === 0) continue;
    for (const id of ids) {
      if (!isValidAttachmentId(id) || seen.has(id)) continue;
      seen.add(id);
      out.push(id);
    }
  }
  return out;
}

export type OriginalDownloadLoader = (
  attachmentId: string,
  context: { signal: AbortSignal; epoch: number },
) => Promise<string | null>;

export interface EagerOriginalDownloadQueueOptions {
  maxConcurrent?: number;
  getCachedUrl?: (attachmentId: string) => string | null;
}

interface EagerQueueItem {
  attachmentId: string;
  epoch: number;
  loader: OriginalDownloadLoader;
}

interface ActiveEagerDownload {
  token: number;
  epoch: number;
  controller: AbortController;
}

function isAbortError(error: unknown): boolean {
  if (!error || typeof error !== "object") return false;
  if ("name" in error && typeof error.name === "string" && error.name === "AbortError") {
    return true;
  }
  return false;
}

/**
 * Bounded, deduplicated background queue for eager `.original` image downloads.
 *
 * Guarantees (matching Apple's `AttachmentPrefetchCache`):
 * - Capped concurrency (`maxConcurrent = 4` by default).
 * - Deduplicates per `attachmentId` across active, queued, and cached entries.
 * - Never auto-retries `failed` entries on passive re-enqueue / re-render.
 * - Unhover (`cancelHoverPrefetch`) never cancels eager downloads.
 * - Dual `(epoch, trackerToken)` guard ensures a cancelled old-epoch download
 *   finishing late never deletes, revokes, or clobbers a new epoch's active entry.
 * - All state observer notifications execute strictly outside mutation sections
 *   (including on cache hits).
 */
export class EagerOriginalDownloadQueue {
  private readonly maxConcurrent: number;
  private readonly getCachedUrl: (attachmentId: string) => string | null;
  private epoch = 0;
  private nextTrackerToken = 1;

  private readonly states = new Map<string, OriginalDownloadState>();
  private readonly queue: EagerQueueItem[] = [];
  private readonly queuedIds = new Set<string>();
  private readonly active = new Map<string, ActiveEagerDownload>();
  private readonly observers = new Set<(change: OriginalDownloadStateChange) => void>();

  constructor(options: EagerOriginalDownloadQueueOptions = {}) {
    this.maxConcurrent = Math.max(
      1,
      Math.floor(options.maxConcurrent ?? DEFAULT_MAX_CONCURRENT_EAGER_DOWNLOADS),
    );
    this.getCachedUrl = options.getCachedUrl ?? (() => null);
  }

  get currentEpoch(): number {
    return this.epoch;
  }

  get activeCount(): number {
    return this.active.size;
  }

  get queuedCount(): number {
    return this.queuedIds.size;
  }

  subscribe(observer: (change: OriginalDownloadStateChange) => void): () => void {
    this.observers.add(observer);
    return () => {
      this.observers.delete(observer);
    };
  }

  /**
   * Returns a shallow immutable snapshot of tracked non-idle states.
   */
  getStatesSnapshot(): Record<string, OriginalDownloadState> {
    const out: Record<string, OriginalDownloadState> = {};
    for (const [id, state] of this.states.entries()) {
      out[id] = state;
    }
    return out;
  }

  /**
   * Reads the current `.original` state for `attachmentId`, reconciling against the
   * backing URL cache. Emits observer notifications strictly outside mutation when
   * reconciling a cache hit or an evicted `ready` entry back to `idle`.
   */
  getState(attachmentId: string): OriginalDownloadState {
    const attId = attachmentId.trim();
    if (!attId) return IDLE_ORIGINAL_DOWNLOAD_STATE;

    const prevExisting = this.states.get(attId);
    if (prevExisting?.status === "expired") {
      return prevExisting;
    }

    const cachedUrl = this.getCachedUrl(attId);
    let changeToEmit: OriginalDownloadStateChange | null = null;
    let resolved: OriginalDownloadState;

    if (cachedUrl) {
      resolved = { status: "ready", objectUrl: cachedUrl };
      if (!sameOriginalDownloadState(prevExisting, resolved)) {
        this.states.set(attId, resolved);
        changeToEmit = { attachmentId: attId, state: resolved };
      }
    } else {
      if (prevExisting?.status === "ready") {
        this.states.delete(attId);
        resolved = IDLE_ORIGINAL_DOWNLOAD_STATE;
        changeToEmit = { attachmentId: attId, state: resolved };
      } else {
        resolved = prevExisting ?? IDLE_ORIGINAL_DOWNLOAD_STATE;
      }
    }

    if (changeToEmit) {
      this.notifyObservers([changeToEmit]);
    }
    return resolved;
  }

  /**
   * Transitions an attachment into terminal `expired` state (HTTP `410 Gone`),
   * cancelling any active/queued download and preventing all future auto/manual retries.
   */
  markExpired(attachmentId: string): void {
    const attId = typeof attachmentId === "string" ? attachmentId.trim() : "";
    if (!attId) return;

    const activeEntry = this.active.get(attId);
    if (activeEntry) {
      this.active.delete(attId);
      try {
        activeEntry.controller.abort();
      } catch {
        // Ignore abort errors during expiry transition.
      }
    }

    if (this.queuedIds.delete(attId)) {
      for (let i = this.queue.length - 1; i >= 0; i -= 1) {
        if (this.queue[i]?.attachmentId === attId) {
          this.queue.splice(i, 1);
        }
      }
    }

    const changesToEmit: OriginalDownloadStateChange[] = [];
    const toStart: Array<{ item: EagerQueueItem; token: number; controller: AbortController }> = [];
    const expiredState: OriginalDownloadState = { status: "expired" };
    if (!sameOriginalDownloadState(this.states.get(attId), expiredState)) {
      this.states.set(attId, expiredState);
      changesToEmit.push({ attachmentId: attId, state: expiredState });
    }

    this.pumpMutations(changesToEmit, toStart);
    if (changesToEmit.length > 0) {
      this.notifyObservers(changesToEmit);
    }
    this.launchStarted(toStart);
  }

  /**
   * Marks an already-evicted `ready` attachment back to `idle` (never `downloading`),
   * ensuring LRU eviction does not show a perpetual spinner.
   */
  handleCacheEviction(attachmentId: string, evictedObjectUrl?: string): void {
    const attId = attachmentId.trim();
    if (!attId) return;
    if (this.active.has(attId) || this.queuedIds.has(attId)) {
      return;
    }
    const prev = this.states.get(attId);
    if (!prev || prev.status !== "ready") {
      return;
    }
    if (evictedObjectUrl && prev.objectUrl !== evictedObjectUrl) {
      return;
    }
    this.states.delete(attId);
    this.notifyObservers([{ attachmentId: attId, state: IDLE_ORIGINAL_DOWNLOAD_STATE }]);
  }

  /**
   * Enqueues bounded, deduplicated background `.original` downloads.
   * Already-cached, active, queued, and `failed` entries are skipped so passive
   * timeline re-renders never trigger duplicate downloads or infinite retry loops.
   */
  enqueue(attachmentIds: readonly string[], loader: OriginalDownloadLoader): void {
    if (!attachmentIds.length) return;
    const seen = new Set<string>();
    const changesToEmit: OriginalDownloadStateChange[] = [];
    const currentEpoch = this.epoch;
    const toStart: Array<{
      item: EagerQueueItem;
      token: number;
      controller: AbortController;
    }> = [];

    for (const rawId of attachmentIds) {
      const attId = typeof rawId === "string" ? rawId.trim() : "";
      if (!attId || seen.has(attId)) continue;
      seen.add(attId);

      const existingStatus = this.states.get(attId)?.status;
      if (existingStatus === "failed" || existingStatus === "expired") {
        continue;
      }

      const cachedUrl = this.getCachedUrl(attId);
      if (cachedUrl) {
        const readyState: OriginalDownloadState = { status: "ready", objectUrl: cachedUrl };
        if (!sameOriginalDownloadState(this.states.get(attId), readyState)) {
          this.states.set(attId, readyState);
        }
        // Always notify cache hits strictly outside mutation section.
        changesToEmit.push({ attachmentId: attId, state: readyState });
        continue;
      }

      if (this.active.has(attId) || this.queuedIds.has(attId)) {
        continue;
      }

      this.queue.push({ attachmentId: attId, epoch: currentEpoch, loader });
      this.queuedIds.add(attId);
      const downloadingState: OriginalDownloadState = { status: "downloading" };
      if (!sameOriginalDownloadState(this.states.get(attId), downloadingState)) {
        this.states.set(attId, downloadingState);
        changesToEmit.push({ attachmentId: attId, state: downloadingState });
      }
    }

    this.pumpMutations(changesToEmit, toStart);

    // Notify and launch async work strictly outside mutation section.
    if (changesToEmit.length > 0) {
      this.notifyObservers(changesToEmit);
    }
    this.launchStarted(toStart);
  }

  /**
   * Explicitly retries a `failed` or `idle` `.original` download at the front of the queue.
   */
  retry(attachmentId: string, loader: OriginalDownloadLoader): void {
    const attId = typeof attachmentId === "string" ? attachmentId.trim() : "";
    if (!attId) return;
    if (this.states.get(attId)?.status === "expired") return;
    const changesToEmit: OriginalDownloadStateChange[] = [];
    const currentEpoch = this.epoch;
    const toStart: Array<{
      item: EagerQueueItem;
      token: number;
      controller: AbortController;
    }> = [];

    const cachedUrl = this.getCachedUrl(attId);
    if (cachedUrl) {
      const readyState: OriginalDownloadState = { status: "ready", objectUrl: cachedUrl };
      if (!sameOriginalDownloadState(this.states.get(attId), readyState)) {
        this.states.set(attId, readyState);
      }
      this.notifyObservers([{ attachmentId: attId, state: readyState }]);
      return;
    }

    if (this.active.has(attId) || this.queuedIds.has(attId)) {
      return;
    }

    // Insert user-initiated retry at the front of the bounded queue.
    this.queue.unshift({ attachmentId: attId, epoch: currentEpoch, loader });
    this.queuedIds.add(attId);
    const downloadingState: OriginalDownloadState = { status: "downloading" };
    if (!sameOriginalDownloadState(this.states.get(attId), downloadingState)) {
      this.states.set(attId, downloadingState);
      changesToEmit.push({ attachmentId: attId, state: downloadingState });
    }

    this.pumpMutations(changesToEmit, toStart);

    if (changesToEmit.length > 0) {
      this.notifyObservers(changesToEmit);
    }
    this.launchStarted(toStart);
  }

  /**
   * Pointer unhover hook: intentionally never cancels eager `.original` downloads.
   */
  cancelHoverPrefetch(_attachmentId: string): void {
    // Eager on-receipt downloads are never cancelled merely on unhover.
  }

  clearForChannelSwitch(): void {
    this.clearAll();
  }

  clearForServerSwitch(): void {
    this.clearAll();
  }

  /**
   * Advances `epoch`, aborts all active eager downloads, empties queue & states,
   * and notifies observers with `idle` resets strictly outside mutation.
   */
  clearAll(): void {
    this.epoch += 1;
    const controllers: AbortController[] = [];
    for (const entry of this.active.values()) {
      controllers.push(entry.controller);
    }
    this.active.clear();
    this.queue.length = 0;
    this.queuedIds.clear();

    const clearedIds = Array.from(this.states.keys());
    this.states.clear();

    for (const controller of controllers) {
      try {
        controller.abort();
      } catch {
        // Ignore abort errors during teardown.
      }
    }

    if (clearedIds.length > 0) {
      this.notifyObservers(
        clearedIds.map((attachmentId) => ({
          attachmentId,
          state: IDLE_ORIGINAL_DOWNLOAD_STATE,
        })),
      );
    }
  }

  private pumpMutations(
    changesToEmit: OriginalDownloadStateChange[],
    toStart: Array<{ item: EagerQueueItem; token: number; controller: AbortController }>,
  ): void {
    while (this.active.size < this.maxConcurrent && this.queue.length > 0) {
      const item = this.queue.shift();
      if (!item) break;
      this.queuedIds.delete(item.attachmentId);
      if (item.epoch !== this.epoch) continue;
      if (this.active.has(item.attachmentId)) continue;
      if (this.states.get(item.attachmentId)?.status === "expired") continue;

      const cachedUrl = this.getCachedUrl(item.attachmentId);
      if (cachedUrl) {
        const readyState: OriginalDownloadState = { status: "ready", objectUrl: cachedUrl };
        if (!sameOriginalDownloadState(this.states.get(item.attachmentId), readyState)) {
          this.states.set(item.attachmentId, readyState);
        }
        changesToEmit.push({ attachmentId: item.attachmentId, state: readyState });
        continue;
      }

      const downloadingState: OriginalDownloadState = { status: "downloading" };
      if (!sameOriginalDownloadState(this.states.get(item.attachmentId), downloadingState)) {
        this.states.set(item.attachmentId, downloadingState);
        changesToEmit.push({ attachmentId: item.attachmentId, state: downloadingState });
      }

      const token = this.nextTrackerToken++;
      const controller = new AbortController();
      this.active.set(item.attachmentId, {
        token,
        epoch: item.epoch,
        controller,
      });
      toStart.push({ item, token, controller });
    }
  }

  private launchStarted(
    toStart: readonly { item: EagerQueueItem; token: number; controller: AbortController }[],
  ): void {
    for (const started of toStart) {
      void this.runDownload(started.item, started.token, started.controller);
    }
  }

  private async runDownload(
    item: EagerQueueItem,
    trackerToken: number,
    controller: AbortController,
  ): Promise<void> {
    let resultState: OriginalDownloadState;
    try {
      const objectUrl = await item.loader(item.attachmentId, {
        signal: controller.signal,
        epoch: item.epoch,
      });
      if (controller.signal.aborted) {
        resultState = IDLE_ORIGINAL_DOWNLOAD_STATE;
      } else if (objectUrl) {
        resultState = { status: "ready", objectUrl };
      } else {
        resultState = { status: "failed", errorMessage: "Download failed" };
      }
    } catch (err) {
      if (isAttachmentExpiredError(err)) {
        resultState = { status: "expired" };
      } else if (controller.signal.aborted || isAbortError(err)) {
        resultState = IDLE_ORIGINAL_DOWNLOAD_STATE;
      } else {
        resultState = {
          status: "failed",
          errorMessage: sanitizeOriginalDownloadError(err),
        };
      }
    }
    this.completeDownload(item.attachmentId, item.epoch, trackerToken, resultState);
  }

  private completeDownload(
    attachmentId: string,
    expectedEpoch: number,
    trackerToken: number,
    resultState: OriginalDownloadState,
  ): void {
    const changesToEmit: OriginalDownloadStateChange[] = [];
    const toStart: Array<{ item: EagerQueueItem; token: number; controller: AbortController }> = [];

    // Dual identity guard: stale epoch or superseded trackerToken MUST NEVER delete
    // or clobber a newer active entry for the same attachmentId.
    if (this.epoch !== expectedEpoch) {
      return;
    }
    const activeEntry = this.active.get(attachmentId);
    if (!activeEntry || activeEntry.token !== trackerToken) {
      return;
    }
    this.active.delete(attachmentId);

    const prev = this.states.get(attachmentId);
    const shouldSkipOverwrite =
      (prev?.status === "ready" && resultState.status === "idle") ||
      (prev?.status === "expired" && resultState.status !== "expired");
    if (!shouldSkipOverwrite && !sameOriginalDownloadState(prev, resultState)) {
      if (resultState.status === "idle") {
        this.states.delete(attachmentId);
      } else {
        this.states.set(attachmentId, resultState);
      }
      changesToEmit.push({ attachmentId, state: resultState });
    }

    this.pumpMutations(changesToEmit, toStart);

    if (changesToEmit.length > 0) {
      this.notifyObservers(changesToEmit);
    }
    this.launchStarted(toStart);
  }

  private notifyObservers(changes: readonly OriginalDownloadStateChange[]): void {
    if (changes.length === 0 || this.observers.size === 0) return;
    const snapshot = Array.from(this.observers);
    for (const change of changes) {
      for (const observer of snapshot) {
        try {
          observer(change);
        } catch {
          // Observer errors must not break download state transitions.
        }
      }
    }
  }
}
