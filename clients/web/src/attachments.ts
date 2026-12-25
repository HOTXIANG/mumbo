/**
 * Zero-dependency image attachment validation, filename sanitization, compression
 * planning, bounded LRU object-URL cache, and gallery navigation math for Mumbo Web.
 *
 * Compatible with TypeScript `strict: true` + `verbatimModuleSyntax: true`
 * and Node 22+/24+ native type stripping.
 */

export type AttachmentVariant = "original" | "thumb";

export type AllowedAttachmentMimeType =
  | "image/png"
  | "image/jpeg"
  | "image/webp"
  | "image/gif";

/** Mirrors `AttachmentResponse` in protocol/openapi.yaml 1:1. */
export interface Attachment {
  id: string;
  mime_type: AllowedAttachmentMimeType | string;
  width: number;
  height: number;
  size_bytes: number;
  url: string;
  thumb_url: string;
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
  created_at: string;
}

/** Mirrors `MessageMutationResponse` in protocol/openapi.yaml 1:1. */
export interface MessageMutationResponse {
  message: ChannelMessageDTO;
  deduplicated: boolean;
}

export const DEFAULT_ATTACHMENT_CACHE_MAX_BYTES = 64 * 1024 * 1024;
export const DEFAULT_ATTACHMENT_CACHE_MAX_ENTRIES = 128;
export const GALLERY_MIN_ZOOM = 1.0;
export const GALLERY_MAX_ZOOM = 4.0;
export const GALLERY_ZOOM_STEP = 0.25;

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
  private readonly entries = new Map<string, CachedAttachmentObjectUrlEntry>();
  private totalBytes = 0;
  private accessSeq = 0;
  private revokedCount = 0;

  constructor(options: BoundedAttachmentObjectUrlCacheOptions = {}) {
    this.maxBytes = Math.max(1, options.maxBytes ?? DEFAULT_ATTACHMENT_CACHE_MAX_BYTES);
    this.maxEntries = Math.max(1, options.maxEntries ?? DEFAULT_ATTACHMENT_CACHE_MAX_ENTRIES);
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
  /((?:^|[\s?&#;,{(\[])["']?(?:x-api-key|access_token|refresh_token|id_token|client_secret|api_secret|api_key|stream_key|token|jwt|secret|password|key|sig)["']?\s*[:=]\s*)("[^"]*"|'[^']*'|[^\s&"',;})\]#]+)/gi;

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
