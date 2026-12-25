//! Headless image attachment DTOs, validators, multipart encoder, and bounded
//! in-memory LRU cache for the Mumbo Linux client (`protocol/openapi.yaml`).
//!
//! This module contains zero GTK/GLib dependencies so all logic and unit tests
//! run offline with `--no-default-features`.

use std::collections::{HashMap, HashSet, VecDeque};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};

/// Maximum image upload size enforced by the server (`10 MiB`).
pub const MAX_UPLOAD_BYTES: usize = 10 * 1024 * 1024;
/// Maximum binary download cap for attachment payloads (`12 MiB`).
pub const MAX_ATTACHMENT_DOWNLOAD_BYTES: usize = 12 * 1024 * 1024;
/// Maximum width or height (px) after client-side downscaling.
pub const MAX_IMAGE_DIMENSION: u32 = 2048;
/// Default JPEG quality for client-side re-encoding / metadata stripping.
pub const DEFAULT_JPEG_QUALITY: u8 = 82;
/// Minimum JPEG quality used when iteratively stepping down to stay `<= 10 MiB`.
pub const MIN_JPEG_QUALITY: u8 = 35;
/// Maximum number of attachments permitted per message (`protocol/openapi.yaml`).
pub const MAX_ATTACHMENTS_PER_MESSAGE: usize = 10;
/// Default bounded byte budget for [`AttachmentCache`] (`32 MiB`).
pub const DEFAULT_CACHE_MAX_BYTES: usize = 32 * 1024 * 1024;
/// Default bounded entry budget for [`AttachmentCache`].
pub const DEFAULT_CACHE_MAX_ENTRIES: usize = 128;
/// Maximum display width (px) for inline chat image attachment cards.
pub const INLINE_IMAGE_MAX_WIDTH: u32 = 280;
/// Maximum display height (px) for inline chat image attachment cards.
pub const INLINE_IMAGE_MAX_HEIGHT: u32 = 240;
/// Maximum display width (px) for pending composer attachment tiles.
pub const PENDING_TILE_MAX_WIDTH: u32 = 84;
/// Maximum display height (px) for pending composer attachment tiles.
pub const PENDING_TILE_MAX_HEIGHT: u32 = 58;
/// Minimum interactive tap target dimension (px) for image cards and tiles.
pub const IMAGE_MIN_TAP_SIZE: u32 = 44;

/// Allowlisted raster image MIME types (SVG and HTML are strictly excluded).
pub const ALLOWED_IMAGE_MIME_TYPES: &[&str] =
    &["image/png", "image/jpeg", "image/webp", "image/gif"];

static ID_COUNTER: AtomicU64 = AtomicU64::new(1);

/// Attachment download variant (`GET /api/v1/attachments/{id}?variant=...`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum AttachmentVariant {
    Original,
    Thumb,
}

impl AttachmentVariant {
    /// Returns the query string value expected by the control plane.
    pub const fn as_query_value(self) -> &'static str {
        match self {
            Self::Original => "original",
            Self::Thumb => "thumb",
        }
    }
}

/// Response payload returned by `POST /api/v1/attachments` (`201 Created`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AttachmentResponse {
    pub id: String,
    pub mime_type: String,
    pub width: u32,
    pub height: u32,
    pub size_bytes: u64,
    pub url: String,
    pub thumb_url: String,
    pub created_at: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_at: Option<String>,
}

/// Result returned by `GET /api/v1/attachments/{id}`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AttachmentDownloadResult {
    Data {
        bytes: Vec<u8>,
        mime_type: String,
        etag: Option<String>,
    },
    NotModified,
}

/// Message body format matching `protocol/openapi.yaml` (`MessageFormat`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum MessageFormat {
    #[default]
    Plain,
    Markdown,
}

/// Message scope matching `protocol/openapi.yaml` (`MessageScope`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum MessageScope {
    Channel,
    Direct,
    Tree,
}

/// Request payload for `POST /api/v1/channels/{id}/messages`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CreateMessageRequest {
    pub client_msg_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sender_identity: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sender_display_name: Option<String>,
    #[serde(default)]
    pub body: String,
    #[serde(default)]
    pub format: MessageFormat,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reply_to_id: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub attachment_ids: Vec<String>,
}

/// Message DTO matching `protocol/openapi.yaml` (`Message`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MessageDto {
    pub id: String,
    pub seq: i64,
    pub client_msg_id: String,
    pub scope: MessageScope,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub channel_id: Option<String>,
    pub sender_identity: String,
    #[serde(default)]
    pub sender_display_name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub recipient_identity: Option<String>,
    #[serde(default)]
    pub body: String,
    #[serde(default)]
    pub format: MessageFormat,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reply_to_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tree_root_id: Option<String>,
    #[serde(default)]
    pub attachment_ids: Vec<String>,
    pub created_at: String,
}

/// Response payload for `POST /api/v1/channels/{id}/messages`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MessageMutationResponse {
    pub message: MessageDto,
    pub deduplicated: bool,
}

/// Optional read cursor included on authenticated `GET /api/v1/channels/{id}/messages`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReadCursorDto {
    pub identity: String,
    pub channel_id: String,
    pub last_read_message_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_read_seq: Option<u64>,
    #[serde(default)]
    pub unread_count: u64,
    pub updated_at: String,
}

/// Response payload for `GET /api/v1/channels/{id}/messages`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MessageListResponse {
    pub messages: Vec<MessageDto>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub next_cursor: Option<String>,
    pub has_more: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub read_cursor: Option<ReadCursorDto>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub read_cursors: Option<Vec<ReadCursorDto>>,
}

/// Sanitized, downscaled image payload produced off the GTK main thread.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CompressedImage {
    pub bytes: Vec<u8>,
    pub mime_type: String,
    pub filename: String,
    pub width: u32,
    pub height: u32,
}

/// Lifecycle state for an item in the composer's pending-attachment queue.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PendingAttachmentStatus {
    Preparing,
    Uploading,
    Ready { attachment_id: String },
    Failed { error: String },
}

/// Single queued image attachment shown in the composer's `56 × 56` strip.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PendingAttachmentItem {
    pub local_id: String,
    pub filename: String,
    pub mime_type: String,
    pub size_bytes: u64,
    pub width: u32,
    pub height: u32,
    pub compressed_bytes: Vec<u8>,
    pub status: PendingAttachmentStatus,
}

impl PendingAttachmentItem {
    /// Creates a new item in the [`PendingAttachmentStatus::Preparing`] state.
    pub fn preparing(local_id: impl Into<String>, filename: impl Into<String>) -> Self {
        Self {
            local_id: local_id.into(),
            filename: filename.into(),
            mime_type: String::new(),
            size_bytes: 0,
            width: 0,
            height: 0,
            compressed_bytes: Vec::new(),
            status: PendingAttachmentStatus::Preparing,
        }
    }

    /// Returns the server attachment ID when this item finished uploading.
    pub fn ready_attachment_id(&self) -> Option<&str> {
        match &self.status {
            PendingAttachmentStatus::Ready { attachment_id } => Some(attachment_id.as_str()),
            _ => None,
        }
    }

    /// Returns `true` while preparing or uploading.
    pub fn is_busy(&self) -> bool {
        matches!(
            self.status,
            PendingAttachmentStatus::Preparing | PendingAttachmentStatus::Uploading
        )
    }

    /// Returns `true` when the item failed and can be retried if bytes exist.
    pub fn can_retry(&self) -> bool {
        matches!(self.status, PendingAttachmentStatus::Failed { .. })
            && !self.compressed_bytes.is_empty()
    }
}

/// Encoded `multipart/form-data` request body for `POST /api/v1/attachments`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MultipartUpload {
    pub boundary: String,
    pub content_type: String,
    pub body: Vec<u8>,
}

/// Validates an attachment identifier strictly against `^att_[0-9a-f]{32}$`.
pub fn is_valid_attachment_id(id: &str) -> bool {
    let Some(hex) = id.strip_prefix("att_") else {
        return false;
    };
    hex.len() == 32
        && hex
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

/// Normalizes a `Content-Type` header value to one of the four allowed raster
/// image MIME types, returning `None` for SVG, HTML, or unsupported types.
pub fn normalize_image_mime_type(raw: &str) -> Option<&'static str> {
    let media_type = raw.split(';').next().unwrap_or(raw).trim();
    ALLOWED_IMAGE_MIME_TYPES
        .iter()
        .copied()
        .find(|allowed| media_type.eq_ignore_ascii_case(allowed))
}

/// Returns `true` if `raw` matches an allowlisted image MIME type.
pub fn is_allowed_image_mime_type(raw: &str) -> bool {
    normalize_image_mime_type(raw).is_some()
}

/// Sniffs the raster image MIME type strictly from leading magic bytes.
/// Rejects SVG, XML, HTML, scripts, and non-image payloads.
pub fn sniff_image_mime(bytes: &[u8]) -> Option<&'static str> {
    if bytes.len() >= 8 && bytes[..8] == [0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A] {
        return Some("image/png");
    }
    if bytes.len() >= 3 && bytes[..3] == [0xFF, 0xD8, 0xFF] {
        return Some("image/jpeg");
    }
    if bytes.len() >= 6 && (&bytes[..6] == b"GIF87a" || &bytes[..6] == b"GIF89a") {
        return Some("image/gif");
    }
    if bytes.len() >= 12 && &bytes[..4] == b"RIFF" && &bytes[8..12] == b"WEBP" {
        return Some("image/webp");
    }
    None
}

/// Infers an allowlisted image MIME type from a filename extension.
pub fn infer_image_mime_from_filename(filename: &str) -> Option<&'static str> {
    let ext = filename.rsplit_once('.')?.1.trim();
    match ext.to_ascii_lowercase().as_str() {
        "png" => Some("image/png"),
        "jpg" | "jpeg" => Some("image/jpeg"),
        "webp" => Some("image/webp"),
        "gif" => Some("image/gif"),
        _ => None,
    }
}

/// Detects whether `bytes` is a multi-frame animated GIF by walking the logical
/// screen descriptor, global color table, extension sub-blocks, and image descriptors.
pub fn is_animated_gif(bytes: &[u8]) -> bool {
    if bytes.len() < 14 || (&bytes[..6] != b"GIF87a" && &bytes[..6] != b"GIF89a") {
        return false;
    }
    let packed = bytes[10];
    let mut pos = 13usize;
    if packed & 0x80 != 0 {
        let gct_entries = 1usize << ((packed & 0x07) + 1);
        pos = match pos.checked_add(gct_entries * 3) {
            Some(next) if next <= bytes.len() => next,
            _ => return false,
        };
    }

    let mut frame_count = 0usize;
    while pos < bytes.len() {
        match bytes[pos] {
            // Trailer
            0x3B => break,
            // Extension block
            0x21 => {
                if pos + 2 > bytes.len() {
                    break;
                }
                pos += 2; // introducer + label
                while pos < bytes.len() {
                    let sub_len = bytes[pos] as usize;
                    pos += 1;
                    if sub_len == 0 {
                        break;
                    }
                    pos = match pos.checked_add(sub_len) {
                        Some(next) if next <= bytes.len() => next,
                        _ => return frame_count > 1,
                    };
                }
            }
            // Image descriptor
            0x2C => {
                if pos + 10 > bytes.len() {
                    break;
                }
                frame_count += 1;
                if frame_count > 1 {
                    return true;
                }
                let local_packed = bytes[pos + 9];
                pos += 10;
                if local_packed & 0x80 != 0 {
                    let lct_entries = 1usize << ((local_packed & 0x07) + 1);
                    pos = match pos.checked_add(lct_entries * 3) {
                        Some(next) if next <= bytes.len() => next,
                        _ => return false,
                    };
                }
                if pos >= bytes.len() {
                    break;
                }
                // LZW minimum code size
                pos += 1;
                while pos < bytes.len() {
                    let sub_len = bytes[pos] as usize;
                    pos += 1;
                    if sub_len == 0 {
                        break;
                    }
                    pos = match pos.checked_add(sub_len) {
                        Some(next) if next <= bytes.len() => next,
                        _ => return false,
                    };
                }
            }
            _ => break,
        }
    }
    frame_count > 1
}

/// Computes aspect-preserving target dimensions bounded by `max_dim`.
pub fn compute_scaled_dimensions(width: u32, height: u32, max_dim: u32) -> (u32, u32) {
    let w = width.max(1);
    let h = height.max(1);
    let bound = max_dim.max(64);
    let longest = w.max(h);
    if longest <= bound {
        return (w, h);
    }
    let scale = f64::from(bound) / f64::from(longest);
    let nw = ((f64::from(w) * scale).round() as u32).max(1).min(bound);
    let nh = ((f64::from(h) * scale).round() as u32).max(1).min(bound);
    (nw, nh)
}

/// Parses intrinsic raster image pixel dimensions `(width, height)` directly
/// from PNG, GIF, JPEG, or WebP headers without decoding full pixel buffers.
pub fn resolve_image_dimensions_from_bytes(bytes: &[u8]) -> Option<(u32, u32)> {
    match sniff_image_mime(bytes)? {
        "image/png" => {
            if bytes.len() < 24 || &bytes[12..16] != b"IHDR" {
                return None;
            }
            let w = u32::from_be_bytes([bytes[16], bytes[17], bytes[18], bytes[19]]);
            let h = u32::from_be_bytes([bytes[20], bytes[21], bytes[22], bytes[23]]);
            (w > 0 && h > 0).then_some((w, h))
        }
        "image/gif" => {
            if bytes.len() < 10 {
                return None;
            }
            let w = u32::from(u16::from_le_bytes([bytes[6], bytes[7]]));
            let h = u32::from(u16::from_le_bytes([bytes[8], bytes[9]]));
            (w > 0 && h > 0).then_some((w, h))
        }
        "image/jpeg" => parse_jpeg_dimensions(bytes),
        "image/webp" => parse_webp_dimensions(bytes),
        _ => None,
    }
}

fn parse_jpeg_dimensions(bytes: &[u8]) -> Option<(u32, u32)> {
    if bytes.len() < 4 || bytes[0] != 0xFF || bytes[1] != 0xD8 {
        return None;
    }
    let mut i = 2usize;
    while i + 1 < bytes.len() {
        while i < bytes.len() && bytes[i] != 0xFF {
            i += 1;
        }
        while i < bytes.len() && bytes[i] == 0xFF {
            i += 1;
        }
        if i >= bytes.len() {
            return None;
        }
        let marker = bytes[i];
        i += 1;
        if marker == 0xD8 || marker == 0x01 || (0xD0..=0xD7).contains(&marker) {
            continue;
        }
        if marker == 0xD9 || marker == 0xDA {
            return None;
        }
        if i + 2 > bytes.len() {
            return None;
        }
        let seg_len = usize::from(u16::from_be_bytes([bytes[i], bytes[i + 1]]));
        if seg_len < 2 || i + seg_len > bytes.len() {
            return None;
        }
        let is_sof = matches!(
            marker,
            0xC0 | 0xC1
                | 0xC2
                | 0xC3
                | 0xC5
                | 0xC6
                | 0xC7
                | 0xC9
                | 0xCA
                | 0xCB
                | 0xCD
                | 0xCE
                | 0xCF
        );
        if is_sof && seg_len >= 7 {
            let h = u32::from(u16::from_be_bytes([bytes[i + 3], bytes[i + 4]]));
            let w = u32::from(u16::from_be_bytes([bytes[i + 5], bytes[i + 6]]));
            return (w > 0 && h > 0).then_some((w, h));
        }
        i += seg_len;
    }
    None
}

fn parse_webp_dimensions(bytes: &[u8]) -> Option<(u32, u32)> {
    if bytes.len() < 30 || &bytes[0..4] != b"RIFF" || &bytes[8..12] != b"WEBP" {
        return None;
    }
    let chunk = &bytes[12..16];
    if chunk == b"VP8X" && bytes.len() >= 30 {
        let w = 1 + u32::from_le_bytes([bytes[24], bytes[25], bytes[26], 0]);
        let h = 1 + u32::from_le_bytes([bytes[27], bytes[28], bytes[29], 0]);
        return (w > 0 && h > 0).then_some((w, h));
    }
    if chunk == b"VP8L" && bytes.len() >= 25 && bytes[20] == 0x2F {
        let bits = u32::from_le_bytes([bytes[21], bytes[22], bytes[23], bytes[24]]);
        let w = (bits & 0x3FFF) + 1;
        let h = ((bits >> 14) & 0x3FFF) + 1;
        return (w > 0 && h > 0).then_some((w, h));
    }
    if chunk == b"VP8 "
        && bytes.len() >= 30
        && bytes[23] == 0x9D
        && bytes[24] == 0x01
        && bytes[25] == 0x2A
    {
        let w = u32::from(u16::from_le_bytes([bytes[26], bytes[27]]) & 0x3FFF);
        let h = u32::from(u16::from_le_bytes([bytes[28], bytes[29]]) & 0x3FFF);
        return (w > 0 && h > 0).then_some((w, h));
    }
    None
}

/// Computes an initial Quick Look window size fitted to `(img_w, img_h)` so the
/// gallery opens at its final size with zero resize jump.
pub fn compute_gallery_window_size(
    img_w: u32,
    img_h: u32,
    min_w: i32,
    min_h: i32,
    default_w: i32,
    default_h: i32,
) -> (i32, i32) {
    const CHROME_H: i32 = 110;
    const STAGE_PAD_W: i32 = 48;
    let Some((fit_w, fit_h)) = compute_aspect_fit_dimensions(
        img_w,
        img_h,
        (default_w - STAGE_PAD_W).max(1) as u32,
        (default_h - CHROME_H).max(1) as u32,
    ) else {
        return (default_w, default_h);
    };
    (
        (fit_w as i32 + STAGE_PAD_W).clamp(min_w, default_w),
        (fit_h as i32 + CHROME_H).clamp(min_h, default_h),
    )
}

/// Computes aspect-ratio-preserving display dimensions that fit within
/// `(max_width, max_height)` without upscaling smaller images past `1×`.
/// Returns `None` when any dimension is zero.
pub fn compute_aspect_fit_dimensions(
    width: u32,
    height: u32,
    max_width: u32,
    max_height: u32,
) -> Option<(u32, u32)> {
    if width == 0 || height == 0 || max_width == 0 || max_height == 0 {
        return None;
    }
    let scale = (f64::from(max_width) / f64::from(width))
        .min(f64::from(max_height) / f64::from(height))
        .min(1.0);
    let fit_w = ((f64::from(width) * scale).round() as u32)
        .max(1)
        .min(max_width);
    let fit_h = ((f64::from(height) * scale).round() as u32)
        .max(1)
        .min(max_height);
    Some((fit_w, fit_h))
}

/// Formats a byte count matching Apple's bottom bar (`"1.4 MB"`, `"512 KB"`, `"840 B"`).
pub fn format_byte_size(bytes: u64) -> String {
    const KB: f64 = 1024.0;
    const MB: f64 = 1024.0 * 1024.0;
    if bytes as f64 >= MB {
        format!("{:.1} MB", bytes as f64 / MB)
    } else if bytes as f64 >= KB {
        format!("{} KB", (bytes as f64 / KB).round() as u64)
    } else {
        format!("{bytes} B")
    }
}

/// Sanitizes a filename stem and replaces its extension with `ext`.
/// Strips path components, quotes, CR/LF, NUL, and control characters so it is
/// safe inside `multipart/form-data` `Content-Disposition` headers.
pub fn sanitize_filename_with_ext(raw: &str, ext: &str) -> String {
    let base = raw.rsplit(['/', '\\']).next().unwrap_or(raw);
    let stem = match base.rsplit_once('.') {
        Some((s, _)) if !s.is_empty() => s,
        _ => base,
    };
    let clean_stem = sanitize_header_filename_component(stem, 64);
    let clean_ext = ext
        .trim_start_matches('.')
        .chars()
        .filter(|c| c.is_ascii_alphanumeric())
        .collect::<String>()
        .to_ascii_lowercase();
    let final_stem = if clean_stem.is_empty() {
        "image"
    } else {
        clean_stem.as_str()
    };
    if clean_ext.is_empty() {
        final_stem.to_string()
    } else {
        format!("{final_stem}.{clean_ext}")
    }
}

/// Sanitizes an arbitrary upload filename for safe placement in `Content-Disposition`.
pub fn sanitize_upload_filename(raw: &str, mime_type: &str) -> String {
    let default_ext = match normalize_image_mime_type(mime_type) {
        Some("image/png") => "png",
        Some("image/jpeg") => "jpg",
        Some("image/webp") => "webp",
        Some("image/gif") => "gif",
        _ => "bin",
    };
    let base = raw.rsplit(['/', '\\']).next().unwrap_or(raw);
    let (stem, ext) = match base.rsplit_once('.') {
        Some((s, e)) if !s.is_empty() && !e.is_empty() => (s, e),
        _ => (base, default_ext),
    };
    let clean_stem = sanitize_header_filename_component(stem, 64);
    let clean_ext = ext
        .chars()
        .filter(|c| c.is_ascii_alphanumeric())
        .take(8)
        .collect::<String>()
        .to_ascii_lowercase();
    let final_stem = if clean_stem.is_empty() {
        "image"
    } else {
        clean_stem.as_str()
    };
    let final_ext = if clean_ext.is_empty() {
        default_ext
    } else {
        clean_ext.as_str()
    };
    format!("{final_stem}.{final_ext}")
}

fn sanitize_header_filename_component(s: &str, max_chars: usize) -> String {
    s.trim()
        .chars()
        .filter(|c| !c.is_control() && *c != '"' && *c != '\\' && *c != '/')
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.' | ' ') {
                c
            } else {
                '_'
            }
        })
        .take(max_chars)
        .collect::<String>()
        .trim_matches([' ', '.'])
        .to_string()
}

/// Generates a unique UUIDv4-formatted `client_msg_id` without extra crates.
pub fn generate_client_msg_id() -> String {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos() as u64)
        .unwrap_or(0);
    let seq = ID_COUNTER.fetch_add(1, Ordering::Relaxed);
    let pid = u64::from(std::process::id());
    let hi = splitmix64(nanos ^ (pid.rotate_left(21)) ^ seq.wrapping_mul(0x9E37_79B9_7F4A_7C15));
    let lo = splitmix64(hi ^ seq.rotate_left(17) ^ (!nanos));
    let mut b = [0u8; 16];
    b[..8].copy_from_slice(&hi.to_be_bytes());
    b[8..].copy_from_slice(&lo.to_be_bytes());
    // RFC 4122 version 4 and variant 10xx.
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    format!(
        "{:02x}{:02x}{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}{:02x}{:02x}{:02x}{:02x}",
        b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]
    )
}

/// Generates an ASCII-safe random-ish `multipart/form-data` boundary.
pub fn generate_multipart_boundary() -> String {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos() as u64)
        .unwrap_or(0);
    let seq = ID_COUNTER.fetch_add(1, Ordering::Relaxed);
    let pid = u64::from(std::process::id());
    let a = splitmix64(nanos ^ pid.rotate_left(13) ^ seq);
    let b = splitmix64(a ^ seq.rotate_left(29));
    format!("mumbo-{a:016x}{b:016x}")
}

fn splitmix64(mut x: u64) -> u64 {
    x = x.wrapping_add(0x9E37_79B9_7F4A_7C15);
    x = (x ^ (x >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
    x = (x ^ (x >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
    x ^ (x >> 31)
}

/// Encodes a `multipart/form-data` payload containing `file` and optional `channel_id`.
///
/// Validates MIME type, upload byte bounds, and sanitizes header values to
/// prevent CRLF or quote injection.
pub fn build_multipart_upload_body(
    bytes: &[u8],
    filename: &str,
    mime_type: &str,
    channel_id: Option<&str>,
    boundary: &str,
) -> Result<MultipartUpload, String> {
    if bytes.is_empty() {
        return Err("image payload must not be empty".to_string());
    }
    if bytes.len() > MAX_UPLOAD_BYTES {
        return Err(format!(
            "image payload exceeds maximum upload size ({})",
            format_byte_size(MAX_UPLOAD_BYTES as u64)
        ));
    }
    let canonical_mime = normalize_image_mime_type(mime_type)
        .ok_or_else(|| "unsupported image MIME type".to_string())?;
    if boundary.is_empty()
        || boundary.len() > 70
        || !boundary
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
    {
        return Err("invalid multipart boundary".to_string());
    }
    let safe_filename = sanitize_upload_filename(filename, canonical_mime);

    let mut body = Vec::with_capacity(bytes.len() + 256);
    if let Some(ch_id) = channel_id.map(str::trim).filter(|s| !s.is_empty()) {
        if ch_id.chars().any(|c| c.is_control()) {
            return Err("channel_id must not contain control characters".to_string());
        }
        body.extend_from_slice(format!("--{boundary}\r\n").as_bytes());
        body.extend_from_slice(b"Content-Disposition: form-data; name=\"channel_id\"\r\n\r\n");
        body.extend_from_slice(ch_id.as_bytes());
        body.extend_from_slice(b"\r\n");
    }

    body.extend_from_slice(format!("--{boundary}\r\n").as_bytes());
    body.extend_from_slice(
        format!("Content-Disposition: form-data; name=\"file\"; filename=\"{safe_filename}\"\r\n")
            .as_bytes(),
    );
    body.extend_from_slice(format!("Content-Type: {canonical_mime}\r\n\r\n").as_bytes());
    body.extend_from_slice(bytes);
    body.extend_from_slice(format!("\r\n--{boundary}--\r\n").as_bytes());

    Ok(MultipartUpload {
        content_type: format!("multipart/form-data; boundary={boundary}"),
        boundary: boundary.to_string(),
        body,
    })
}

/// Cached attachment entry stored in [`AttachmentCache`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CachedAttachment {
    pub bytes: Vec<u8>,
    pub mime_type: String,
    pub etag: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct CacheKey {
    server_url: String,
    identity: String,
    attachment_id: String,
    variant: AttachmentVariant,
}

fn normalize_cache_scope(server_url: &str, identity: &str) -> (String, String) {
    (
        server_url.trim().trim_end_matches('/').to_ascii_lowercase(),
        identity.trim().to_string(),
    )
}

impl CacheKey {
    fn new(
        server_url: &str,
        identity: &str,
        attachment_id: &str,
        variant: AttachmentVariant,
    ) -> Self {
        let (server_url, identity) = normalize_cache_scope(server_url, identity);
        Self {
            server_url,
            identity,
            attachment_id: attachment_id.to_string(),
            variant,
        }
    }
}

struct CacheInner {
    entries: HashMap<CacheKey, CachedAttachment>,
    order: VecDeque<CacheKey>,
    temp_files: HashMap<CacheKey, PathBuf>,
    tracked_temp_paths: HashSet<PathBuf>,
    total_bytes: usize,
    max_bytes: usize,
    max_entries: usize,
    generation: u64,
}

impl CacheInner {
    fn touch(&mut self, key: &CacheKey) {
        if let Some(pos) = self.order.iter().position(|k| k == key) {
            self.order.remove(pos);
        }
        self.order.push_back(key.clone());
    }

    fn remove_key(&mut self, key: &CacheKey) -> Option<CachedAttachment> {
        let removed = self.entries.remove(key)?;
        self.total_bytes = self.total_bytes.saturating_sub(removed.bytes.len());
        if let Some(pos) = self.order.iter().position(|k| k == key) {
            self.order.remove(pos);
        }
        if let Some(path) = self.temp_files.remove(key) {
            self.tracked_temp_paths.remove(&path);
            let _ = std::fs::remove_file(path);
        }
        Some(removed)
    }

    fn evict_to_budget(&mut self) {
        while self.entries.len() > self.max_entries || self.total_bytes > self.max_bytes {
            let Some(oldest) = self.order.pop_front() else {
                break;
            };
            if let Some(entry) = self.entries.remove(&oldest) {
                self.total_bytes = self.total_bytes.saturating_sub(entry.bytes.len());
            }
            if let Some(path) = self.temp_files.remove(&oldest) {
                self.tracked_temp_paths.remove(&path);
                let _ = std::fs::remove_file(path);
            }
        }
    }

    fn remove_all_temp_files(&mut self) {
        self.temp_files.clear();
        for path in self.tracked_temp_paths.drain() {
            let _ = std::fs::remove_file(path);
        }
    }
}

/// Thread-safe, bounded LRU in-memory attachment cache scoped strictly by
/// `(server_url, identity, attachment_id, variant)` — never by bearer tokens.
///
/// Tracks a monotonic generation bumped on every [`AttachmentCache::clear`] so
/// in-flight downloads from a previous connection epoch cannot repopulate the
/// cache after a server or identity switch. Any materialized `0600` preview
/// temp files are deterministically deleted on eviction, [`Self::clear`], and
/// [`Drop`].
pub struct AttachmentCache {
    inner: Mutex<CacheInner>,
}

impl Drop for AttachmentCache {
    fn drop(&mut self) {
        if let Ok(mut inner) = self.inner.lock() {
            inner.remove_all_temp_files();
        }
    }
}

impl Default for AttachmentCache {
    fn default() -> Self {
        Self::new(DEFAULT_CACHE_MAX_BYTES, DEFAULT_CACHE_MAX_ENTRIES)
    }
}

impl AttachmentCache {
    /// Creates an empty cache capped at `max_bytes` total payload bytes and
    /// `max_entries` items.
    pub fn new(max_bytes: usize, max_entries: usize) -> Self {
        Self {
            inner: Mutex::new(CacheInner {
                entries: HashMap::new(),
                order: VecDeque::new(),
                temp_files: HashMap::new(),
                tracked_temp_paths: HashSet::new(),
                total_bytes: 0,
                max_bytes,
                max_entries,
                generation: 0,
            }),
        }
    }

    /// Returns `true` when `(server_url, identity, id, variant)` is already cached.
    pub fn contains(
        &self,
        server_url: &str,
        identity: &str,
        id: &str,
        variant: AttachmentVariant,
    ) -> bool {
        if !is_valid_attachment_id(id) {
            return false;
        }
        let key = CacheKey::new(server_url, identity, id, variant);
        self.inner
            .lock()
            .map(|inner| inner.entries.contains_key(&key))
            .unwrap_or(false)
    }

    /// Writes `bytes` to a private `0600` temp file tied to this cache scope and
    /// tracks it for deterministic deletion on eviction, clear, or drop.
    pub fn materialize_temp_file(
        &self,
        server_url: &str,
        identity: &str,
        id: &str,
        variant: AttachmentVariant,
        bytes: &[u8],
        mime_type: &str,
    ) -> std::io::Result<PathBuf> {
        if !is_valid_attachment_id(id) {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "invalid attachment id",
            ));
        }
        let ext = match normalize_image_mime_type(mime_type) {
            Some("image/png") => "png",
            Some("image/jpeg") => "jpg",
            Some("image/webp") => "webp",
            Some("image/gif") => "gif",
            _ => "bin",
        };
        let seq = ID_COUNTER.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join("mumbo-linux-previews");
        std::fs::create_dir_all(&dir)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700));
        }
        let path = dir.join(format!(
            "preview-{}-{}-{}-{}.{ext}",
            std::process::id(),
            variant.as_query_value(),
            id,
            seq
        ));
        let mut opts = std::fs::OpenOptions::new();
        opts.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        use std::io::Write;
        let mut file = opts.open(&path)?;
        if let Err(err) = file.write_all(bytes).and_then(|_| file.flush()) {
            let _ = std::fs::remove_file(&path);
            return Err(err);
        }
        drop(file);

        let key = CacheKey::new(server_url, identity, id, variant);
        let mut inner = self
            .inner
            .lock()
            .map_err(|_| std::io::Error::other("attachment cache lock poisoned"))?;
        if let Some(prev) = inner.temp_files.insert(key, path.clone()) {
            inner.tracked_temp_paths.remove(&prev);
            let _ = std::fs::remove_file(prev);
        }
        inner.tracked_temp_paths.insert(path.clone());
        Ok(path)
    }

    /// Deletes all tracked `0600` temp preview files without clearing in-memory bytes.
    pub fn cleanup_temp_files(&self) {
        if let Ok(mut inner) = self.inner.lock() {
            inner.remove_all_temp_files();
        }
    }

    /// Returns the number of currently tracked temp preview files.
    pub fn tracked_temp_file_count(&self) -> usize {
        self.inner
            .lock()
            .map(|i| i.tracked_temp_paths.len())
            .unwrap_or(0)
    }

    /// Returns the current monotonic cache generation counter.
    pub fn generation(&self) -> u64 {
        self.inner.lock().map(|i| i.generation).unwrap_or(0)
    }

    /// Returns a cached attachment entry and promotes it to MRU.
    pub fn get(
        &self,
        server_url: &str,
        identity: &str,
        id: &str,
        variant: AttachmentVariant,
    ) -> Option<CachedAttachment> {
        if !is_valid_attachment_id(id) {
            return None;
        }
        let key = CacheKey::new(server_url, identity, id, variant);
        let mut inner = self.inner.lock().ok()?;
        let entry = inner.entries.get(&key)?.clone();
        inner.touch(&key);
        Some(entry)
    }

    /// Returns the stored `ETag` for `(server_url, identity, id, variant)` without cloning bytes.
    pub fn etag(
        &self,
        server_url: &str,
        identity: &str,
        id: &str,
        variant: AttachmentVariant,
    ) -> Option<String> {
        if !is_valid_attachment_id(id) {
            return None;
        }
        let key = CacheKey::new(server_url, identity, id, variant);
        let inner = self.inner.lock().ok()?;
        inner.entries.get(&key)?.etag.clone()
    }

    /// Inserts or replaces an entry unconditionally at the current generation.
    #[allow(clippy::too_many_arguments)]
    pub fn insert(
        &self,
        server_url: &str,
        identity: &str,
        id: &str,
        variant: AttachmentVariant,
        bytes: Vec<u8>,
        mime_type: String,
        etag: Option<String>,
    ) {
        if !is_valid_attachment_id(id) || bytes.is_empty() {
            return;
        }
        let Ok(mut inner) = self.inner.lock() else {
            return;
        };
        let gen = inner.generation;
        Self::insert_locked(
            &mut inner, gen, server_url, identity, id, variant, bytes, mime_type, etag,
        );
    }

    /// Atomically inserts only if `expected_generation` still matches the
    /// cache's current generation (prevents stale in-flight writes after `clear()`).
    #[allow(clippy::too_many_arguments)]
    pub fn insert_if_generation(
        &self,
        expected_generation: u64,
        server_url: &str,
        identity: &str,
        id: &str,
        variant: AttachmentVariant,
        bytes: Vec<u8>,
        mime_type: String,
        etag: Option<String>,
    ) -> bool {
        if !is_valid_attachment_id(id) || bytes.is_empty() {
            return false;
        }
        let Ok(mut inner) = self.inner.lock() else {
            return false;
        };
        Self::insert_locked(
            &mut inner,
            expected_generation,
            server_url,
            identity,
            id,
            variant,
            bytes,
            mime_type,
            etag,
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn insert_locked(
        inner: &mut CacheInner,
        expected_generation: u64,
        server_url: &str,
        identity: &str,
        id: &str,
        variant: AttachmentVariant,
        bytes: Vec<u8>,
        mime_type: String,
        etag: Option<String>,
    ) -> bool {
        if inner.generation != expected_generation {
            return false;
        }
        if inner.max_entries == 0 || bytes.len() > inner.max_bytes {
            return false;
        }
        let key = CacheKey::new(server_url, identity, id, variant);
        let _ = inner.remove_key(&key);
        inner.total_bytes = inner.total_bytes.saturating_add(bytes.len());
        inner.entries.insert(
            key.clone(),
            CachedAttachment {
                bytes,
                mime_type,
                etag,
            },
        );
        inner.order.push_back(key);
        inner.evict_to_budget();
        true
    }

    /// Removes `(server_url, identity, id, variant)` from the cache if present.
    pub fn remove(&self, server_url: &str, identity: &str, id: &str, variant: AttachmentVariant) {
        let key = CacheKey::new(server_url, identity, id, variant);
        if let Ok(mut inner) = self.inner.lock() {
            let _ = inner.remove_key(&key);
        }
    }

    /// Clears all cached entries and bumps the generation counter so any
    /// in-flight downloads from before the clear cannot re-insert stale data.
    pub fn clear(&self) {
        if let Ok(mut inner) = self.inner.lock() {
            inner.entries.clear();
            inner.order.clear();
            inner.remove_all_temp_files();
            inner.total_bytes = 0;
            inner.generation = inner.generation.wrapping_add(1);
        }
    }

    /// Returns the number of cached entries.
    pub fn len(&self) -> usize {
        self.inner.lock().map(|i| i.entries.len()).unwrap_or(0)
    }

    /// Returns `true` when no entries are cached.
    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    /// Returns the total byte size of cached payloads.
    pub fn total_bytes(&self) -> usize {
        self.inner.lock().map(|i| i.total_bytes).unwrap_or(0)
    }
}

/// Executes a scoped, generation-guarded cache fetch with `If-None-Match`
/// revalidation and a single unconditional retry if a `304 NotModified` entry
/// was evicted concurrently between `etag()` and receiving the response.
#[allow(clippy::too_many_arguments)]
pub fn fetch_attachment_with_cache<F>(
    cache: &AttachmentCache,
    expected_generation: u64,
    server_url: &str,
    identity: &str,
    attachment_id: &str,
    variant: AttachmentVariant,
    mut downloader: F,
) -> Result<(Vec<u8>, String), String>
where
    F: FnMut(Option<&str>) -> Result<AttachmentDownloadResult, String>,
{
    if !is_valid_attachment_id(attachment_id) {
        return Err("Invalid attachment identifier.".to_string());
    }
    if cache.generation() != expected_generation {
        return Err("Connection changed while loading attachment.".to_string());
    }

    let existing_etag = cache.etag(server_url, identity, attachment_id, variant);
    match downloader(existing_etag.as_deref())? {
        AttachmentDownloadResult::Data {
            bytes,
            mime_type,
            etag,
        } => {
            cache.insert_if_generation(
                expected_generation,
                server_url,
                identity,
                attachment_id,
                variant,
                bytes.clone(),
                mime_type.clone(),
                etag,
            );
            Ok((bytes, mime_type))
        }
        AttachmentDownloadResult::NotModified => {
            if let Some(cached) = cache.get(server_url, identity, attachment_id, variant) {
                return Ok((cached.bytes, cached.mime_type));
            }
            if existing_etag.is_none() {
                return Err("Server returned 304 Not Modified without a cached entry.".to_string());
            }
            if cache.generation() != expected_generation {
                return Err("Connection changed while loading attachment.".to_string());
            }
            // Retry once unconditionally without If-None-Match after in-flight eviction.
            match downloader(None)? {
                AttachmentDownloadResult::Data {
                    bytes,
                    mime_type,
                    etag,
                } => {
                    cache.insert_if_generation(
                        expected_generation,
                        server_url,
                        identity,
                        attachment_id,
                        variant,
                        bytes.clone(),
                        mime_type.clone(),
                        etag,
                    );
                    Ok((bytes, mime_type))
                }
                AttachmentDownloadResult::NotModified => {
                    Err("Cached attachment expired.".to_string())
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const VALID_ID_1: &str = "att_0123456789abcdef0123456789abcdef";
    const VALID_ID_2: &str = "att_fedcba9876543210fedcba9876543210";
    const VALID_ID_3: &str = "att_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";

    #[test]
    fn validates_attachment_ids_strictly() {
        assert!(is_valid_attachment_id(VALID_ID_1));
        assert!(is_valid_attachment_id(VALID_ID_2));
        assert!(!is_valid_attachment_id(""));
        assert!(!is_valid_attachment_id(
            "att_0123456789ABCDEF0123456789ABCDEF"
        ));
        assert!(!is_valid_attachment_id("att_0123456789abcdef"));
        assert!(!is_valid_attachment_id(
            "att_0123456789abcdef0123456789abcdef0"
        ));
        assert!(!is_valid_attachment_id(
            "msg_0123456789abcdef0123456789abcdef"
        ));
        assert!(!is_valid_attachment_id(
            "../att_0123456789abcdef0123456789abcdef"
        ));
        assert!(!is_valid_attachment_id(
            "att_0123456789abcdef0123456789abcdeg"
        ));
    }

    #[test]
    fn validates_and_sniffs_image_mime_types_rejecting_svg_and_html() {
        assert_eq!(
            normalize_image_mime_type("image/png; charset=binary"),
            Some("image/png")
        );
        assert_eq!(normalize_image_mime_type("IMAGE/JPEG"), Some("image/jpeg"));
        assert_eq!(normalize_image_mime_type("image/webp"), Some("image/webp"));
        assert_eq!(normalize_image_mime_type("image/gif"), Some("image/gif"));
        assert_eq!(normalize_image_mime_type("image/svg+xml"), None);
        assert_eq!(normalize_image_mime_type("text/html"), None);
        assert!(!is_allowed_image_mime_type("application/octet-stream"));

        assert_eq!(
            sniff_image_mime(&[0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A, 0]),
            Some("image/png")
        );
        assert_eq!(
            sniff_image_mime(&[0xFF, 0xD8, 0xFF, 0xE0]),
            Some("image/jpeg")
        );
        assert_eq!(sniff_image_mime(b"GIF89a\x01\x00"), Some("image/gif"));
        assert_eq!(
            sniff_image_mime(b"RIFF\x24\x00\x00\x00WEBPVP8 "),
            Some("image/webp")
        );
        assert_eq!(
            sniff_image_mime(b"<svg xmlns='http://www.w3.org/2000/svg'>"),
            None
        );
        assert_eq!(sniff_image_mime(b"<!DOCTYPE html><html>"), None);
    }

    #[test]
    fn detects_animated_vs_static_gif() {
        // Minimal 1-frame GIF89a.
        let static_gif = [
            b'G', b'I', b'F', b'8', b'9', b'a', 1, 0, 1, 0, 0x00, 0, 0, // header + LSD
            0x2C, 0, 0, 0, 0, 1, 0, 1, 0, 0x00, // image descriptor 1
            2, 2, 0x4C, 0x01, 0x00, // LZW min + 1 sub-block + terminator
            0x3B, // trailer
        ];
        assert!(!is_animated_gif(&static_gif));

        // Minimal 2-frame GIF89a with a Graphic Control Extension before each frame.
        let animated_gif = [
            b'G', b'I', b'F', b'8', b'9', b'a', 1, 0, 1, 0, 0x00, 0, 0, // header + LSD
            0x21, 0xF9, 4, 0, 10, 0, 0, 0, // GCE
            0x2C, 0, 0, 0, 0, 1, 0, 1, 0, 0x00, // frame 1
            2, 2, 0x4C, 0x01, 0x00, // data
            0x21, 0xF9, 4, 0, 10, 0, 0, 0, // GCE 2
            0x2C, 0, 0, 0, 0, 1, 0, 1, 0, 0x00, // frame 2
            2, 2, 0x4C, 0x01, 0x00, // data
            0x3B, // trailer
        ];
        assert!(is_animated_gif(&animated_gif));
        assert!(!is_animated_gif(b"GIF89a"));
    }

    #[test]
    fn sanitizes_filenames_and_builds_multipart_body() {
        assert_eq!(
            sanitize_filename_with_ext("/tmp/evil\"name\r\n.png", "jpg"),
            "evilname.jpg"
        );
        assert_eq!(
            sanitize_upload_filename("../../../weird/photo\"1.JPEG", "image/jpeg"),
            "photo1.jpeg"
        );
        assert_eq!(sanitize_upload_filename("////", "image/png"), "image.png");

        let payload = [0x89u8, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A];
        let upload = build_multipart_upload_body(
            &payload,
            "dir/snap\"shot\r\n.png",
            "image/png",
            Some("chan-1"),
            "test-boundary-123",
        )
        .expect("multipart");
        assert_eq!(
            upload.content_type,
            "multipart/form-data; boundary=test-boundary-123"
        );
        let text = String::from_utf8_lossy(&upload.body);
        assert!(text.contains("--test-boundary-123\r\n"));
        assert!(text.contains("name=\"channel_id\"\r\n\r\nchan-1\r\n"));
        assert!(text.contains("name=\"file\"; filename=\"snapshot.png\"\r\n"));
        assert!(text.contains("Content-Type: image/png\r\n\r\n"));
        assert!(text.ends_with("\r\n--test-boundary-123--\r\n"));

        // Rejects SVG, empty, oversized, and header injection in channel_id/boundary.
        assert!(
            build_multipart_upload_body(&payload, "x.svg", "image/svg+xml", None, "b").is_err()
        );
        assert!(build_multipart_upload_body(&[], "x.png", "image/png", None, "b").is_err());
        assert!(build_multipart_upload_body(
            &payload,
            "x.png",
            "image/png",
            Some("c\r\nX: 1"),
            "b"
        )
        .is_err());
        assert!(
            build_multipart_upload_body(&payload, "x.png", "image/png", None, "b\r\n").is_err()
        );
    }

    #[test]
    fn computes_scaled_dimensions_and_formats_sizes() {
        assert_eq!(compute_scaled_dimensions(800, 600, 2048), (800, 600));
        assert_eq!(compute_scaled_dimensions(4096, 2048, 2048), (2048, 1024));
        assert_eq!(compute_scaled_dimensions(1000, 4000, 2048), (512, 2048));
        assert_eq!(compute_scaled_dimensions(0, 0, 2048), (1, 1));
        assert_eq!(format_byte_size(840), "840 B");
        assert_eq!(format_byte_size(512 * 1024), "512 KB");
        assert_eq!(format_byte_size(1_468_006), "1.4 MB");
    }

    #[test]
    fn cache_evicts_lru_by_entry_count_and_byte_budget() {
        let srv = "http://127.0.0.1:8080";
        let user = "alice";
        let cache = AttachmentCache::new(10, 2);
        cache.insert(
            srv,
            user,
            VALID_ID_1,
            AttachmentVariant::Thumb,
            vec![1, 2, 3, 4],
            "image/png".to_string(),
            Some("\"etag-1\"".to_string()),
        );
        cache.insert(
            srv,
            user,
            VALID_ID_2,
            AttachmentVariant::Thumb,
            vec![5, 6, 7, 8],
            "image/jpeg".to_string(),
            Some("\"etag-2\"".to_string()),
        );
        assert_eq!(cache.len(), 2);
        assert_eq!(cache.total_bytes(), 8);
        assert_eq!(
            cache
                .etag(srv, user, VALID_ID_1, AttachmentVariant::Thumb)
                .as_deref(),
            Some("\"etag-1\"")
        );

        // Promote VALID_ID_1 so VALID_ID_2 becomes LRU.
        assert!(cache
            .get(srv, user, VALID_ID_1, AttachmentVariant::Thumb)
            .is_some());
        cache.insert(
            srv,
            user,
            VALID_ID_3,
            AttachmentVariant::Thumb,
            vec![9, 10, 11, 12],
            "image/webp".to_string(),
            None,
        );
        assert_eq!(cache.len(), 2);
        assert!(cache
            .get(srv, user, VALID_ID_2, AttachmentVariant::Thumb)
            .is_none());
        assert!(cache
            .get(srv, user, VALID_ID_1, AttachmentVariant::Thumb)
            .is_some());
        assert!(cache
            .get(srv, user, VALID_ID_3, AttachmentVariant::Thumb)
            .is_some());

        // Oversized single entry and invalid IDs are rejected without wiping cache.
        cache.insert(
            srv,
            user,
            VALID_ID_2,
            AttachmentVariant::Original,
            vec![0; 11],
            "image/png".to_string(),
            None,
        );
        cache.insert(
            srv,
            user,
            "bad-id",
            AttachmentVariant::Thumb,
            vec![1],
            "image/png".to_string(),
            None,
        );
        assert_eq!(cache.len(), 2);

        // Byte-budget eviction removes oldest until within 10 bytes.
        cache.insert(
            srv,
            user,
            VALID_ID_2,
            AttachmentVariant::Original,
            vec![7; 8],
            "image/png".to_string(),
            None,
        );
        assert!(cache.total_bytes() <= 10);
        assert_eq!(cache.len(), 1);
        assert!(cache
            .get(srv, user, VALID_ID_2, AttachmentVariant::Original)
            .is_some());

        // Clear bumps generation and empties entries.
        let gen_before = cache.generation();
        cache.clear();
        assert!(cache.is_empty());
        assert_eq!(cache.total_bytes(), 0);
        assert!(cache.generation() > gen_before);
    }

    #[test]
    fn cache_isolates_scopes_and_rejects_stale_generation_inserts() {
        let cache = AttachmentCache::new(1024, 16);
        cache.insert(
            "http://server-a:8080/",
            "alice",
            VALID_ID_1,
            AttachmentVariant::Thumb,
            vec![1, 2, 3],
            "image/png".to_string(),
            Some("\"a\"".to_string()),
        );
        // Same ID on different server or different identity must NOT leak.
        assert!(cache
            .get(
                "http://server-b:8080",
                "alice",
                VALID_ID_1,
                AttachmentVariant::Thumb
            )
            .is_none());
        assert!(cache
            .get(
                "http://server-a:8080",
                "bob",
                VALID_ID_1,
                AttachmentVariant::Thumb
            )
            .is_none());
        // Normalized trailing slash and ASCII case match same server scope.
        assert_eq!(
            cache
                .get(
                    "HTTP://SERVER-A:8080",
                    "alice",
                    VALID_ID_1,
                    AttachmentVariant::Thumb
                )
                .map(|c| c.bytes),
            Some(vec![1, 2, 3])
        );

        let stale_gen = cache.generation();
        cache.clear();
        assert!(!cache.insert_if_generation(
            stale_gen,
            "http://server-a:8080",
            "alice",
            VALID_ID_1,
            AttachmentVariant::Thumb,
            vec![9, 9, 9],
            "image/png".to_string(),
            None,
        ));
        assert!(cache.is_empty());
    }

    #[test]
    fn fetch_attachment_retries_unconditionally_after_304_eviction_race() {
        let cache = AttachmentCache::new(1024, 16);
        let srv = "http://127.0.0.1:8080";
        let user = "alice";
        cache.insert(
            srv,
            user,
            VALID_ID_1,
            AttachmentVariant::Original,
            vec![1, 2, 3],
            "image/png".to_string(),
            Some("\"v1\"".to_string()),
        );
        let gen = cache.generation();

        let mut seen_etags = Vec::new();
        let res = fetch_attachment_with_cache(
            &cache,
            gen,
            srv,
            user,
            VALID_ID_1,
            AttachmentVariant::Original,
            |if_none_match| {
                seen_etags.push(if_none_match.map(str::to_string));
                if if_none_match.is_some() {
                    // Simulate concurrent eviction between etag() lookup and 304 return.
                    cache.remove(srv, user, VALID_ID_1, AttachmentVariant::Original);
                    Ok(AttachmentDownloadResult::NotModified)
                } else {
                    Ok(AttachmentDownloadResult::Data {
                        bytes: vec![4, 5, 6, 7],
                        mime_type: "image/png".to_string(),
                        etag: Some("\"v2\"".to_string()),
                    })
                }
            },
        )
        .expect("retry succeeds");

        assert_eq!(seen_etags, vec![Some("\"v1\"".to_string()), None]);
        assert_eq!(res, (vec![4, 5, 6, 7], "image/png".to_string()));
        assert_eq!(
            cache
                .etag(srv, user, VALID_ID_1, AttachmentVariant::Original)
                .as_deref(),
            Some("\"v2\"")
        );
    }

    #[test]
    fn dtos_round_trip_openapi_json_shapes() {
        let att_json = r#"{
            "id":"att_0123456789abcdef0123456789abcdef",
            "mime_type":"image/jpeg",
            "width":1600,
            "height":1000,
            "size_bytes":1468006,
            "url":"/api/v1/attachments/att_0123456789abcdef0123456789abcdef?variant=original",
            "thumb_url":"/api/v1/attachments/att_0123456789abcdef0123456789abcdef?variant=thumb",
            "created_at":"2026-12-25T00:00:00Z"
        }"#;
        let att: AttachmentResponse = serde_json::from_str(att_json).expect("decode attachment");
        assert_eq!(att.id, VALID_ID_1);
        assert_eq!(att.width, 1600);
        assert_eq!(att.expires_at, None);

        let list_json = r#"{
            "messages":[{
                "id":"m1",
                "seq":42,
                "client_msg_id":"11111111-2222-4333-8444-555555555555",
                "scope":"channel",
                "channel_id":"root",
                "sender_identity":"alice",
                "sender_display_name":"Alice",
                "body":"",
                "format":"plain",
                "attachment_ids":["att_0123456789abcdef0123456789abcdef"],
                "created_at":"2026-12-25T00:00:00Z"
            }],
            "has_more":false
        }"#;
        let list: MessageListResponse = serde_json::from_str(list_json).expect("decode list");
        assert_eq!(list.messages.len(), 1);
        assert_eq!(
            list.messages[0].attachment_ids,
            vec![VALID_ID_1.to_string()]
        );
        assert!(!list.has_more);

        let id_a = generate_client_msg_id();
        let id_b = generate_client_msg_id();
        assert_ne!(id_a, id_b);
        assert_eq!(id_a.len(), 36);
        assert_eq!(&id_a[14..15], "4");
    }

    #[test]
    fn compute_aspect_fit_preserves_ratio_and_bounds() {
        // 16:9 landscape scales to max width 280.
        assert_eq!(
            compute_aspect_fit_dimensions(
                640,
                360,
                INLINE_IMAGE_MAX_WIDTH,
                INLINE_IMAGE_MAX_HEIGHT
            ),
            Some((280, 158))
        );
        // 9:16 portrait scales to max height 240.
        assert_eq!(
            compute_aspect_fit_dimensions(
                300,
                520,
                INLINE_IMAGE_MAX_WIDTH,
                INLINE_IMAGE_MAX_HEIGHT
            ),
            Some((138, 240))
        );
        // Square scales to min(280, 240) = 240.
        assert_eq!(
            compute_aspect_fit_dimensions(
                360,
                360,
                INLINE_IMAGE_MAX_WIDTH,
                INLINE_IMAGE_MAX_HEIGHT
            ),
            Some((240, 240))
        );
        // Smaller images never upscale past 1x.
        assert_eq!(
            compute_aspect_fit_dimensions(120, 80, INLINE_IMAGE_MAX_WIDTH, INLINE_IMAGE_MAX_HEIGHT),
            Some((120, 80))
        );
        // Pending composer tile respects 84x58 bounds.
        assert_eq!(
            compute_aspect_fit_dimensions(
                640,
                360,
                PENDING_TILE_MAX_WIDTH,
                PENDING_TILE_MAX_HEIGHT
            ),
            Some((84, 47))
        );
        assert_eq!(
            compute_aspect_fit_dimensions(
                300,
                520,
                PENDING_TILE_MAX_WIDTH,
                PENDING_TILE_MAX_HEIGHT
            ),
            Some((33, 58))
        );
        // Zero dimensions rejected cleanly.
        assert_eq!(
            compute_aspect_fit_dimensions(0, 200, INLINE_IMAGE_MAX_WIDTH, INLINE_IMAGE_MAX_HEIGHT),
            None
        );
        assert_eq!(
            compute_aspect_fit_dimensions(200, 0, INLINE_IMAGE_MAX_WIDTH, INLINE_IMAGE_MAX_HEIGHT),
            None
        );
        assert_eq!(compute_aspect_fit_dimensions(200, 200, 0, 240), None);
    }

    #[test]
    fn resolves_image_dimensions_and_cleans_up_0600_temp_files() {
        // Minimal PNG header (640x360)
        let mut png = vec![
            0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13, b'I', b'H', b'D', b'R',
        ];
        png.extend_from_slice(&640u32.to_be_bytes());
        png.extend_from_slice(&360u32.to_be_bytes());
        assert_eq!(resolve_image_dimensions_from_bytes(&png), Some((640, 360)));

        // Minimal GIF header (320x240)
        let mut gif = b"GIF89a".to_vec();
        gif.extend_from_slice(&320u16.to_le_bytes());
        gif.extend_from_slice(&240u16.to_le_bytes());
        assert_eq!(resolve_image_dimensions_from_bytes(&gif), Some((320, 240)));

        let (win_w, win_h) = compute_gallery_window_size(640, 360, 680, 500, 900, 640);
        assert_eq!((win_w, win_h), (688, 500));

        let cache = AttachmentCache::new(1024, 8);
        let path = cache
            .materialize_temp_file(
                "http://127.0.0.1:8080",
                "alice",
                VALID_ID_1,
                AttachmentVariant::Original,
                &png,
                "image/png",
            )
            .expect("materialize");
        assert!(path.exists());
        assert_eq!(cache.tracked_temp_file_count(), 1);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(&path).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode, 0o600);
        }
        cache.clear();
        assert!(!path.exists());
        assert_eq!(cache.tracked_temp_file_count(), 0);
    }
}
