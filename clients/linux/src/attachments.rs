//! Headless image attachment DTOs, validators, multipart encoder, and bounded
//! in-memory LRU cache for the Mumbo Linux client (`protocol/openapi.yaml`).
//!
//! This module contains zero GTK/GLib dependencies so all logic and unit tests
//! run offline with `--no-default-features`.

use std::collections::{HashMap, HashSet, VecDeque};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};

/// Maximum image upload size enforced by the server (`10 MiB`).
pub const MAX_UPLOAD_BYTES: usize = 10 * 1024 * 1024;
/// Maximum binary download cap for attachment payloads (`12 MiB`).
pub const MAX_ATTACHMENT_DOWNLOAD_BYTES: usize = 12 * 1024 * 1024;
/// Maximum Live Photo companion video size enforced by the server (`15 MiB`).
pub const MAX_LIVE_VIDEO_BYTES: usize = 15 * 1024 * 1024;
/// Maximum binary download cap for Live Photo companion video (`15 MiB` + safety cap).
pub const MAX_LIVE_VIDEO_DOWNLOAD_BYTES: usize = MAX_LIVE_VIDEO_BYTES + 64 * 1024;
/// Maximum Live Photo companion video duration in milliseconds (`6000 ms`).
pub const MAX_LIVE_VIDEO_DURATION_MS: u64 = 6_000;
/// Sentinel token preserved across downloader error boundaries so
/// `AttachmentCache` transitions `410 Gone` (`attachment_expired`) to terminal
/// [`OriginalDownloadState::Expired`].
pub const ATTACHMENT_EXPIRED_SENTINEL: &str = "attachment_expired";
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
/// Default bounded byte budget for the `0700`/`0600` temp-disk `.original` cache (`128 MiB`).
pub const DEFAULT_DISK_CACHE_MAX_BYTES: usize = 128 * 1024 * 1024;
/// Default bounded entry budget for the `0700`/`0600` temp-disk `.original` cache.
pub const DEFAULT_DISK_CACHE_MAX_ENTRIES: usize = 128;
/// Maximum concurrent eager background `.original` downloads (matches Apple benchmark `#555`).
pub const DEFAULT_MAX_CONCURRENT_EAGER_DOWNLOADS: usize = 4;
/// Prefix for private per-instance/per-epoch temp preview directories.
const DISK_CACHE_DIR_PREFIX: &str = "mumbo-linux-previews-";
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

/// Allowlisted plaintext Live Photo companion video MIME types.
pub const ALLOWED_LIVE_VIDEO_MIME_TYPES: &[&str] = &["video/mp4", "video/quicktime"];

static ID_COUNTER: AtomicU64 = AtomicU64::new(1);
static CACHE_INSTANCE_COUNTER: AtomicU64 = AtomicU64::new(1);

/// Per-attachment `.original` download lifecycle state mirroring Apple's
/// `MumboOriginalDownloadState` (`docs/ui-reference/imessage-chat/README.md` §6).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OriginalDownloadState {
    Idle,
    Downloading,
    Ready(PathBuf),
    Failed(String),
    Expired,
}

impl OriginalDownloadState {
    /// Returns `true` when in [`Self::Idle`].
    pub fn is_idle(&self) -> bool {
        matches!(self, Self::Idle)
    }

    /// Returns `true` when in [`Self::Downloading`].
    pub fn is_downloading(&self) -> bool {
        matches!(self, Self::Downloading)
    }

    /// Returns `true` when in [`Self::Ready`].
    pub fn is_ready(&self) -> bool {
        matches!(self, Self::Ready(_))
    }

    /// Returns `true` when in [`Self::Failed`].
    pub fn is_failed(&self) -> bool {
        matches!(self, Self::Failed(_))
    }

    /// Returns `true` when in terminal [`Self::Expired`] (`410 Gone`).
    pub fn is_expired(&self) -> bool {
        matches!(self, Self::Expired)
    }

    /// Returns the local `0600` disk file path when [`Self::Ready`].
    pub fn ready_path(&self) -> Option<&Path> {
        match self {
            Self::Ready(path) => Some(path.as_path()),
            _ => None,
        }
    }

    /// Returns the sanitized failure message when [`Self::Failed`].
    pub fn failure_message(&self) -> Option<&str> {
        match self {
            Self::Failed(msg) => Some(msg.as_str()),
            _ => None,
        }
    }

    /// Returns `true` only when the full-resolution file is ready on local disk.
    pub fn can_open_quick_look(&self) -> bool {
        self.is_ready()
    }
}

/// Snapshot emitted whenever an attachment's `.original` download state changes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OriginalDownloadStateChange {
    pub attachment_id: String,
    pub state: OriginalDownloadState,
}

/// Pure, offline-testable policy governing click/tap and `Space` Quick Look opening.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum QuickLookOpenGate {
    Allowed(PathBuf),
    BlockedDownloading,
    BlockedNotReady,
    BlockedExpired,
    RetryRequired(String),
}

impl QuickLookOpenGate {
    /// Returns `true` only when Quick Look may open immediately from local disk.
    pub fn is_allowed(&self) -> bool {
        matches!(self, Self::Allowed(_))
    }

    /// Evaluates open gating for the given [`OriginalDownloadState`].
    pub fn evaluate(state: &OriginalDownloadState) -> Self {
        match state {
            OriginalDownloadState::Ready(path) => Self::Allowed(path.clone()),
            OriginalDownloadState::Downloading => Self::BlockedDownloading,
            OriginalDownloadState::Idle => Self::BlockedNotReady,
            OriginalDownloadState::Expired => Self::BlockedExpired,
            OriginalDownloadState::Failed(reason) => Self::RetryRequired(reason.clone()),
        }
    }
}

/// Download callback invoked on background worker threads for eager `.original` fetches.
/// Receives `(attachment_id, if_none_match_etag)` and returns [`AttachmentDownloadResult`].
pub type OriginalDownloaderFn =
    Arc<dyn Fn(&str, Option<&str>) -> Result<AttachmentDownloadResult, String> + Send + Sync>;

/// Observer callback invoked strictly **outside** [`AttachmentCache`] mutex locks.
pub type OriginalStateObserver = Arc<dyn Fn(&OriginalDownloadStateChange) + Send + Sync>;

/// Returns `true` when `raw` signals an expired attachment (`410 Gone` / `attachment_expired`).
pub fn is_attachment_expired_message(raw: &str) -> bool {
    let lower = raw.to_ascii_lowercase();
    lower.contains(ATTACHMENT_EXPIRED_SENTINEL)
        || lower.contains("410 gone")
        || lower.contains("media expired")
}

/// Maps raw download errors to concise, secret-free user-facing messages.
/// Never echoes raw URLs, bearer tokens, JWTs, headers, or server bodies.
pub fn sanitize_original_download_error(raw: &str) -> String {
    if is_attachment_expired_message(raw) {
        return "Media expired".to_string();
    }
    let lower = raw.to_ascii_lowercase();
    if lower.contains("timeout") || lower.contains("timed out") {
        return "Request timed out".to_string();
    }
    if lower.contains("connection reset")
        || lower.contains("broken pipe")
        || lower.contains("network is unreachable")
        || lower.contains("connection lost")
        || lower.contains("unexpected eof")
        || lower.contains("not connected")
    {
        return "Network connection lost".to_string();
    }
    if lower.contains("dns")
        || lower.contains("failed to lookup")
        || lower.contains("connection refused")
        || lower.contains("unable to reach")
        || lower.contains("cannot connect")
        || lower.contains("name or service not known")
    {
        return "Unable to reach server".to_string();
    }
    if lower.contains("too large") || lower.contains("exceeds") || lower.contains("limit") {
        return "Image exceeds local cache limit.".to_string();
    }
    if lower.contains("save")
        || lower.contains("permission")
        || lower.contains("disk")
        || lower.contains("no space")
    {
        return "Could not save image locally".to_string();
    }
    if lower.contains("invalid attachment") {
        return "Invalid image identifier".to_string();
    }
    if lower.contains("unsupported mime") || lower.contains("not a supported image") {
        return "Unsupported image format".to_string();
    }
    "Download failed".to_string()
}

/// Attachment download variant (`GET /api/v1/attachments/{id}?variant=...`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum AttachmentVariant {
    Original,
    Thumb,
    #[serde(rename = "live_video")]
    LiveVideo,
}

impl AttachmentVariant {
    /// Returns the query string value expected by the control plane.
    pub const fn as_query_value(self) -> &'static str {
        match self {
            Self::Original => "original",
            Self::Thumb => "thumb",
            Self::LiveVideo => "live_video",
        }
    }
}

/// Response payload returned by `POST /api/v1/attachments` (`201 Created`) and
/// `PUT /api/v1/attachments/{id}/live-video` (`200 OK`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AttachmentResponse {
    pub id: String,
    pub mime_type: String,
    pub width: u32,
    pub height: u32,
    pub size_bytes: u64,
    pub url: String,
    pub thumb_url: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub is_hdr: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hdr_format: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub media_kind: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub live_video_mime_type: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub live_video_size_bytes: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub live_video_etag: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub live_video_duration_ms: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub live_video_url: Option<String>,
    pub created_at: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_at: Option<String>,
}

impl AttachmentResponse {
    /// Returns `true` when the server flagged this attachment as preserving HDR gain-map data.
    pub fn is_hdr_image(&self) -> bool {
        self.is_hdr.unwrap_or(false)
    }

    /// Returns `true` when this attachment carries a Live Photo companion video.
    pub fn is_live_photo(&self) -> bool {
        self.media_kind
            .as_deref()
            .is_some_and(|k| k.eq_ignore_ascii_case("live_photo"))
    }
}

/// Pure headless visibility flags for `HDR` and `LIVE` badges.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AttachmentBadgeVisibility {
    pub show_hdr: bool,
    pub show_live: bool,
}

/// Computes `HDR` / `LIVE` badge visibility matching `docs/ui-reference/hdr-and-live-photos/`.
/// Expired media hides both badges so only the calm placeholder renders.
pub fn attachment_badge_visibility(
    meta: Option<&AttachmentResponse>,
    is_expired: bool,
) -> AttachmentBadgeVisibility {
    if is_expired {
        return AttachmentBadgeVisibility {
            show_hdr: false,
            show_live: false,
        };
    }
    match meta {
        Some(m) => AttachmentBadgeVisibility {
            show_hdr: m.is_hdr_image(),
            show_live: m.is_live_photo(),
        },
        None => AttachmentBadgeVisibility {
            show_hdr: false,
            show_live: false,
        },
    }
}

/// Returns `true` when Live Photo video fetch/playback is allowed for this attachment.
/// E2EE channels never fetch or render plaintext companion video blobs.
pub fn is_live_photo_playback_allowed(
    is_e2ee: bool,
    is_expired: bool,
    meta: Option<&AttachmentResponse>,
) -> bool {
    !is_e2ee && !is_expired && meta.is_some_and(AttachmentResponse::is_live_photo)
}

/// Pure headless mute-by-default policy for Live Photo playback.
///
/// Matches `docs/ui-reference/hdr-and-live-photos/README.md` §3:
/// - Playback during an active voice call or while deafened **always** starts muted.
/// - Hover-triggered inline previews also start muted by default.
/// - Explicit user toggle overrides mute only for the current playback session and
///   resets deterministically on `end_playback()`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LivePhotoAudioPolicy {
    pub is_voice_connected: bool,
    pub is_deafened: bool,
    pub is_playing: bool,
    pub has_explicit_user_unmute: bool,
}

impl LivePhotoAudioPolicy {
    pub const fn new(is_voice_connected: bool, is_deafened: bool) -> Self {
        Self {
            is_voice_connected,
            is_deafened,
            is_playing: false,
            has_explicit_user_unmute: false,
        }
    }

    /// Returns `true` when environment state (voice call or deafened) forces muted default.
    pub const fn default_muted(&self) -> bool {
        self.is_voice_connected || self.is_deafened
    }

    /// Starts a playback session, defaulting to muted for hover previews, active voice
    /// calls, or deafened output.
    pub fn begin_playback(&mut self, is_hover_triggered: bool) {
        self.is_playing = true;
        self.has_explicit_user_unmute = !(is_hover_triggered || self.default_muted());
    }

    /// Toggles audio for the current playback session only.
    pub fn toggle_audio(&mut self) -> bool {
        if self.is_playing {
            self.has_explicit_user_unmute = !self.has_explicit_user_unmute;
        }
        self.is_effective_muted()
    }

    /// Ends playback and resets any per-session unmute override.
    pub fn end_playback(&mut self) {
        self.is_playing = false;
        self.has_explicit_user_unmute = false;
    }

    /// Returns `true` when playback audio should currently be muted.
    pub const fn is_effective_muted(&self) -> bool {
        !self.has_explicit_user_unmute
    }

    /// Localized accessibility label for the Live Photo audio toggle button.
    pub const fn toggle_label(&self, is_zh_hans: bool) -> &'static str {
        if self.is_effective_muted() {
            if is_zh_hans {
                "取消静音实况照片"
            } else {
                "Unmute Live Photo"
            }
        } else if is_zh_hans {
            "静音实况照片"
        } else {
            "Mute Live Photo"
        }
    }
}

/// Localized copy for expired-media placeholders (`410 Gone`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ExpiredMediaCopy {
    pub title: &'static str,
    pub retention_line: Option<String>,
}

/// Formats a retention duration in seconds for expired placeholder captions.
pub fn format_retention_duration(seconds: i64, is_zh_hans: bool) -> Option<String> {
    if seconds <= 0 {
        return None;
    }
    if seconds % 86_400 == 0 {
        let days = seconds / 86_400;
        return Some(if is_zh_hans {
            format!("保留期：{days} 天")
        } else {
            format!("Retention: {days}d")
        });
    }
    let hours = (seconds / 3_600).max(1);
    Some(if is_zh_hans {
        format!("保留期：{hours} 小时")
    } else {
        format!("Retention: {hours}h")
    })
}

/// Returns calm localized expired-media copy (`"Media expired"` / `"图片已过期"`).
/// Compact grid tiles omit the retention line to avoid visual clutter.
pub fn expired_media_copy(
    is_zh_hans: bool,
    attachment_retention_seconds: Option<i64>,
    compact: bool,
) -> ExpiredMediaCopy {
    let title = if is_zh_hans {
        "图片已过期"
    } else {
        "Media expired"
    };
    let retention_line = if compact {
        None
    } else {
        attachment_retention_seconds.and_then(|secs| format_retention_duration(secs, is_zh_hans))
    };
    ExpiredMediaCopy {
        title,
        retention_line,
    }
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

fn is_false(b: &bool) -> bool {
    !*b
}

/// Request payload for `POST /api/v1/channels/{id}/messages` and
/// `POST /api/v1/direct-messages/{identity}`.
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
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub mention_identities: Vec<String>,
    #[serde(default, skip_serializing_if = "is_false")]
    pub mention_all: bool,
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
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub mention_identities: Vec<String>,
    #[serde(default, skip_serializing_if = "is_false")]
    pub mention_all: bool,
    pub created_at: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub edited_at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub deleted_at: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub reactions: Vec<mumbo_core::ReactionSummary>,
}

impl MessageDto {
    /// Converts a wire [`MessageDto`] to a shared [`mumbo_core::ChatMessage`],
    /// coercing `mention_all` to `false` for direct messages.
    pub fn to_core_chat_message(&self) -> mumbo_core::ChatMessage {
        let scope = match self.scope {
            MessageScope::Channel => mumbo_core::MessageScope::Channel,
            MessageScope::Direct => mumbo_core::MessageScope::Direct,
            MessageScope::Tree => mumbo_core::MessageScope::Tree,
        };
        let format = match self.format {
            MessageFormat::Plain => mumbo_core::MessageFormat::Plain,
            MessageFormat::Markdown => mumbo_core::MessageFormat::Markdown,
        };
        let trimmed_name = self.sender_display_name.trim();
        mumbo_core::ChatMessage {
            id: self.id.clone(),
            seq: self.seq.max(0) as u64,
            client_msg_id: self.client_msg_id.clone(),
            scope,
            channel_id: self.channel_id.clone(),
            sender_identity: self.sender_identity.clone(),
            sender_display_name: (!trimmed_name.is_empty()).then(|| trimmed_name.to_string()),
            recipient_identity: self.recipient_identity.clone(),
            body: self.body.clone(),
            format,
            reply_to_id: self.reply_to_id.clone(),
            tree_root_id: self.tree_root_id.clone(),
            attachment_ids: self.attachment_ids.clone(),
            mention_identities: self.mention_identities.clone(),
            mention_all: scope != mumbo_core::MessageScope::Direct && self.mention_all,
            created_at: self.created_at.clone(),
            edited_at: self.edited_at.clone(),
            deleted_at: self.deleted_at.clone(),
            reactions: self.reactions.clone(),
        }
    }

    /// Converts a shared [`mumbo_core::ChatMessage`] into a [`MessageDto`],
    /// coercing `mention_all` to `false` for direct messages.
    pub fn from_core_chat_message(msg: &mumbo_core::ChatMessage) -> Self {
        let scope = match msg.scope {
            mumbo_core::MessageScope::Channel => MessageScope::Channel,
            mumbo_core::MessageScope::Direct => MessageScope::Direct,
            mumbo_core::MessageScope::Tree => MessageScope::Tree,
        };
        let format = match msg.format {
            mumbo_core::MessageFormat::Plain => MessageFormat::Plain,
            mumbo_core::MessageFormat::Markdown => MessageFormat::Markdown,
        };
        Self {
            id: msg.id.clone(),
            seq: msg.seq.min(i64::MAX as u64) as i64,
            client_msg_id: msg.client_msg_id.clone(),
            scope,
            channel_id: msg.channel_id.clone(),
            sender_identity: msg.sender_identity.clone(),
            sender_display_name: msg.sender_display_name.clone().unwrap_or_default(),
            recipient_identity: msg.recipient_identity.clone(),
            body: msg.body.clone(),
            format,
            reply_to_id: msg.reply_to_id.clone(),
            tree_root_id: msg.tree_root_id.clone(),
            attachment_ids: msg.attachment_ids.clone(),
            mention_identities: msg.mention_identities.clone(),
            mention_all: scope != MessageScope::Direct && msg.mention_all,
            created_at: msg.created_at.clone(),
            edited_at: msg.edited_at.clone(),
            deleted_at: msg.deleted_at.clone(),
            reactions: msg.reactions.clone(),
        }
    }
}

/// Response payload for `POST /api/v1/channels/{id}/messages`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MessageMutationResponse {
    pub message: MessageDto,
    pub deduplicated: bool,
}

/// Optional read cursor included on authenticated `GET /api/v1/channels/{id}/messages`.
/// Reuses `mumbo_core::ReadCursor` directly (including optional profile metadata).
pub type ReadCursorDto = mumbo_core::ReadCursor;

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

/// Normalizes a `Content-Type` header value to one of the allowed plaintext
/// Live Photo companion video MIME types (`video/mp4`, `video/quicktime`).
/// Strictly rejects SVG, HTML, images, and unsupported types.
pub fn normalize_live_video_mime_type(raw: &str) -> Option<&'static str> {
    let media_type = raw.split(';').next().unwrap_or(raw).trim();
    ALLOWED_LIVE_VIDEO_MIME_TYPES
        .iter()
        .copied()
        .find(|allowed| media_type.eq_ignore_ascii_case(allowed))
}

/// Returns `true` if `raw` matches an allowlisted Live Photo video MIME type.
pub fn is_allowed_live_video_mime_type(raw: &str) -> bool {
    normalize_live_video_mime_type(raw).is_some()
}

/// Returns `true` when `bytes` begins with an ISO BMFF `ftyp` box header.
pub fn is_iso_bmff_video(bytes: &[u8]) -> bool {
    bytes.len() >= 12 && &bytes[4..8] == b"ftyp"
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

struct DiskEntry {
    path: PathBuf,
    byte_len: usize,
    mime_type: String,
}

struct EagerQueueItem {
    server_url: String,
    identity: String,
    attachment_id: String,
    epoch: u64,
    downloader: OriginalDownloaderFn,
}

struct ActiveEagerEntry {
    tracker_token: u64,
    epoch: u64,
    cancelled: Arc<AtomicBool>,
}

struct SpawnEagerJob {
    server_url: String,
    identity: String,
    attachment_id: String,
    epoch: u64,
    tracker_token: u64,
    cancelled: Arc<AtomicBool>,
    downloader: OriginalDownloaderFn,
    existing_etag: Option<String>,
}

struct CacheInner {
    entries: HashMap<CacheKey, CachedAttachment>,
    order: VecDeque<CacheKey>,
    temp_files: HashMap<CacheKey, PathBuf>,
    tracked_temp_paths: HashSet<PathBuf>,
    total_bytes: usize,
    max_bytes: usize,
    max_entries: usize,
    disk_dir: Option<PathBuf>,
    disk_entries: HashMap<CacheKey, DiskEntry>,
    disk_id_to_key: HashMap<String, CacheKey>,
    disk_order: VecDeque<CacheKey>,
    live_disk_entries: HashMap<CacheKey, DiskEntry>,
    live_disk_order: VecDeque<CacheKey>,
    disk_total_bytes: usize,
    disk_max_bytes: usize,
    disk_max_entries: usize,
    max_concurrent_eager_downloads: usize,
    original_states: HashMap<String, OriginalDownloadState>,
    eager_queue: VecDeque<EagerQueueItem>,
    queued_eager_ids: HashSet<String>,
    active_eager: HashMap<String, ActiveEagerEntry>,
    hover_only_in_flight: HashMap<String, Arc<AtomicBool>>,
    next_tracker_token: u64,
    state_observers: HashMap<u64, OriginalStateObserver>,
    next_observer_id: u64,
    generation: u64,
}

impl CacheInner {
    fn touch(&mut self, key: &CacheKey) {
        if let Some(pos) = self.order.iter().position(|k| k == key) {
            self.order.remove(pos);
        }
        self.order.push_back(key.clone());
    }

    fn touch_disk(&mut self, key: &CacheKey) {
        if let Some(pos) = self.disk_order.iter().position(|k| k == key) {
            self.disk_order.remove(pos);
        }
        self.disk_order.push_back(key.clone());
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

    fn remove_disk_key(&mut self, key: &CacheKey, delete_file: bool) -> Option<DiskEntry> {
        let removed = self.disk_entries.remove(key)?;
        self.disk_total_bytes = self.disk_total_bytes.saturating_sub(removed.byte_len);
        if let Some(pos) = self.disk_order.iter().position(|k| k == key) {
            self.disk_order.remove(pos);
        }
        if self.disk_id_to_key.get(&key.attachment_id) == Some(key) {
            self.disk_id_to_key.remove(&key.attachment_id);
        }
        if delete_file {
            let _ = std::fs::remove_file(&removed.path);
        }
        Some(removed)
    }

    fn touch_live_disk(&mut self, key: &CacheKey) {
        if let Some(pos) = self.live_disk_order.iter().position(|k| k == key) {
            self.live_disk_order.remove(pos);
        }
        self.live_disk_order.push_back(key.clone());
    }

    fn remove_live_disk_key(&mut self, key: &CacheKey, delete_file: bool) -> Option<DiskEntry> {
        let removed = self.live_disk_entries.remove(key)?;
        self.disk_total_bytes = self.disk_total_bytes.saturating_sub(removed.byte_len);
        if let Some(pos) = self.live_disk_order.iter().position(|k| k == key) {
            self.live_disk_order.remove(pos);
        }
        if delete_file {
            let _ = std::fs::remove_file(&removed.path);
        }
        Some(removed)
    }

    fn remove_all_entries_for_id(&mut self, attachment_id: &str) -> Vec<PathBuf> {
        let mut paths_to_delete = Vec::new();
        let mem_keys: Vec<CacheKey> = self
            .entries
            .keys()
            .filter(|k| k.attachment_id == attachment_id)
            .cloned()
            .collect();
        for key in mem_keys {
            if let Some(removed) = self.entries.remove(&key) {
                self.total_bytes = self.total_bytes.saturating_sub(removed.bytes.len());
            }
            if let Some(pos) = self.order.iter().position(|k| k == &key) {
                self.order.remove(pos);
            }
            if let Some(path) = self.temp_files.remove(&key) {
                self.tracked_temp_paths.remove(&path);
                paths_to_delete.push(path);
            }
        }
        let temp_keys: Vec<CacheKey> = self
            .temp_files
            .keys()
            .filter(|k| k.attachment_id == attachment_id)
            .cloned()
            .collect();
        for key in temp_keys {
            if let Some(path) = self.temp_files.remove(&key) {
                self.tracked_temp_paths.remove(&path);
                paths_to_delete.push(path);
            }
        }
        let orig_disk_keys: Vec<CacheKey> = self
            .disk_entries
            .keys()
            .filter(|k| k.attachment_id == attachment_id)
            .cloned()
            .collect();
        for key in orig_disk_keys {
            if let Some(entry) = self.remove_disk_key(&key, false) {
                paths_to_delete.push(entry.path);
            }
        }
        self.disk_id_to_key.remove(attachment_id);
        let live_disk_keys: Vec<CacheKey> = self
            .live_disk_entries
            .keys()
            .filter(|k| k.attachment_id == attachment_id)
            .cloned()
            .collect();
        for key in live_disk_keys {
            if let Some(entry) = self.remove_live_disk_key(&key, false) {
                paths_to_delete.push(entry.path);
            }
        }
        paths_to_delete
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

    fn evict_disk_to_budget(&mut self) -> Vec<String> {
        let mut evicted_ids = Vec::new();
        while self.disk_entries.len() > self.disk_max_entries
            || self.live_disk_entries.len() > self.disk_max_entries
            || self.disk_total_bytes > self.disk_max_bytes
        {
            if self.live_disk_entries.len() > self.disk_max_entries {
                let Some(oldest) = self.live_disk_order.pop_front() else {
                    break;
                };
                if let Some(entry) = self.live_disk_entries.remove(&oldest) {
                    self.disk_total_bytes = self.disk_total_bytes.saturating_sub(entry.byte_len);
                    let _ = std::fs::remove_file(&entry.path);
                }
                continue;
            }
            if let Some(oldest) = self.disk_order.pop_front() {
                if let Some(entry) = self.disk_entries.remove(&oldest) {
                    self.disk_total_bytes = self.disk_total_bytes.saturating_sub(entry.byte_len);
                    if self.disk_id_to_key.get(&oldest.attachment_id) == Some(&oldest) {
                        self.disk_id_to_key.remove(&oldest.attachment_id);
                    }
                    let _ = std::fs::remove_file(&entry.path);
                    evicted_ids.push(oldest.attachment_id);
                }
                continue;
            }
            if let Some(oldest) = self.live_disk_order.pop_front() {
                if let Some(entry) = self.live_disk_entries.remove(&oldest) {
                    self.disk_total_bytes = self.disk_total_bytes.saturating_sub(entry.byte_len);
                    let _ = std::fs::remove_file(&entry.path);
                }
                continue;
            }
            break;
        }
        evicted_ids
    }

    fn valid_disk_entry_for_id(&mut self, attachment_id: &str) -> Option<(PathBuf, String)> {
        let key = self.disk_id_to_key.get(attachment_id)?.clone();
        let dir = self.disk_dir.clone();
        let (path, mime_type) = {
            let entry = self.disk_entries.get(&key)?;
            (entry.path.clone(), entry.mime_type.clone())
        };
        let inside_dir = dir.as_ref().is_some_and(|d| is_path_inside_dir(&path, d));
        if inside_dir && path.exists() {
            self.touch_disk(&key);
            return Some((path, mime_type));
        }
        let _ = self.remove_disk_key(&key, false);
        None
    }

    fn alloc_tracker_token(&mut self) -> u64 {
        let token = self.next_tracker_token;
        self.next_tracker_token = self.next_tracker_token.wrapping_add(1).max(1);
        token
    }

    fn pump_eager_queue(
        &mut self,
        changes: &mut Vec<OriginalDownloadStateChange>,
        jobs: &mut Vec<SpawnEagerJob>,
    ) {
        while self.active_eager.len() < self.max_concurrent_eager_downloads {
            let Some(item) = self.eager_queue.pop_front() else {
                break;
            };
            self.queued_eager_ids.remove(&item.attachment_id);
            if item.epoch != self.generation {
                continue;
            }
            if self.active_eager.contains_key(&item.attachment_id) {
                continue;
            }
            if self.original_states.get(&item.attachment_id)
                == Some(&OriginalDownloadState::Expired)
            {
                continue;
            }

            // Re-verify disk cache in case another caller populated it while queued.
            if let Some((path, _mime)) = self.valid_disk_entry_for_id(&item.attachment_id) {
                let ready = OriginalDownloadState::Ready(path);
                if self.original_states.get(&item.attachment_id) != Some(&ready) {
                    self.original_states
                        .insert(item.attachment_id.clone(), ready.clone());
                    changes.push(OriginalDownloadStateChange {
                        attachment_id: item.attachment_id,
                        state: ready,
                    });
                }
                continue;
            }

            if self.original_states.get(&item.attachment_id)
                != Some(&OriginalDownloadState::Downloading)
            {
                self.original_states.insert(
                    item.attachment_id.clone(),
                    OriginalDownloadState::Downloading,
                );
                changes.push(OriginalDownloadStateChange {
                    attachment_id: item.attachment_id.clone(),
                    state: OriginalDownloadState::Downloading,
                });
            }

            let tracker_token = self.alloc_tracker_token();
            let cancelled = Arc::new(AtomicBool::new(false));
            let key = CacheKey::new(
                &item.server_url,
                &item.identity,
                &item.attachment_id,
                AttachmentVariant::Original,
            );
            let existing_etag = self.entries.get(&key).and_then(|e| e.etag.clone());
            self.active_eager.insert(
                item.attachment_id.clone(),
                ActiveEagerEntry {
                    tracker_token,
                    epoch: item.epoch,
                    cancelled: Arc::clone(&cancelled),
                },
            );
            jobs.push(SpawnEagerJob {
                server_url: item.server_url,
                identity: item.identity,
                attachment_id: item.attachment_id,
                epoch: item.epoch,
                tracker_token,
                cancelled,
                downloader: item.downloader,
                existing_etag,
            });
        }
    }
}

fn is_path_inside_dir(path: &Path, dir: &Path) -> bool {
    path.is_absolute() && dir.is_absolute() && path.starts_with(dir)
}

fn create_private_dir(dir: &Path) -> std::io::Result<()> {
    std::fs::create_dir_all(dir)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))?;
    }
    Ok(())
}

fn write_private_file(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    use std::io::Write;
    let mut opts = std::fs::OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    let mut file = opts.open(path)?;
    if let Err(err) = file.write_all(bytes).and_then(|_| file.flush()) {
        let _ = std::fs::remove_file(path);
        return Err(err);
    }
    drop(file);
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if let Err(err) = std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600)) {
            let _ = std::fs::remove_file(path);
            return Err(err);
        }
    }
    Ok(())
}

fn ext_for_mime(mime_type: &str) -> &'static str {
    if let Some(img) = normalize_image_mime_type(mime_type) {
        return match img {
            "image/png" => "png",
            "image/jpeg" => "jpg",
            "image/webp" => "webp",
            "image/gif" => "gif",
            _ => "bin",
        };
    }
    match normalize_live_video_mime_type(mime_type) {
        Some("video/mp4") => "mp4",
        Some("video/quicktime") => "mov",
        _ => "bin",
    }
}

/// Thread-safe, bounded LRU in-memory & `0700`/`0600` temp-disk attachment cache
/// scoped strictly by `(server_url, identity, attachment_id, variant)` — never by
/// bearer tokens.
///
/// Supports eager, bounded, deduplicated background `.original` downloads with:
/// - `(epoch, tracker_token)` identity guards so cancelled old-epoch downloads
///   never delete temp files of or clobber a new epoch's active entry for the
///   same `attachment_id`.
/// - Observer notifications emitted strictly **outside** mutex locks.
/// - Deterministic cleanup on channel switch, server switch, disconnect, and `Drop`.
pub struct AttachmentCache {
    instance_id: u64,
    base_temp_dir: PathBuf,
    inner: Mutex<CacheInner>,
}

impl Drop for AttachmentCache {
    fn drop(&mut self) {
        let (cancelled_flags, dir_to_remove, temp_paths, disk_paths) = {
            let Ok(mut inner) = self.inner.lock() else {
                return;
            };
            inner.generation = inner.generation.wrapping_add(1);
            let mut flags: Vec<Arc<AtomicBool>> = inner
                .active_eager
                .drain()
                .map(|(_, e)| e.cancelled)
                .collect();
            flags.extend(inner.hover_only_in_flight.drain().map(|(_, f)| f));
            inner.eager_queue.clear();
            inner.queued_eager_ids.clear();
            inner.original_states.clear();
            inner.temp_files.clear();
            let t_paths: Vec<PathBuf> = inner.tracked_temp_paths.drain().collect();
            let mut d_paths: Vec<PathBuf> =
                inner.disk_entries.drain().map(|(_, e)| e.path).collect();
            d_paths.extend(inner.live_disk_entries.drain().map(|(_, e)| e.path));
            inner.disk_order.clear();
            inner.live_disk_order.clear();
            inner.disk_id_to_key.clear();
            inner.disk_total_bytes = 0;
            let dir = inner.disk_dir.take();
            (flags, dir, t_paths, d_paths)
        };
        for flag in cancelled_flags {
            flag.store(true, Ordering::Release);
        }
        for path in temp_paths {
            let _ = std::fs::remove_file(path);
        }
        for path in disk_paths {
            let _ = std::fs::remove_file(path);
        }
        if let Some(dir) = dir_to_remove {
            let _ = std::fs::remove_dir_all(dir);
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
    /// `max_entries` items, with default `0700`/`0600` disk LRU caps and
    /// `DEFAULT_MAX_CONCURRENT_EAGER_DOWNLOADS`.
    pub fn new(max_bytes: usize, max_entries: usize) -> Self {
        Self::with_limits(
            std::env::temp_dir(),
            max_bytes,
            max_entries,
            DEFAULT_DISK_CACHE_MAX_BYTES,
            DEFAULT_DISK_CACHE_MAX_ENTRIES,
            DEFAULT_MAX_CONCURRENT_EAGER_DOWNLOADS,
        )
    }

    /// Creates a cache with explicit memory LRU, disk LRU, and eager concurrency caps.
    pub fn with_limits(
        base_temp_dir: PathBuf,
        max_bytes: usize,
        max_entries: usize,
        disk_max_bytes: usize,
        disk_max_entries: usize,
        max_concurrent_eager_downloads: usize,
    ) -> Self {
        Self {
            instance_id: CACHE_INSTANCE_COUNTER.fetch_add(1, Ordering::Relaxed),
            base_temp_dir,
            inner: Mutex::new(CacheInner {
                entries: HashMap::new(),
                order: VecDeque::new(),
                temp_files: HashMap::new(),
                tracked_temp_paths: HashSet::new(),
                total_bytes: 0,
                max_bytes,
                max_entries,
                disk_dir: None,
                disk_entries: HashMap::new(),
                disk_id_to_key: HashMap::new(),
                disk_order: VecDeque::new(),
                live_disk_entries: HashMap::new(),
                live_disk_order: VecDeque::new(),
                disk_total_bytes: 0,
                disk_max_bytes: disk_max_bytes.max(1),
                disk_max_entries: disk_max_entries.max(1),
                max_concurrent_eager_downloads: max_concurrent_eager_downloads.max(1),
                original_states: HashMap::new(),
                eager_queue: VecDeque::new(),
                queued_eager_ids: HashSet::new(),
                active_eager: HashMap::new(),
                hover_only_in_flight: HashMap::new(),
                next_tracker_token: 1,
                state_observers: HashMap::new(),
                next_observer_id: 1,
                generation: 0,
            }),
        }
    }

    fn epoch_disk_dir(&self, epoch: u64) -> PathBuf {
        self.base_temp_dir.join(format!(
            "{DISK_CACHE_DIR_PREFIX}{}-{}-e{epoch}",
            std::process::id(),
            self.instance_id
        ))
    }

    /// Subscribes an observer to per-attachment `.original` state transitions.
    /// Observers are always invoked strictly **outside** the internal mutex lock.
    pub fn subscribe_original_state(&self, observer: OriginalStateObserver) -> u64 {
        let Ok(mut inner) = self.inner.lock() else {
            return 0;
        };
        let id = inner.next_observer_id;
        inner.next_observer_id = inner.next_observer_id.wrapping_add(1).max(1);
        inner.state_observers.insert(id, observer);
        id
    }

    /// Removes a previously registered state observer.
    pub fn unsubscribe_original_state(&self, observer_id: u64) {
        if let Ok(mut inner) = self.inner.lock() {
            inner.state_observers.remove(&observer_id);
        }
    }

    fn notify_observers(&self, changes: &[OriginalDownloadStateChange]) {
        if changes.is_empty() {
            return;
        }
        let observers: Vec<OriginalStateObserver> = match self.inner.lock() {
            Ok(inner) => inner.state_observers.values().cloned().collect(),
            Err(_) => return,
        };
        if observers.is_empty() {
            return;
        }
        for change in changes {
            for observer in &observers {
                observer(change);
            }
        }
    }

    /// Returns the current `.original` download state for `attachment_id`,
    /// validating disk hits against the active `0700` directory.
    /// If a previously `Ready` file disappeared, emits `Idle` strictly outside the lock.
    pub fn original_download_state(&self, attachment_id: &str) -> OriginalDownloadState {
        let mut evicted_change: Option<OriginalDownloadStateChange> = None;
        let state = {
            let Ok(mut inner) = self.inner.lock() else {
                return OriginalDownloadState::Idle;
            };
            if inner.original_states.get(attachment_id) == Some(&OriginalDownloadState::Expired) {
                return OriginalDownloadState::Expired;
            }
            if let Some((path, _mime)) = inner.valid_disk_entry_for_id(attachment_id) {
                let ready = OriginalDownloadState::Ready(path);
                if inner.original_states.get(attachment_id) != Some(&ready) {
                    inner
                        .original_states
                        .insert(attachment_id.to_string(), ready.clone());
                }
                ready
            } else if let Some(existing) = inner.original_states.get(attachment_id).cloned() {
                if matches!(existing, OriginalDownloadState::Ready(_)) {
                    inner.original_states.remove(attachment_id);
                    evicted_change = Some(OriginalDownloadStateChange {
                        attachment_id: attachment_id.to_string(),
                        state: OriginalDownloadState::Idle,
                    });
                    OriginalDownloadState::Idle
                } else {
                    existing
                }
            } else {
                OriginalDownloadState::Idle
            }
        };
        if let Some(change) = evicted_change {
            self.notify_observers(&[change]);
        }
        state
    }

    /// Returns the active `0700` temp-disk cache directory, if currently materialized.
    pub fn current_disk_dir(&self) -> Option<PathBuf> {
        self.inner.lock().ok().and_then(|i| i.disk_dir.clone())
    }

    /// Returns the number of currently materialized `.original` files in the disk LRU.
    pub fn disk_item_count(&self) -> usize {
        self.inner.lock().map(|i| i.disk_entries.len()).unwrap_or(0)
    }

    /// Returns the total byte footprint of files in the disk LRU.
    pub fn disk_byte_count(&self) -> usize {
        self.inner.lock().map(|i| i.disk_total_bytes).unwrap_or(0)
    }

    /// Returns the number of actively running eager `.original` downloads.
    pub fn eager_active_count(&self) -> usize {
        self.inner.lock().map(|i| i.active_eager.len()).unwrap_or(0)
    }

    /// Returns the number of queued eager `.original` downloads waiting for a slot.
    pub fn eager_queued_count(&self) -> usize {
        self.inner
            .lock()
            .map(|i| i.queued_eager_ids.len())
            .unwrap_or(0)
    }

    /// Returns the cached `0600` `.original` file path if present and inside the active `0700` dir.
    pub fn cached_original_file_path(&self, attachment_id: &str) -> Option<PathBuf> {
        if !is_valid_attachment_id(attachment_id) {
            return None;
        }
        let mut inner = self.inner.lock().ok()?;
        if inner.original_states.get(attachment_id) == Some(&OriginalDownloadState::Expired) {
            return None;
        }
        let (path, _mime) = inner.valid_disk_entry_for_id(attachment_id)?;
        Some(path)
    }

    /// Returns the cached `0600` Live Photo companion video file path if present
    /// for `(server_url, identity, attachment_id)` and inside the active `0700` dir.
    pub fn cached_live_video_file_path(
        &self,
        server_url: &str,
        identity: &str,
        attachment_id: &str,
    ) -> Option<PathBuf> {
        if !is_valid_attachment_id(attachment_id) {
            return None;
        }
        let key = CacheKey::new(
            server_url,
            identity,
            attachment_id,
            AttachmentVariant::LiveVideo,
        );
        let mut inner = self.inner.lock().ok()?;
        if inner.original_states.get(attachment_id) == Some(&OriginalDownloadState::Expired) {
            return None;
        }
        let dir = inner.disk_dir.clone();
        let path = inner.live_disk_entries.get(&key)?.path.clone();
        let inside_dir = dir.as_ref().is_some_and(|d| is_path_inside_dir(&path, d));
        if inside_dir && path.exists() {
            inner.touch_live_disk(&key);
            return Some(path);
        }
        let _ = inner.remove_live_disk_key(&key, false);
        None
    }

    /// Writes validated Live Photo companion video bytes into the bounded `0700`/`0600`
    /// temp-disk cache scoped by `(server_url, identity, attachment_id, LiveVideo)`.
    pub fn store_live_video_file(
        &self,
        server_url: &str,
        identity: &str,
        attachment_id: &str,
        bytes: &[u8],
        mime_type: &str,
        expected_epoch: u64,
    ) -> std::io::Result<Option<PathBuf>> {
        if !is_valid_attachment_id(attachment_id) {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "invalid attachment id",
            ));
        }
        let Some(canonical_mime) = normalize_live_video_mime_type(mime_type) else {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "unsupported live video mime type",
            ));
        };
        if bytes.is_empty() || bytes.len() > MAX_LIVE_VIDEO_DOWNLOAD_BYTES {
            return Ok(None);
        }
        let (tracker_token, disk_max_bytes, is_stale_or_expired) = {
            let mut inner = self
                .inner
                .lock()
                .map_err(|_| std::io::Error::other("attachment cache lock poisoned"))?;
            let expired =
                inner.original_states.get(attachment_id) == Some(&OriginalDownloadState::Expired);
            (
                inner.alloc_tracker_token(),
                inner.disk_max_bytes,
                inner.generation != expected_epoch || expired,
            )
        };
        if is_stale_or_expired || bytes.len() > disk_max_bytes {
            return Ok(None);
        }
        let dir = self.epoch_disk_dir(expected_epoch);
        create_private_dir(&dir)?;
        let ext = ext_for_mime(canonical_mime);
        let file_path = dir.join(format!(
            "live-e{expected_epoch}-t{tracker_token}-{attachment_id}.{ext}"
        ));
        if !is_path_inside_dir(&file_path, &dir) {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "path traversal rejected",
            ));
        }
        write_private_file(&file_path, bytes)?;

        let key = CacheKey::new(
            server_url,
            identity,
            attachment_id,
            AttachmentVariant::LiveVideo,
        );
        let mut evicted_changes = Vec::new();
        let stored_path = {
            let mut inner = match self.inner.lock() {
                Ok(g) => g,
                Err(_) => {
                    let _ = std::fs::remove_file(&file_path);
                    return Err(std::io::Error::other("attachment cache lock poisoned"));
                }
            };
            if inner.generation != expected_epoch
                || inner.original_states.get(attachment_id) == Some(&OriginalDownloadState::Expired)
            {
                drop(inner);
                let _ = std::fs::remove_file(&file_path);
                return Ok(None);
            }
            inner.disk_dir = Some(dir);
            if inner.live_disk_entries.contains_key(&key) {
                let _ = inner.remove_live_disk_key(&key, true);
            }
            inner.disk_total_bytes = inner.disk_total_bytes.saturating_add(bytes.len());
            inner.live_disk_entries.insert(
                key.clone(),
                DiskEntry {
                    path: file_path.clone(),
                    byte_len: bytes.len(),
                    mime_type: canonical_mime.to_string(),
                },
            );
            inner.touch_live_disk(&key);
            let evicted_ids = inner.evict_disk_to_budget();
            for evicted_id in evicted_ids {
                if inner.original_states.get(&evicted_id) != Some(&OriginalDownloadState::Expired)
                    && inner.original_states.remove(&evicted_id).is_some()
                {
                    evicted_changes.push(OriginalDownloadStateChange {
                        attachment_id: evicted_id,
                        state: OriginalDownloadState::Idle,
                    });
                }
            }
            inner.live_disk_entries.get(&key).map(|e| e.path.clone())
        };
        self.notify_observers(&evicted_changes);
        Ok(stored_path)
    }

    /// Marks `attachment_id` as terminally expired (`410 Gone`), canceling any
    /// active/queued work, evicting memory and disk entries across all variants
    /// (`original`, `thumb`, `live_video`), and emitting `Expired` outside the lock.
    pub fn mark_expired(&self, attachment_id: &str) {
        let att_id = attachment_id.trim();
        if !is_valid_attachment_id(att_id) {
            return;
        }
        let (cancelled_flags, paths_to_delete, changed) = {
            let Ok(mut inner) = self.inner.lock() else {
                return;
            };
            let mut flags = Vec::new();
            if let Some(active) = inner.active_eager.remove(att_id) {
                flags.push(active.cancelled);
            }
            if let Some(hover) = inner.hover_only_in_flight.remove(att_id) {
                flags.push(hover);
            }
            inner.queued_eager_ids.remove(att_id);
            inner
                .eager_queue
                .retain(|item| item.attachment_id != att_id);
            let paths = inner.remove_all_entries_for_id(att_id);
            let state_changed =
                inner.original_states.get(att_id) != Some(&OriginalDownloadState::Expired);
            inner
                .original_states
                .insert(att_id.to_string(), OriginalDownloadState::Expired);
            (flags, paths, state_changed)
        };
        for flag in cancelled_flags {
            flag.store(true, Ordering::Release);
        }
        for path in paths_to_delete {
            let _ = std::fs::remove_file(path);
        }
        if changed {
            self.notify_observers(&[OriginalDownloadStateChange {
                attachment_id: att_id.to_string(),
                state: OriginalDownloadState::Expired,
            }]);
        }
    }

    /// Writes `.original` image bytes directly into the bounded `0700`/`0600` disk LRU.
    /// Emits `Ready` / LRU-evicted `Idle` notifications strictly outside the lock.
    /// Returns `Ok(None)` when `bytes` exceeds `disk_max_bytes` or the epoch changed.
    pub fn store_original_data(
        &self,
        server_url: &str,
        identity: &str,
        attachment_id: &str,
        bytes: &[u8],
        mime_type: &str,
    ) -> std::io::Result<Option<PathBuf>> {
        let expected_epoch = self.generation();
        let tracker_token = {
            let mut inner = self
                .inner
                .lock()
                .map_err(|_| std::io::Error::other("attachment cache lock poisoned"))?;
            inner.alloc_tracker_token()
        };
        self.store_original_data_guarded(
            server_url,
            identity,
            attachment_id,
            bytes,
            mime_type,
            expected_epoch,
            tracker_token,
            false,
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn store_original_data_guarded(
        &self,
        server_url: &str,
        identity: &str,
        attachment_id: &str,
        bytes: &[u8],
        mime_type: &str,
        expected_epoch: u64,
        tracker_token: u64,
        require_active_tracker: bool,
    ) -> std::io::Result<Option<PathBuf>> {
        if !is_valid_attachment_id(attachment_id) {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "invalid attachment id",
            ));
        }
        if bytes.is_empty() {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "empty image payload",
            ));
        }
        let disk_max_bytes = self
            .inner
            .lock()
            .map(|i| i.disk_max_bytes)
            .unwrap_or(DEFAULT_DISK_CACHE_MAX_BYTES);
        if bytes.len() > disk_max_bytes {
            return Ok(None);
        }

        let dir = self.epoch_disk_dir(expected_epoch);
        create_private_dir(&dir)?;
        let ext = ext_for_mime(mime_type);
        let file_path = dir.join(format!(
            "orig-e{expected_epoch}-t{tracker_token}-{attachment_id}.{ext}"
        ));
        if !is_path_inside_dir(&file_path, &dir) {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "path traversal rejected",
            ));
        }
        write_private_file(&file_path, bytes)?;

        let key = CacheKey::new(
            server_url,
            identity,
            attachment_id,
            AttachmentVariant::Original,
        );
        let mut changes = Vec::new();
        let stored_path = {
            let mut inner = match self.inner.lock() {
                Ok(g) => g,
                Err(_) => {
                    let _ = std::fs::remove_file(&file_path);
                    return Err(std::io::Error::other("attachment cache lock poisoned"));
                }
            };
            let tracker_ok = if require_active_tracker {
                inner.active_eager.get(attachment_id).is_some_and(|e| {
                    e.epoch == expected_epoch
                        && e.tracker_token == tracker_token
                        && !e.cancelled.load(Ordering::Acquire)
                })
            } else {
                true
            };
            if inner.generation != expected_epoch
                || !tracker_ok
                || inner.original_states.get(attachment_id) == Some(&OriginalDownloadState::Expired)
            {
                drop(inner);
                let _ = std::fs::remove_file(&file_path);
                return Ok(None);
            }
            inner.disk_dir = Some(dir);
            if inner.disk_entries.contains_key(&key) {
                let _ = inner.remove_disk_key(&key, true);
            }
            if let Some(prev_key) = inner
                .disk_id_to_key
                .insert(attachment_id.to_string(), key.clone())
            {
                if prev_key != key {
                    let _ = inner.remove_disk_key(&prev_key, true);
                }
            }
            inner.disk_total_bytes = inner.disk_total_bytes.saturating_add(bytes.len());
            inner.disk_entries.insert(
                key.clone(),
                DiskEntry {
                    path: file_path.clone(),
                    byte_len: bytes.len(),
                    mime_type: mime_type.to_string(),
                },
            );
            inner.touch_disk(&key);
            let evicted_ids = inner.evict_disk_to_budget();
            for evicted_id in evicted_ids {
                if evicted_id != attachment_id
                    && inner.original_states.remove(&evicted_id).is_some()
                {
                    changes.push(OriginalDownloadStateChange {
                        attachment_id: evicted_id,
                        state: OriginalDownloadState::Idle,
                    });
                }
            }
            let final_path = inner.disk_entries.get(&key).map(|e| e.path.clone());
            if let Some(ref p) = final_path {
                let ready = OriginalDownloadState::Ready(p.clone());
                if inner.original_states.get(attachment_id) != Some(&ready) {
                    inner
                        .original_states
                        .insert(attachment_id.to_string(), ready.clone());
                    changes.push(OriginalDownloadStateChange {
                        attachment_id: attachment_id.to_string(),
                        state: ready,
                    });
                }
            } else if inner.original_states.remove(attachment_id).is_some() {
                changes.push(OriginalDownloadStateChange {
                    attachment_id: attachment_id.to_string(),
                    state: OriginalDownloadState::Idle,
                });
            }
            final_path
        };

        self.notify_observers(&changes);
        Ok(stored_path)
    }

    /// Enqueues bounded, deduplicated background `.original` downloads for
    /// received/visible attachments (caller passes IDs in newest-first order).
    ///
    /// Already-cached, active, queued, and already-failed attachments are skipped
    /// so passive re-renders never trigger duplicate downloads or infinite retries.
    /// Eager downloads are never cancelled by [`Self::cancel_prefetch`] (unhover).
    pub fn enqueue_eager_original_downloads(
        self: &Arc<Self>,
        server_url: &str,
        identity: &str,
        attachment_ids: &[String],
        downloader: OriginalDownloaderFn,
    ) {
        if attachment_ids.is_empty() {
            return;
        }
        let mut seen = HashSet::new();
        let mut changes = Vec::new();
        let mut jobs = Vec::new();
        {
            let Ok(mut inner) = self.inner.lock() else {
                return;
            };
            let current_epoch = inner.generation;
            for raw_id in attachment_ids {
                let att_id = raw_id.trim();
                if !is_valid_attachment_id(att_id) || !seen.insert(att_id.to_string()) {
                    continue;
                }
                if let Some((path, _mime)) = inner.valid_disk_entry_for_id(att_id) {
                    let ready = OriginalDownloadState::Ready(path);
                    if inner.original_states.get(att_id) != Some(&ready) {
                        inner
                            .original_states
                            .insert(att_id.to_string(), ready.clone());
                        changes.push(OriginalDownloadStateChange {
                            attachment_id: att_id.to_string(),
                            state: ready,
                        });
                    }
                    continue;
                }
                if inner.active_eager.contains_key(att_id)
                    || inner.queued_eager_ids.contains(att_id)
                {
                    continue;
                }
                // Do not auto-retry failed or terminally expired entries on passive re-renders.
                if matches!(
                    inner.original_states.get(att_id),
                    Some(OriginalDownloadState::Failed(_) | OriginalDownloadState::Expired)
                ) {
                    continue;
                }
                inner.eager_queue.push_back(EagerQueueItem {
                    server_url: server_url.to_string(),
                    identity: identity.to_string(),
                    attachment_id: att_id.to_string(),
                    epoch: current_epoch,
                    downloader: Arc::clone(&downloader),
                });
                inner.queued_eager_ids.insert(att_id.to_string());
                if inner.original_states.get(att_id) != Some(&OriginalDownloadState::Downloading) {
                    inner
                        .original_states
                        .insert(att_id.to_string(), OriginalDownloadState::Downloading);
                    changes.push(OriginalDownloadStateChange {
                        attachment_id: att_id.to_string(),
                        state: OriginalDownloadState::Downloading,
                    });
                }
            }
            inner.pump_eager_queue(&mut changes, &mut jobs);
        }

        self.spawn_eager_jobs(jobs);
        self.notify_observers(&changes);
    }

    /// Explicitly retries a failed (or idle) `.original` download at the front
    /// of the bounded queue.
    pub fn retry_original_download(
        self: &Arc<Self>,
        server_url: &str,
        identity: &str,
        attachment_id: &str,
        downloader: OriginalDownloaderFn,
    ) {
        let att_id = attachment_id.trim();
        if !is_valid_attachment_id(att_id) {
            return;
        }
        let mut changes = Vec::new();
        let mut jobs = Vec::new();
        {
            let Ok(mut inner) = self.inner.lock() else {
                return;
            };
            let current_epoch = inner.generation;
            // Expired attachments are terminal (`410 Gone`) and must never retry.
            if inner.original_states.get(att_id) == Some(&OriginalDownloadState::Expired) {
                return;
            }
            if let Some((path, _mime)) = inner.valid_disk_entry_for_id(att_id) {
                let ready = OriginalDownloadState::Ready(path);
                if inner.original_states.get(att_id) != Some(&ready) {
                    inner
                        .original_states
                        .insert(att_id.to_string(), ready.clone());
                    changes.push(OriginalDownloadStateChange {
                        attachment_id: att_id.to_string(),
                        state: ready,
                    });
                }
            } else if !inner.active_eager.contains_key(att_id)
                && !inner.queued_eager_ids.contains(att_id)
            {
                inner.eager_queue.push_front(EagerQueueItem {
                    server_url: server_url.to_string(),
                    identity: identity.to_string(),
                    attachment_id: att_id.to_string(),
                    epoch: current_epoch,
                    downloader,
                });
                inner.queued_eager_ids.insert(att_id.to_string());
                if inner.original_states.get(att_id) != Some(&OriginalDownloadState::Downloading) {
                    inner
                        .original_states
                        .insert(att_id.to_string(), OriginalDownloadState::Downloading);
                    changes.push(OriginalDownloadStateChange {
                        attachment_id: att_id.to_string(),
                        state: OriginalDownloadState::Downloading,
                    });
                }
                inner.pump_eager_queue(&mut changes, &mut jobs);
            }
        }

        self.spawn_eager_jobs(jobs);
        self.notify_observers(&changes);
    }

    /// Registers a hover-only prefetch flag (not used by eager downloads).
    pub fn register_hover_prefetch(&self, attachment_id: &str) -> Arc<AtomicBool> {
        let flag = Arc::new(AtomicBool::new(false));
        if let Ok(mut inner) = self.inner.lock() {
            inner
                .hover_only_in_flight
                .insert(attachment_id.to_string(), Arc::clone(&flag));
        }
        flag
    }

    /// Cancels a hover-only prefetch for `attachment_id`.
    /// **Never** cancels an eager `.original` download.
    pub fn cancel_prefetch(&self, attachment_id: &str) {
        let flag = self.inner.lock().ok().and_then(|mut inner| {
            // Eager downloads are strictly protected from unhover cancellation.
            if inner.active_eager.contains_key(attachment_id)
                || inner.queued_eager_ids.contains(attachment_id)
            {
                return None;
            }
            inner.hover_only_in_flight.remove(attachment_id)
        });
        if let Some(f) = flag {
            f.store(true, Ordering::Release);
        }
    }

    /// Cancels all active/queued downloads, removes temp files, advances epoch,
    /// and resets entries to `Idle` on channel switch.
    pub fn clear_for_channel_switch(&self) {
        self.clear();
    }

    /// Cancels all active/queued downloads, removes temp files, advances epoch,
    /// and resets entries to `Idle` on server or identity switch.
    pub fn clear_for_server_switch(&self) {
        self.clear();
    }

    /// Cancels all active/queued downloads, removes temp files, advances epoch,
    /// and resets entries to `Idle` on disconnect or window teardown.
    pub fn clear_for_disconnect(&self) {
        self.clear();
    }

    fn spawn_eager_jobs(self: &Arc<Self>, jobs: Vec<SpawnEagerJob>) {
        for job in jobs {
            let weak = Arc::downgrade(self);
            std::thread::spawn(move || {
                let Some(cache) = weak.upgrade() else {
                    return;
                };
                if job.cancelled.load(Ordering::Acquire) || cache.generation() != job.epoch {
                    cache.complete_eager_cancelled(
                        &job.attachment_id,
                        job.epoch,
                        job.tracker_token,
                    );
                    return;
                }

                let download_res =
                    (job.downloader)(&job.attachment_id, job.existing_etag.as_deref());
                if job.cancelled.load(Ordering::Acquire) || cache.generation() != job.epoch {
                    cache.complete_eager_cancelled(
                        &job.attachment_id,
                        job.epoch,
                        job.tracker_token,
                    );
                    return;
                }

                let resolved = match download_res {
                    Ok(AttachmentDownloadResult::Data {
                        bytes,
                        mime_type,
                        etag,
                    }) => Ok((bytes, mime_type, etag)),
                    Ok(AttachmentDownloadResult::NotModified) => {
                        if let Some(cached) = cache.get(
                            &job.server_url,
                            &job.identity,
                            &job.attachment_id,
                            AttachmentVariant::Original,
                        ) {
                            Ok((cached.bytes, cached.mime_type, cached.etag))
                        } else {
                            // Evicted concurrently: retry once without If-None-Match.
                            match (job.downloader)(&job.attachment_id, None) {
                                Ok(AttachmentDownloadResult::Data {
                                    bytes,
                                    mime_type,
                                    etag,
                                }) => Ok((bytes, mime_type, etag)),
                                Ok(AttachmentDownloadResult::NotModified) => {
                                    Err("Download failed".to_string())
                                }
                                Err(err) => {
                                    if is_attachment_expired_message(&err) {
                                        Err(ATTACHMENT_EXPIRED_SENTINEL.to_string())
                                    } else {
                                        Err(sanitize_original_download_error(&err))
                                    }
                                }
                            }
                        }
                    }
                    Err(err) => {
                        if is_attachment_expired_message(&err) {
                            Err(ATTACHMENT_EXPIRED_SENTINEL.to_string())
                        } else {
                            Err(sanitize_original_download_error(&err))
                        }
                    }
                };

                if job.cancelled.load(Ordering::Acquire) || cache.generation() != job.epoch {
                    cache.complete_eager_cancelled(
                        &job.attachment_id,
                        job.epoch,
                        job.tracker_token,
                    );
                    return;
                }

                match resolved {
                    Ok((bytes, mime_type, etag)) => {
                        let canonical_mime = normalize_image_mime_type(&mime_type)
                            .unwrap_or(&mime_type)
                            .to_string();
                        if bytes.is_empty() {
                            cache.complete_eager_failed(
                                &job.attachment_id,
                                job.epoch,
                                job.tracker_token,
                                "Download failed".to_string(),
                            );
                            return;
                        }
                        let disk_max_bytes = cache
                            .inner
                            .lock()
                            .map(|i| i.disk_max_bytes)
                            .unwrap_or(DEFAULT_DISK_CACHE_MAX_BYTES);
                        if bytes.len() > disk_max_bytes {
                            cache.complete_eager_failed(
                                &job.attachment_id,
                                job.epoch,
                                job.tracker_token,
                                "Image exceeds local cache limit.".to_string(),
                            );
                            return;
                        }

                        // Write private 0700/0600 file using unique (epoch, tracker_token) filename.
                        let dir = cache.epoch_disk_dir(job.epoch);
                        if create_private_dir(&dir).is_err() {
                            cache.complete_eager_failed(
                                &job.attachment_id,
                                job.epoch,
                                job.tracker_token,
                                "Could not save image locally".to_string(),
                            );
                            return;
                        }
                        let ext = ext_for_mime(&canonical_mime);
                        let file_path = dir.join(format!(
                            "orig-e{}-t{}-{}.{ext}",
                            job.epoch, job.tracker_token, job.attachment_id
                        ));
                        if !is_path_inside_dir(&file_path, &dir)
                            || write_private_file(&file_path, &bytes).is_err()
                        {
                            let _ = std::fs::remove_file(&file_path);
                            cache.complete_eager_failed(
                                &job.attachment_id,
                                job.epoch,
                                job.tracker_token,
                                "Could not save image locally".to_string(),
                            );
                            return;
                        }

                        cache.complete_eager_ready(
                            &job.server_url,
                            &job.identity,
                            &job.attachment_id,
                            job.epoch,
                            job.tracker_token,
                            &job.cancelled,
                            dir,
                            file_path,
                            bytes,
                            canonical_mime,
                            etag,
                        );
                    }
                    Err(msg) => {
                        if is_attachment_expired_message(&msg) {
                            cache.complete_eager_expired(
                                &job.attachment_id,
                                job.epoch,
                                job.tracker_token,
                            );
                        } else {
                            cache.complete_eager_failed(
                                &job.attachment_id,
                                job.epoch,
                                job.tracker_token,
                                msg,
                            );
                        }
                    }
                }
            });
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn complete_eager_ready(
        self: &Arc<Self>,
        server_url: &str,
        identity: &str,
        attachment_id: &str,
        expected_epoch: u64,
        tracker_token: u64,
        cancelled: &AtomicBool,
        dir: PathBuf,
        file_path: PathBuf,
        bytes: Vec<u8>,
        mime_type: String,
        etag: Option<String>,
    ) {
        let mut changes = Vec::new();
        let mut jobs = Vec::new();
        let key = CacheKey::new(
            server_url,
            identity,
            attachment_id,
            AttachmentVariant::Original,
        );
        let stale = {
            let Ok(mut inner) = self.inner.lock() else {
                let _ = std::fs::remove_file(&file_path);
                return;
            };
            let matches = inner.generation == expected_epoch
                && inner.original_states.get(attachment_id)
                    != Some(&OriginalDownloadState::Expired)
                && inner
                    .active_eager
                    .get(attachment_id)
                    .is_some_and(|e| e.epoch == expected_epoch && e.tracker_token == tracker_token);
            if !matches || cancelled.load(Ordering::Acquire) {
                true
            } else {
                inner.active_eager.remove(attachment_id);
                inner.disk_dir = Some(dir);
                if inner.disk_entries.contains_key(&key) {
                    let _ = inner.remove_disk_key(&key, true);
                }
                if let Some(prev_key) = inner
                    .disk_id_to_key
                    .insert(attachment_id.to_string(), key.clone())
                {
                    if prev_key != key {
                        let _ = inner.remove_disk_key(&prev_key, true);
                    }
                }
                let byte_len = bytes.len();
                inner.disk_total_bytes = inner.disk_total_bytes.saturating_add(byte_len);
                inner.disk_entries.insert(
                    key.clone(),
                    DiskEntry {
                        path: file_path.clone(),
                        byte_len,
                        mime_type: mime_type.clone(),
                    },
                );
                inner.touch_disk(&key);
                let evicted_ids = inner.evict_disk_to_budget();
                for evicted_id in evicted_ids {
                    if evicted_id != attachment_id
                        && inner.original_states.remove(&evicted_id).is_some()
                    {
                        changes.push(OriginalDownloadStateChange {
                            attachment_id: evicted_id,
                            state: OriginalDownloadState::Idle,
                        });
                    }
                }
                // Populate memory LRU as well if it fits within budget.
                let _ = Self::insert_locked(
                    &mut inner,
                    expected_epoch,
                    server_url,
                    identity,
                    attachment_id,
                    AttachmentVariant::Original,
                    bytes,
                    mime_type,
                    etag,
                );
                let stored_path = inner.disk_entries.get(&key).map(|e| e.path.clone());
                if let Some(p) = stored_path {
                    let ready = OriginalDownloadState::Ready(p);
                    if inner.original_states.get(attachment_id) != Some(&ready) {
                        inner
                            .original_states
                            .insert(attachment_id.to_string(), ready.clone());
                        changes.push(OriginalDownloadStateChange {
                            attachment_id: attachment_id.to_string(),
                            state: ready,
                        });
                    }
                } else if inner.original_states.remove(attachment_id).is_some() {
                    changes.push(OriginalDownloadStateChange {
                        attachment_id: attachment_id.to_string(),
                        state: OriginalDownloadState::Idle,
                    });
                }
                inner.pump_eager_queue(&mut changes, &mut jobs);
                false
            }
        };
        if stale {
            let _ = std::fs::remove_file(&file_path);
            return;
        }
        self.spawn_eager_jobs(jobs);
        self.notify_observers(&changes);
    }

    fn complete_eager_failed(
        self: &Arc<Self>,
        attachment_id: &str,
        expected_epoch: u64,
        tracker_token: u64,
        reason: String,
    ) {
        let mut changes = Vec::new();
        let mut jobs = Vec::new();
        {
            let Ok(mut inner) = self.inner.lock() else {
                return;
            };
            let matches = inner.generation == expected_epoch
                && inner.original_states.get(attachment_id)
                    != Some(&OriginalDownloadState::Expired)
                && inner
                    .active_eager
                    .get(attachment_id)
                    .is_some_and(|e| e.epoch == expected_epoch && e.tracker_token == tracker_token);
            if !matches {
                return;
            }
            inner.active_eager.remove(attachment_id);
            let failed = OriginalDownloadState::Failed(reason);
            if inner.original_states.get(attachment_id) != Some(&failed) {
                inner
                    .original_states
                    .insert(attachment_id.to_string(), failed.clone());
                changes.push(OriginalDownloadStateChange {
                    attachment_id: attachment_id.to_string(),
                    state: failed,
                });
            }
            inner.pump_eager_queue(&mut changes, &mut jobs);
        }
        self.spawn_eager_jobs(jobs);
        self.notify_observers(&changes);
    }

    fn complete_eager_expired(
        self: &Arc<Self>,
        attachment_id: &str,
        expected_epoch: u64,
        tracker_token: u64,
    ) {
        let mut changes = Vec::new();
        let mut jobs = Vec::new();
        let paths_to_delete;
        {
            let Ok(mut inner) = self.inner.lock() else {
                return;
            };
            let matches = inner.generation == expected_epoch
                && inner
                    .active_eager
                    .get(attachment_id)
                    .is_some_and(|e| e.epoch == expected_epoch && e.tracker_token == tracker_token);
            if !matches {
                return;
            }
            inner.active_eager.remove(attachment_id);
            inner.queued_eager_ids.remove(attachment_id);
            inner
                .eager_queue
                .retain(|item| item.attachment_id != attachment_id);
            paths_to_delete = inner.remove_all_entries_for_id(attachment_id);
            if inner.original_states.get(attachment_id) != Some(&OriginalDownloadState::Expired) {
                inner
                    .original_states
                    .insert(attachment_id.to_string(), OriginalDownloadState::Expired);
                changes.push(OriginalDownloadStateChange {
                    attachment_id: attachment_id.to_string(),
                    state: OriginalDownloadState::Expired,
                });
            }
            inner.pump_eager_queue(&mut changes, &mut jobs);
        }
        for path in paths_to_delete {
            let _ = std::fs::remove_file(path);
        }
        self.spawn_eager_jobs(jobs);
        self.notify_observers(&changes);
    }

    fn complete_eager_cancelled(
        self: &Arc<Self>,
        attachment_id: &str,
        expected_epoch: u64,
        tracker_token: u64,
    ) {
        let mut changes = Vec::new();
        let mut jobs = Vec::new();
        {
            let Ok(mut inner) = self.inner.lock() else {
                return;
            };
            let matches = inner.generation == expected_epoch
                && inner.original_states.get(attachment_id)
                    != Some(&OriginalDownloadState::Expired)
                && inner
                    .active_eager
                    .get(attachment_id)
                    .is_some_and(|e| e.epoch == expected_epoch && e.tracker_token == tracker_token);
            if !matches {
                return;
            }
            inner.active_eager.remove(attachment_id);
            let should_reset = !matches!(
                inner.original_states.get(attachment_id),
                Some(OriginalDownloadState::Ready(_))
            );
            if should_reset && inner.original_states.remove(attachment_id).is_some() {
                changes.push(OriginalDownloadStateChange {
                    attachment_id: attachment_id.to_string(),
                    state: OriginalDownloadState::Idle,
                });
            }
            inner.pump_eager_queue(&mut changes, &mut jobs);
        }
        self.spawn_eager_jobs(jobs);
        self.notify_observers(&changes);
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
        let ext = ext_for_mime(mime_type);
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
        let paths: Vec<PathBuf> = if let Ok(mut inner) = self.inner.lock() {
            inner.temp_files.clear();
            inner.tracked_temp_paths.drain().collect()
        } else {
            return;
        };
        for path in paths {
            let _ = std::fs::remove_file(path);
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

    /// Clears all cached entries, cancels all active/queued eager downloads,
    /// deletes temp files and the epoch's `0700` disk directory, bumps the
    /// generation counter, and emits `Idle` resets strictly **outside** the lock.
    pub fn clear(&self) {
        let (cancelled_flags, dir_to_remove, temp_paths, disk_paths, cleared_ids) = {
            let Ok(mut inner) = self.inner.lock() else {
                return;
            };
            inner.generation = inner.generation.wrapping_add(1);
            let mut flags: Vec<Arc<AtomicBool>> = inner
                .active_eager
                .drain()
                .map(|(_, e)| e.cancelled)
                .collect();
            flags.extend(inner.hover_only_in_flight.drain().map(|(_, f)| f));

            let mut cleared: HashSet<String> = inner.original_states.keys().cloned().collect();
            cleared.extend(inner.disk_id_to_key.keys().cloned());
            cleared.extend(inner.queued_eager_ids.drain());
            inner.eager_queue.clear();
            inner.original_states.clear();

            inner.entries.clear();
            inner.order.clear();
            inner.total_bytes = 0;

            inner.temp_files.clear();
            let t_paths: Vec<PathBuf> = inner.tracked_temp_paths.drain().collect();
            let mut d_paths: Vec<PathBuf> =
                inner.disk_entries.drain().map(|(_, e)| e.path).collect();
            d_paths.extend(inner.live_disk_entries.drain().map(|(_, e)| e.path));
            inner.disk_order.clear();
            inner.live_disk_order.clear();
            inner.disk_id_to_key.clear();
            inner.disk_total_bytes = 0;
            let dir = inner.disk_dir.take();
            (flags, dir, t_paths, d_paths, cleared)
        };

        for flag in cancelled_flags {
            flag.store(true, Ordering::Release);
        }
        for path in temp_paths {
            let _ = std::fs::remove_file(path);
        }
        for path in disk_paths {
            let _ = std::fs::remove_file(path);
        }
        if let Some(dir) = dir_to_remove {
            let _ = std::fs::remove_dir_all(dir);
        }

        if !cleared_ids.is_empty() {
            let changes: Vec<OriginalDownloadStateChange> = cleared_ids
                .into_iter()
                .map(|attachment_id| OriginalDownloadStateChange {
                    attachment_id,
                    state: OriginalDownloadState::Idle,
                })
                .collect();
            self.notify_observers(&changes);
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
    let result = match downloader(existing_etag.as_deref()) {
        Ok(res) => res,
        Err(err) => {
            if is_attachment_expired_message(&err) {
                cache.mark_expired(attachment_id);
                return Err("Media expired".to_string());
            }
            return Err(err);
        }
    };
    match result {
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
            let retry_res = match downloader(None) {
                Ok(res) => res,
                Err(err) => {
                    if is_attachment_expired_message(&err) {
                        cache.mark_expired(attachment_id);
                        return Err("Media expired".to_string());
                    }
                    return Err(err);
                }
            };
            match retry_res {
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

/// Default cap on decoded texture entries retained in the shared in-memory LRU cache.
pub const DEFAULT_TEXTURE_CACHE_MAX_ENTRIES: usize = 128;

/// Default estimated decoded RGBA byte budget (64 MiB) for the shared texture LRU cache.
pub const DEFAULT_TEXTURE_CACHE_MAX_BYTES: usize = 64 * 1024 * 1024;

/// Estimates the uncompressed RGBA byte footprint of a decoded image texture.
pub fn estimate_decoded_rgba_bytes(width: u32, height: u32) -> usize {
    (width as usize)
        .saturating_mul(height as usize)
        .saturating_mul(4)
}

/// Domain category for entries stored in [`BoundedLruCache`] keyed by [`DecodedTextureCacheKey`].
///
/// Channel-scoped media (`AttachmentThumb`, `AttachmentFull`, `PendingPreview`) MUST evict
/// on disconnect, server switch, and channel/DM switch so decrypted content never leaks.
/// `Avatar` entries persist across channel switches within the same authenticated session
/// and MUST evict on disconnect and server switch.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum TextureCacheKind {
    AttachmentThumb,
    AttachmentFull,
    Avatar,
    PendingPreview,
}

impl TextureCacheKind {
    /// Returns `true` when entries of this kind must be cleared on channel/DM switches.
    pub const fn is_channel_scoped(self) -> bool {
        !matches!(self, Self::Avatar)
    }
}

/// Session- and domain-scoped lookup key for decoded in-memory textures.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct DecodedTextureCacheKey {
    pub kind: TextureCacheKind,
    pub server_url: String,
    pub identity: String,
    pub item_id: String,
    pub variant_or_etag: String,
}

impl DecodedTextureCacheKey {
    pub fn new(
        kind: TextureCacheKind,
        server_url: &str,
        identity: &str,
        item_id: &str,
        variant_or_etag: &str,
    ) -> Self {
        Self {
            kind,
            server_url: server_url.to_string(),
            identity: identity.to_string(),
            item_id: item_id.to_string(),
            variant_or_etag: variant_or_etag.to_string(),
        }
    }
}

/// Snapshot of occupancy and invalidation counters for a [`BoundedLruCache`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TextureCacheStats {
    pub entries: usize,
    pub total_bytes: usize,
    pub max_entries: usize,
    pub max_bytes: usize,
    pub session_generation: u64,
    pub channel_generation: u64,
}

struct LruCacheEntry<V> {
    value: V,
    estimated_bytes: usize,
    last_access_seq: u64,
}

/// Bounded in-memory LRU cache with both entry-count and estimated byte-budget caps
/// plus separate `session_generation` and `channel_generation` invalidation epochs.
///
/// Headless and generic over `V` so eviction and privacy-invalidation invariants are
/// unit-testable without GTK4.
pub struct BoundedLruCache<V> {
    entries: HashMap<DecodedTextureCacheKey, LruCacheEntry<V>>,
    max_entries: usize,
    max_bytes: usize,
    total_bytes: usize,
    access_seq: u64,
    session_generation: u64,
    channel_generation: u64,
}

impl<V> BoundedLruCache<V> {
    pub fn new(max_entries: usize, max_bytes: usize) -> Self {
        Self {
            entries: HashMap::new(),
            max_entries: max_entries.max(1),
            max_bytes: max_bytes.max(1),
            total_bytes: 0,
            access_seq: 0,
            session_generation: 1,
            channel_generation: 1,
        }
    }

    pub fn session_generation(&self) -> u64 {
        self.session_generation
    }

    pub fn channel_generation(&self) -> u64 {
        self.channel_generation
    }

    pub fn len(&self) -> usize {
        self.entries.len()
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    pub fn total_bytes(&self) -> usize {
        self.total_bytes
    }

    pub fn stats(&self) -> TextureCacheStats {
        TextureCacheStats {
            entries: self.entries.len(),
            total_bytes: self.total_bytes,
            max_entries: self.max_entries,
            max_bytes: self.max_bytes,
            session_generation: self.session_generation,
            channel_generation: self.channel_generation,
        }
    }

    /// Looks up `key`, promoting it to most-recently-used on hit.
    pub fn get(&mut self, key: &DecodedTextureCacheKey) -> Option<&V> {
        self.access_seq = self.access_seq.wrapping_add(1);
        let seq = self.access_seq;
        let entry = self.entries.get_mut(key)?;
        entry.last_access_seq = seq;
        Some(&entry.value)
    }

    /// Inserts `value` only if the session/channel generation snapshot captured before
    /// background decoding is still current. Returns `true` when stored.
    pub fn insert_if_current(
        &mut self,
        key: DecodedTextureCacheKey,
        value: V,
        estimated_bytes: usize,
        expected_session_gen: u64,
        expected_channel_gen: u64,
    ) -> bool {
        if expected_session_gen != self.session_generation {
            return false;
        }
        if key.kind.is_channel_scoped() && expected_channel_gen != self.channel_generation {
            return false;
        }
        self.insert_inner(key, value, estimated_bytes)
    }

    fn insert_inner(
        &mut self,
        key: DecodedTextureCacheKey,
        value: V,
        estimated_bytes: usize,
    ) -> bool {
        let clamped_bytes = estimated_bytes.max(1);
        if clamped_bytes > self.max_bytes {
            return false;
        }
        if let Some(prev) = self.entries.remove(&key) {
            self.total_bytes = self.total_bytes.saturating_sub(prev.estimated_bytes);
        }
        while !self.entries.is_empty()
            && (self.entries.len() >= self.max_entries
                || self.total_bytes.saturating_add(clamped_bytes) > self.max_bytes)
        {
            let Some(oldest_key) = self
                .entries
                .iter()
                .min_by_key(|(_, entry)| entry.last_access_seq)
                .map(|(k, _)| k.clone())
            else {
                break;
            };
            if let Some(evicted) = self.entries.remove(&oldest_key) {
                self.total_bytes = self.total_bytes.saturating_sub(evicted.estimated_bytes);
            }
        }
        self.access_seq = self.access_seq.wrapping_add(1);
        let seq = self.access_seq;
        self.total_bytes = self.total_bytes.saturating_add(clamped_bytes);
        self.entries.insert(
            key,
            LruCacheEntry {
                value,
                estimated_bytes: clamped_bytes,
                last_access_seq: seq,
            },
        );
        true
    }

    /// Evicts all channel/DM-scoped media entries while keeping authenticated session avatars.
    /// Bumps `channel_generation` so in-flight channel media decodes are rejected.
    pub fn clear_for_channel_switch(&mut self) {
        self.channel_generation = self.channel_generation.wrapping_add(1);
        let mut kept_bytes = 0usize;
        self.entries.retain(|k, entry| {
            let keep = !k.kind.is_channel_scoped();
            if keep {
                kept_bytes = kept_bytes.saturating_add(entry.estimated_bytes);
            }
            keep
        });
        self.total_bytes = kept_bytes;
    }

    /// Evicts every cached entry (including avatars) and bumps both generations.
    pub fn clear_for_server_switch(&mut self) {
        self.session_generation = self.session_generation.wrapping_add(1);
        self.channel_generation = self.channel_generation.wrapping_add(1);
        self.entries.clear();
        self.total_bytes = 0;
    }

    /// Evicts every cached entry (including avatars) and bumps both generations.
    pub fn clear_for_disconnect(&mut self) {
        self.clear_for_server_switch();
    }
}

impl<V> Default for BoundedLruCache<V> {
    fn default() -> Self {
        Self::new(
            DEFAULT_TEXTURE_CACHE_MAX_ENTRIES,
            DEFAULT_TEXTURE_CACHE_MAX_BYTES,
        )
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

    fn sample_png_bytes(tag: u8) -> Vec<u8> {
        let mut png = vec![
            0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13, b'I', b'H', b'D', b'R',
        ];
        png.extend_from_slice(&16u32.to_be_bytes());
        png.extend_from_slice(&16u32.to_be_bytes());
        png.push(tag);
        png
    }

    fn test_att_id(n: u8) -> String {
        format!("att_{:032x}", n)
    }

    fn unique_test_temp_dir(label: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "mumbo-linux-att-test-{}-{}-{}",
            label,
            std::process::id(),
            ID_COUNTER.fetch_add(1, Ordering::Relaxed)
        ));
        std::fs::create_dir_all(&dir).expect("create test temp dir");
        dir
    }

    fn wait_until(timeout: std::time::Duration, mut cond: impl FnMut() -> bool) -> bool {
        let start = std::time::Instant::now();
        while start.elapsed() < timeout {
            if cond() {
                return true;
            }
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
        cond()
    }

    #[test]
    fn quick_look_open_gate_and_error_sanitization() {
        let p = PathBuf::from("/tmp/example.png");
        assert_eq!(
            QuickLookOpenGate::evaluate(&OriginalDownloadState::Idle),
            QuickLookOpenGate::BlockedNotReady
        );
        assert!(!QuickLookOpenGate::evaluate(&OriginalDownloadState::Idle).is_allowed());
        assert_eq!(
            QuickLookOpenGate::evaluate(&OriginalDownloadState::Downloading),
            QuickLookOpenGate::BlockedDownloading
        );
        assert!(!QuickLookOpenGate::evaluate(&OriginalDownloadState::Downloading).is_allowed());
        assert_eq!(
            QuickLookOpenGate::evaluate(&OriginalDownloadState::Ready(p.clone())),
            QuickLookOpenGate::Allowed(p)
        );
        assert!(
            QuickLookOpenGate::evaluate(&OriginalDownloadState::Ready(PathBuf::from("/tmp/a.png")))
                .is_allowed()
        );
        assert_eq!(
            QuickLookOpenGate::evaluate(&OriginalDownloadState::Failed("Request timed out".into())),
            QuickLookOpenGate::RetryRequired("Request timed out".into())
        );

        let secret = "Bearer eyJhbGciOiJIUzI1NiJ9.supersecret.sig";
        assert_eq!(
            sanitize_original_download_error(&format!(
                "request timed out calling https://host?t={secret}"
            )),
            "Request timed out"
        );
        assert_eq!(
            sanitize_original_download_error(&format!("connection reset {secret}")),
            "Network connection lost"
        );
        assert_eq!(
            sanitize_original_download_error(&format!("dns lookup failed {secret}")),
            "Unable to reach server"
        );
        let fallback = sanitize_original_download_error(&format!("HTTP 500 {secret}"));
        assert_eq!(fallback, "Download failed");
        assert!(!fallback.contains("eyJ"));
        assert!(!fallback.contains("supersecret"));
    }

    #[test]
    fn eager_downloads_deduplicate_cap_concurrency_and_ignore_unhover_cancel() {
        use std::sync::atomic::AtomicUsize;

        let temp = unique_test_temp_dir("concurrency");
        let cache = Arc::new(AttachmentCache::with_limits(
            temp.clone(),
            1024 * 1024,
            32,
            1024 * 1024,
            32,
            DEFAULT_MAX_CONCURRENT_EAGER_DOWNLOADS,
        ));

        let ids: Vec<String> = (1..=8u8).map(test_att_id).collect();
        // Include duplicate IDs to verify deduplication.
        let mut with_dups = ids.clone();
        with_dups.push(ids[0].clone());
        with_dups.push(ids[3].clone());

        let active = Arc::new(AtomicUsize::new(0));
        let max_active = Arc::new(AtomicUsize::new(0));
        let call_counts: Arc<Mutex<HashMap<String, usize>>> = Arc::new(Mutex::new(HashMap::new()));
        let release = Arc::new(AtomicBool::new(false));
        let order: Arc<Mutex<Vec<String>>> = Arc::new(Mutex::new(Vec::new()));

        let dl: OriginalDownloaderFn = {
            let active = Arc::clone(&active);
            let max_active = Arc::clone(&max_active);
            let call_counts = Arc::clone(&call_counts);
            let release = Arc::clone(&release);
            let order = Arc::clone(&order);
            Arc::new(move |id, _etag| {
                let now = active.fetch_add(1, Ordering::SeqCst) + 1;
                max_active.fetch_max(now, Ordering::SeqCst);
                call_counts
                    .lock()
                    .unwrap()
                    .entry(id.to_string())
                    .and_modify(|c| *c += 1)
                    .or_insert(1);
                order.lock().unwrap().push(id.to_string());
                while !release.load(Ordering::Acquire) {
                    std::thread::sleep(std::time::Duration::from_millis(5));
                }
                active.fetch_sub(1, Ordering::SeqCst);
                Ok(AttachmentDownloadResult::Data {
                    bytes: sample_png_bytes(1),
                    mime_type: "image/png".to_string(),
                    etag: None,
                })
            })
        };

        cache.enqueue_eager_original_downloads(
            "http://127.0.0.1:8080",
            "alice",
            &with_dups,
            Arc::clone(&dl),
        );
        assert!(wait_until(std::time::Duration::from_secs(2), || {
            active.load(Ordering::Acquire) == DEFAULT_MAX_CONCURRENT_EAGER_DOWNLOADS
        }));
        assert_eq!(cache.eager_active_count(), 4);
        assert_eq!(cache.eager_queued_count(), 4);

        // Unhover (`cancel_prefetch`) must NEVER cancel eager downloads.
        cache.cancel_prefetch(&ids[0]);
        cache.cancel_prefetch(&ids[7]);
        assert_eq!(
            cache.original_download_state(&ids[0]),
            OriginalDownloadState::Downloading
        );
        // Hover-only prefetch flag IS cancellable.
        let hover_flag = cache.register_hover_prefetch(VALID_ID_1);
        cache.cancel_prefetch(VALID_ID_1);
        assert!(hover_flag.load(Ordering::Acquire));

        release.store(true, Ordering::Release);
        assert!(wait_until(std::time::Duration::from_secs(3), || {
            ids.iter()
                .all(|id| cache.original_download_state(id).is_ready())
        }));

        assert!(max_active.load(Ordering::Acquire) <= DEFAULT_MAX_CONCURRENT_EAGER_DOWNLOADS);
        assert_eq!(cache.eager_active_count(), 0);
        assert_eq!(cache.eager_queued_count(), 0);
        // Every unique ID was downloaded strictly once.
        {
            let counts = call_counts.lock().unwrap();
            assert_eq!(counts.len(), ids.len());
            assert!(counts.values().all(|&c| c == 1));
        }
        // Verify 0700 dir and 0600 file permissions on Unix.
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let dir = cache.current_disk_dir().expect("disk dir");
            assert_eq!(
                std::fs::metadata(&dir).unwrap().permissions().mode() & 0o777,
                0o700
            );
            for id in &ids {
                let p = cache.cached_original_file_path(id).expect("cached path");
                assert_eq!(
                    std::fs::metadata(&p).unwrap().permissions().mode() & 0o777,
                    0o600
                );
            }
        }

        // Re-enqueuing ready items triggers zero additional downloads.
        cache.enqueue_eager_original_downloads("http://127.0.0.1:8080", "alice", &ids, dl);
        assert_eq!(
            call_counts.lock().unwrap().values().sum::<usize>(),
            ids.len()
        );

        cache.clear();
        let _ = std::fs::remove_dir_all(&temp);
    }

    #[test]
    fn stale_epoch_completion_never_clobbers_or_deletes_new_epoch_for_same_id() {
        let temp = unique_test_temp_dir("stale-epoch");
        let cache = Arc::new(AttachmentCache::with_limits(
            temp.clone(),
            1024 * 1024,
            16,
            1024 * 1024,
            16,
            4,
        ));
        let att_id = test_att_id(42);
        let old_started = Arc::new(AtomicBool::new(false));
        let release_old = Arc::new(AtomicBool::new(false));

        let old_dl: OriginalDownloaderFn = {
            let old_started = Arc::clone(&old_started);
            let release_old = Arc::clone(&release_old);
            Arc::new(move |_, _| {
                old_started.store(true, Ordering::Release);
                while !release_old.load(Ordering::Acquire) {
                    std::thread::sleep(std::time::Duration::from_millis(5));
                }
                Ok(AttachmentDownloadResult::Data {
                    bytes: sample_png_bytes(0xAA),
                    mime_type: "image/png".to_string(),
                    etag: Some("\"old\"".to_string()),
                })
            })
        };

        cache.enqueue_eager_original_downloads(
            "http://127.0.0.1:8080",
            "alice",
            std::slice::from_ref(&att_id),
            old_dl,
        );
        assert!(wait_until(std::time::Duration::from_secs(2), || {
            old_started.load(Ordering::Acquire)
        }));

        // Channel switch bumps epoch, resets state to Idle, and cancels old epoch.
        cache.clear_for_channel_switch();
        assert_eq!(
            cache.original_download_state(&att_id),
            OriginalDownloadState::Idle
        );

        // Start a brand-new download in the NEW epoch for the EXACT same attachment_id.
        let new_bytes = sample_png_bytes(0xBB);
        let new_dl: OriginalDownloaderFn = {
            let new_bytes = new_bytes.clone();
            Arc::new(move |_, _| {
                Ok(AttachmentDownloadResult::Data {
                    bytes: new_bytes.clone(),
                    mime_type: "image/png".to_string(),
                    etag: Some("\"new\"".to_string()),
                })
            })
        };
        cache.enqueue_eager_original_downloads(
            "http://127.0.0.1:8080",
            "alice",
            std::slice::from_ref(&att_id),
            new_dl,
        );
        assert!(wait_until(std::time::Duration::from_secs(2), || {
            cache.original_download_state(&att_id).is_ready()
        }));
        let new_path = cache
            .cached_original_file_path(&att_id)
            .expect("new epoch path");
        assert!(new_path.exists());
        assert_eq!(std::fs::read(&new_path).unwrap(), new_bytes);

        // Now release the stale old-epoch download! It must NOT overwrite or delete new_path.
        release_old.store(true, Ordering::Release);
        std::thread::sleep(std::time::Duration::from_millis(80));

        assert_eq!(
            cache.original_download_state(&att_id),
            OriginalDownloadState::Ready(new_path.clone())
        );
        assert!(new_path.exists());
        assert_eq!(std::fs::read(&new_path).unwrap(), new_bytes);

        cache.clear_for_server_switch();
        assert!(!new_path.exists());
        assert_eq!(
            cache.original_download_state(&att_id),
            OriginalDownloadState::Idle
        );
        let _ = std::fs::remove_dir_all(&temp);
    }

    #[test]
    fn failed_does_not_auto_retry_and_manual_retry_runs_at_front() {
        use std::sync::atomic::AtomicUsize;

        let temp = unique_test_temp_dir("retry");
        let cache = Arc::new(AttachmentCache::with_limits(
            temp.clone(),
            1024 * 1024,
            16,
            1024 * 1024,
            16,
            1, // single worker to test front-of-queue priority deterministically
        ));
        let fail_id = test_att_id(1);
        let blocker_id = test_att_id(2);
        let queued_id = test_att_id(3);

        let attempts = Arc::new(AtomicUsize::new(0));
        let fail_dl: OriginalDownloaderFn = {
            let attempts = Arc::clone(&attempts);
            Arc::new(move |_, _| {
                let n = attempts.fetch_add(1, Ordering::SeqCst);
                if n == 0 {
                    Err("connection timed out Bearer secret-token".to_string())
                } else {
                    Ok(AttachmentDownloadResult::Data {
                        bytes: sample_png_bytes(7),
                        mime_type: "image/png".to_string(),
                        etag: None,
                    })
                }
            })
        };

        cache.enqueue_eager_original_downloads(
            "http://127.0.0.1:8080",
            "alice",
            std::slice::from_ref(&fail_id),
            Arc::clone(&fail_dl),
        );
        assert!(wait_until(std::time::Duration::from_secs(2), || {
            cache.original_download_state(&fail_id).is_failed()
        }));
        assert_eq!(
            cache.original_download_state(&fail_id).failure_message(),
            Some("Request timed out")
        );

        // Passive re-enqueue must NOT retry a failed entry.
        cache.enqueue_eager_original_downloads(
            "http://127.0.0.1:8080",
            "alice",
            std::slice::from_ref(&fail_id),
            Arc::clone(&fail_dl),
        );
        std::thread::sleep(std::time::Duration::from_millis(40));
        assert_eq!(attempts.load(Ordering::Acquire), 1);

        // Queue blocker + another item; manual retry should jump ahead of queued_id.
        let started_order: Arc<Mutex<Vec<String>>> = Arc::new(Mutex::new(Vec::new()));
        let release_blocker = Arc::new(AtomicBool::new(false));
        let blocker_started = Arc::new(AtomicBool::new(false));
        let queue_dl: OriginalDownloaderFn = {
            let started_order = Arc::clone(&started_order);
            let release_blocker = Arc::clone(&release_blocker);
            let blocker_started = Arc::clone(&blocker_started);
            let blocker_id = blocker_id.clone();
            Arc::new(move |id, _| {
                started_order.lock().unwrap().push(id.to_string());
                if id == blocker_id {
                    blocker_started.store(true, Ordering::Release);
                    while !release_blocker.load(Ordering::Acquire) {
                        std::thread::sleep(std::time::Duration::from_millis(5));
                    }
                }
                Ok(AttachmentDownloadResult::Data {
                    bytes: sample_png_bytes(8),
                    mime_type: "image/png".to_string(),
                    etag: None,
                })
            })
        };

        cache.enqueue_eager_original_downloads(
            "http://127.0.0.1:8080",
            "alice",
            &[blocker_id.clone(), queued_id.clone()],
            queue_dl,
        );
        assert!(wait_until(std::time::Duration::from_secs(2), || {
            blocker_started.load(Ordering::Acquire)
        }));

        let retry_dl: OriginalDownloaderFn = {
            let started_order = Arc::clone(&started_order);
            let attempts = Arc::clone(&attempts);
            Arc::new(move |id, _| {
                attempts.fetch_add(1, Ordering::SeqCst);
                started_order.lock().unwrap().push(id.to_string());
                Ok(AttachmentDownloadResult::Data {
                    bytes: sample_png_bytes(9),
                    mime_type: "image/png".to_string(),
                    etag: None,
                })
            })
        };
        cache.retry_original_download("http://127.0.0.1:8080", "alice", &fail_id, retry_dl);
        release_blocker.store(true, Ordering::Release);

        assert!(wait_until(std::time::Duration::from_secs(2), || {
            cache.original_download_state(&fail_id).is_ready()
                && cache.original_download_state(&queued_id).is_ready()
        }));

        let order = started_order.lock().unwrap().clone();
        assert_eq!(order, vec![blocker_id, fail_id, queued_id]);
        cache.clear();
        let _ = std::fs::remove_dir_all(&temp);
    }

    #[test]
    fn disk_lru_eviction_emits_idle_and_observers_run_outside_lock() {
        let temp = unique_test_temp_dir("lru-observer");
        let cache = Arc::new(AttachmentCache::with_limits(
            temp.clone(),
            1024 * 1024,
            16,
            1024 * 1024,
            2, // max 2 disk entries
            2,
        ));

        let id1 = test_att_id(10);
        let id2 = test_att_id(11);
        let id3 = test_att_id(12);

        let seen: Arc<Mutex<Vec<(String, OriginalDownloadState)>>> =
            Arc::new(Mutex::new(Vec::new()));
        let obs_id = {
            let cache_weak = Arc::downgrade(&cache);
            let seen = Arc::clone(&seen);
            cache.subscribe_original_state(Arc::new(move |change| {
                // MUST NOT deadlock when querying cache state synchronously inside observer!
                if let Some(c) = cache_weak.upgrade() {
                    let _ = c.original_download_state(&change.attachment_id);
                    let _ = c.disk_item_count();
                    let _ = c.eager_active_count();
                }
                seen.lock()
                    .unwrap()
                    .push((change.attachment_id.clone(), change.state.clone()));
            }))
        };

        let p1 = cache
            .store_original_data(
                "http://127.0.0.1:8080",
                "alice",
                &id1,
                &sample_png_bytes(1),
                "image/png",
            )
            .unwrap()
            .expect("stored id1");
        let _p2 = cache
            .store_original_data(
                "http://127.0.0.1:8080",
                "alice",
                &id2,
                &sample_png_bytes(2),
                "image/png",
            )
            .unwrap()
            .expect("stored id2");
        assert!(p1.exists());
        assert_eq!(cache.disk_item_count(), 2);

        // Storing id3 evicts id1 and emits Idle (NOT Downloading).
        let _p3 = cache
            .store_original_data(
                "http://127.0.0.1:8080",
                "alice",
                &id3,
                &sample_png_bytes(3),
                "image/png",
            )
            .unwrap()
            .expect("stored id3");
        assert!(!p1.exists());
        assert_eq!(cache.disk_item_count(), 2);
        assert_eq!(
            cache.original_download_state(&id1),
            OriginalDownloadState::Idle
        );
        assert!(!cache.original_download_state(&id1).is_downloading());

        // Externally deleting id2's file causes original_download_state to emit Idle outside lock.
        let p2 = cache.cached_original_file_path(&id2).expect("p2");
        std::fs::remove_file(&p2).unwrap();
        assert_eq!(
            cache.original_download_state(&id2),
            OriginalDownloadState::Idle
        );

        // Verify observer received Idle transitions for evicted id1 and missing id2.
        let events = seen.lock().unwrap().clone();
        assert!(events.iter().any(|(id, st)| id == &id1 && st.is_idle()));
        assert!(events.iter().any(|(id, st)| id == &id2 && st.is_idle()));

        // Queued disk-cache hit also notifies Ready strictly outside lock without deadlocking.
        let ready_hits = Arc::new(Mutex::new(0usize));
        let ready_obs = {
            let cache_weak = Arc::downgrade(&cache);
            let ready_hits = Arc::clone(&ready_hits);
            let id3_watch = id3.clone();
            cache.subscribe_original_state(Arc::new(move |change| {
                if let Some(c) = cache_weak.upgrade() {
                    let _ = c.disk_item_count();
                }
                if change.attachment_id == id3_watch && change.state.is_ready() {
                    *ready_hits.lock().unwrap() += 1;
                }
            }))
        };
        let never_called_dl: OriginalDownloaderFn =
            Arc::new(|_, _| Err("should not download disk-cached item".to_string()));
        cache.enqueue_eager_original_downloads(
            "http://127.0.0.1:8080",
            "alice",
            std::slice::from_ref(&id3),
            never_called_dl,
        );
        assert!(cache.original_download_state(&id3).is_ready());

        cache.unsubscribe_original_state(obs_id);
        cache.unsubscribe_original_state(ready_obs);
        cache.clear_for_disconnect();
        assert_eq!(cache.disk_item_count(), 0);
        let _ = std::fs::remove_dir_all(&temp);
    }

    #[test]
    fn hdr_live_photo_metadata_and_variant_query_backward_compat() {
        assert_eq!(AttachmentVariant::LiveVideo.as_query_value(), "live_video");
        let encoded_variant = serde_json::to_string(&AttachmentVariant::LiveVideo).unwrap();
        assert_eq!(encoded_variant, "\"live_video\"");
        let decoded_variant: AttachmentVariant = serde_json::from_str(&encoded_variant).unwrap();
        assert_eq!(decoded_variant, AttachmentVariant::LiveVideo);

        let live_json = format!(
            r#"{{
                "id":"{VALID_ID_1}",
                "mime_type":"image/jpeg",
                "width":2048,
                "height":1365,
                "size_bytes":1024000,
                "url":"/api/v1/attachments/{VALID_ID_1}?variant=original",
                "thumb_url":"/api/v1/attachments/{VALID_ID_1}?variant=thumb",
                "is_hdr":true,
                "hdr_format":"gain_map_jpeg",
                "media_kind":"live_photo",
                "live_video_mime_type":"video/mp4",
                "live_video_size_bytes":524288,
                "live_video_etag":"\"lv1\"",
                "live_video_duration_ms":2400,
                "live_video_url":"/api/v1/attachments/{VALID_ID_1}?variant=live_video",
                "created_at":"2026-12-26T00:00:00Z"
            }}"#
        );
        let meta: AttachmentResponse = serde_json::from_str(&live_json).expect("decode live hdr");
        assert!(meta.is_hdr_image());
        assert!(meta.is_live_photo());
        assert_eq!(meta.hdr_format.as_deref(), Some("gain_map_jpeg"));
        assert_eq!(meta.live_video_mime_type.as_deref(), Some("video/mp4"));
        assert_eq!(meta.live_video_size_bytes, Some(524_288));
        assert_eq!(meta.live_video_etag.as_deref(), Some("\"lv1\""));
        assert_eq!(meta.live_video_duration_ms, Some(2_400));

        let vis = attachment_badge_visibility(Some(&meta), false);
        assert!(vis.show_hdr && vis.show_live);
        let vis_expired = attachment_badge_visibility(Some(&meta), true);
        assert!(!vis_expired.show_hdr && !vis_expired.show_live);

        assert!(is_live_photo_playback_allowed(false, false, Some(&meta)));
        assert!(!is_live_photo_playback_allowed(true, false, Some(&meta)));
        assert!(!is_live_photo_playback_allowed(false, true, Some(&meta)));

        // Legacy response omitting HDR / Live Photo fields decodes cleanly.
        let legacy_json = format!(
            r#"{{
                "id":"{VALID_ID_2}",
                "mime_type":"image/png",
                "width":800,
                "height":600,
                "size_bytes":4096,
                "url":"/api/v1/attachments/{VALID_ID_2}?variant=original",
                "thumb_url":"/api/v1/attachments/{VALID_ID_2}?variant=thumb",
                "created_at":"2026-12-26T00:00:00Z"
            }}"#
        );
        let legacy: AttachmentResponse = serde_json::from_str(&legacy_json).expect("decode legacy");
        assert!(!legacy.is_hdr_image());
        assert!(!legacy.is_live_photo());
        assert_eq!(legacy.live_video_url, None);
    }

    #[test]
    fn live_video_mime_allowlist_and_audio_policy_and_expired_copy() {
        assert_eq!(
            normalize_live_video_mime_type("video/mp4; codecs=avc1"),
            Some("video/mp4")
        );
        assert_eq!(
            normalize_live_video_mime_type("VIDEO/QUICKTIME"),
            Some("video/quicktime")
        );
        assert_eq!(normalize_live_video_mime_type("image/svg+xml"), None);
        assert_eq!(normalize_live_video_mime_type("text/html"), None);
        assert_eq!(normalize_live_video_mime_type("image/jpeg"), None);

        assert!(is_iso_bmff_video(
            b"\x00\x00\x00\x18ftypmp42\x00\x00\x00\x00"
        ));
        assert!(!is_iso_bmff_video(
            b"<svg xmlns='http://www.w3.org/2000/svg'/>"
        ));

        // Active voice call or deafened forces muted default; toggle overrides per session.
        let mut policy = LivePhotoAudioPolicy::new(true, false);
        assert!(policy.default_muted());
        policy.begin_playback(false);
        assert!(policy.is_effective_muted());
        assert_eq!(policy.toggle_label(false), "Unmute Live Photo");
        assert_eq!(policy.toggle_label(true), "取消静音实况照片");
        assert!(!policy.toggle_audio());
        assert_eq!(policy.toggle_label(false), "Mute Live Photo");
        assert_eq!(policy.toggle_label(true), "静音实况照片");
        policy.end_playback();
        assert!(policy.is_effective_muted());

        // Hover preview starts muted even outside voice call.
        let mut idle_policy = LivePhotoAudioPolicy::new(false, false);
        assert!(!idle_policy.default_muted());
        idle_policy.begin_playback(true);
        assert!(idle_policy.is_effective_muted());
        // Modal explicit playback outside voice call starts unmuted.
        idle_policy.begin_playback(false);
        assert!(!idle_policy.is_effective_muted());

        let en = expired_media_copy(false, Some(604_800), false);
        assert_eq!(en.title, "Media expired");
        assert_eq!(en.retention_line.as_deref(), Some("Retention: 7d"));
        let zh = expired_media_copy(true, Some(604_800), false);
        assert_eq!(zh.title, "图片已过期");
        assert_eq!(zh.retention_line.as_deref(), Some("保留期：7 天"));
        let compact = expired_media_copy(false, Some(604_800), true);
        assert_eq!(compact.retention_line, None);
    }

    #[test]
    fn expired_state_is_terminal_evicts_all_variants_and_blocks_retry() {
        let temp = std::env::temp_dir().join(format!(
            "mumbo-linux-expired-test-{}",
            ID_COUNTER.fetch_add(1, Ordering::Relaxed)
        ));
        let cache = Arc::new(AttachmentCache::with_limits(
            temp.clone(),
            1024 * 1024,
            16,
            1024 * 1024,
            16,
            2,
        ));
        let srv = "http://127.0.0.1:8080";
        let user = "alice";
        let epoch = cache.generation();

        cache.insert(
            srv,
            user,
            VALID_ID_1,
            AttachmentVariant::Thumb,
            vec![1, 2, 3],
            "image/jpeg".to_string(),
            None,
        );
        let orig_path = cache
            .store_original_data(srv, user, VALID_ID_1, &[4, 5, 6], "image/jpeg")
            .unwrap()
            .unwrap();
        let live_path = cache
            .store_live_video_file(
                srv,
                user,
                VALID_ID_1,
                b"\x00\x00\x00\x18ftypmp42\x00\x00\x00\x00",
                "video/mp4",
                epoch,
            )
            .unwrap()
            .unwrap();
        assert!(orig_path.exists() && live_path.exists());
        assert_eq!(
            cache.cached_live_video_file_path(srv, user, VALID_ID_1),
            Some(live_path.clone())
        );

        let seen = Arc::new(Mutex::new(Vec::new()));
        let seen_cb = Arc::clone(&seen);
        let obs_id = cache.subscribe_original_state(Arc::new(move |change| {
            seen_cb
                .lock()
                .unwrap()
                .push((change.attachment_id.clone(), change.state.clone()));
        }));

        // Eager download returning attachment_expired transitions to Expired and evicts files.
        let calls = Arc::new(AtomicU64::new(0));
        let calls_cb = Arc::clone(&calls);
        let dl: OriginalDownloaderFn = Arc::new(move |_, _| {
            calls_cb.fetch_add(1, Ordering::Relaxed);
            Err(ATTACHMENT_EXPIRED_SENTINEL.to_string())
        });
        cache.enqueue_eager_original_downloads(
            srv,
            user,
            &[VALID_ID_2.to_string()],
            Arc::clone(&dl),
        );
        assert!(wait_until(std::time::Duration::from_secs(2), || {
            cache.original_download_state(VALID_ID_2).is_expired()
        }));
        assert_eq!(
            QuickLookOpenGate::evaluate(&cache.original_download_state(VALID_ID_2)),
            QuickLookOpenGate::BlockedExpired
        );
        // Re-enqueue and explicit retry must NOT invoke downloader again.
        cache.enqueue_eager_original_downloads(
            srv,
            user,
            &[VALID_ID_2.to_string()],
            Arc::clone(&dl),
        );
        cache.retry_original_download(srv, user, VALID_ID_2, dl);
        assert_eq!(calls.load(Ordering::Relaxed), 1);

        // Explicit mark_expired evicts thumb, original, and live_video files immediately.
        cache.mark_expired(VALID_ID_1);
        assert!(cache.original_download_state(VALID_ID_1).is_expired());
        assert!(!orig_path.exists());
        assert!(!live_path.exists());
        assert!(cache
            .get(srv, user, VALID_ID_1, AttachmentVariant::Thumb)
            .is_none());
        assert!(cache
            .cached_live_video_file_path(srv, user, VALID_ID_1)
            .is_none());
        let events = seen.lock().unwrap().clone();
        assert!(events
            .iter()
            .any(|(id, st)| id == VALID_ID_1 && st.is_expired()));
        assert!(events
            .iter()
            .any(|(id, st)| id == VALID_ID_2 && st.is_expired()));

        cache.unsubscribe_original_state(obs_id);
        cache.clear_for_disconnect();
        let _ = std::fs::remove_dir_all(&temp);
    }

    #[test]
    fn bounded_lru_cache_evicts_least_recently_used_by_entry_and_byte_budget() {
        let mut cache = BoundedLruCache::new(3, 100);
        let sg = cache.session_generation();
        let cg = cache.channel_generation();
        let key = |id: &str| {
            DecodedTextureCacheKey::new(TextureCacheKind::AttachmentThumb, "srv", "me", id, "thumb")
        };

        assert!(cache.insert_if_current(key("a"), 1u8, 40, sg, cg));
        assert!(cache.insert_if_current(key("b"), 2u8, 40, sg, cg));
        // Touch "a" so "b" becomes least recently used.
        assert_eq!(cache.get(&key("a")), Some(&1u8));
        // Inserting "c" (40 bytes) exceeds 100-byte budget -> evicts "b".
        assert!(cache.insert_if_current(key("c"), 3u8, 40, sg, cg));
        assert_eq!(cache.get(&key("b")), None);
        assert_eq!(cache.get(&key("a")), Some(&1u8));
        assert_eq!(cache.get(&key("c")), Some(&3u8));
        assert_eq!(cache.total_bytes(), 80);

        // Oversized single entry is rejected without evicting existing entries.
        assert!(!cache.insert_if_current(key("huge"), 99u8, 101, sg, cg));
        assert_eq!(cache.len(), 2);
        assert_eq!(cache.total_bytes(), 80);

        // Entry-count cap eviction (max_entries = 3).
        assert!(cache.insert_if_current(key("d"), 4u8, 10, sg, cg));
        assert_eq!(cache.len(), 3);
        assert_eq!(cache.total_bytes(), 90);
        // "a" was accessed before "c", so inserting "e" evicts "a".
        assert!(cache.insert_if_current(key("e"), 5u8, 10, sg, cg));
        assert_eq!(cache.len(), 3);
        assert_eq!(cache.get(&key("a")), None);
        assert_eq!(cache.get(&key("c")), Some(&3u8));
        assert_eq!(cache.get(&key("d")), Some(&4u8));
        assert_eq!(cache.get(&key("e")), Some(&5u8));
    }

    #[test]
    fn bounded_lru_cache_invalidates_generations_on_channel_server_and_disconnect() {
        let mut cache = BoundedLruCache::new(16, 1024);
        let sg0 = cache.session_generation();
        let cg0 = cache.channel_generation();
        let thumb = DecodedTextureCacheKey::new(
            TextureCacheKind::AttachmentThumb,
            "https://srv1",
            "alice",
            "att_1",
            "thumb",
        );
        let full = DecodedTextureCacheKey::new(
            TextureCacheKind::AttachmentFull,
            "https://srv1",
            "alice",
            "att_1",
            "orig",
        );
        let pending = DecodedTextureCacheKey::new(
            TextureCacheKind::PendingPreview,
            "https://srv1",
            "alice",
            "p1",
            "123",
        );
        let avatar = DecodedTextureCacheKey::new(
            TextureCacheKind::Avatar,
            "https://srv1",
            "alice",
            "bob",
            "etag1",
        );

        assert!(cache.insert_if_current(thumb.clone(), "t", 10, sg0, cg0));
        assert!(cache.insert_if_current(full.clone(), "f", 20, sg0, cg0));
        assert!(cache.insert_if_current(pending.clone(), "p", 5, sg0, cg0));
        assert!(cache.insert_if_current(avatar.clone(), "av", 15, sg0, cg0));

        // Channel switch evicts decrypted media & pending previews, keeps session avatars.
        cache.clear_for_channel_switch();
        assert_eq!(cache.get(&thumb), None);
        assert_eq!(cache.get(&full), None);
        assert_eq!(cache.get(&pending), None);
        assert_eq!(cache.get(&avatar), Some(&"av"));
        assert_eq!(cache.total_bytes(), 15);
        // Stale channel-scoped decode from pre-switch generation is rejected.
        assert!(!cache.insert_if_current(thumb.clone(), "stale", 10, sg0, cg0));
        // Avatar decode from same session generation is still accepted.
        let avatar2 = DecodedTextureCacheKey::new(
            TextureCacheKind::Avatar,
            "https://srv1",
            "alice",
            "carol",
            "etag2",
        );
        assert!(cache.insert_if_current(avatar2.clone(), "av2", 12, sg0, cg0));

        // Server switch wipes everything including avatars and bumps session generation.
        cache.clear_for_server_switch();
        assert!(cache.is_empty());
        assert_eq!(cache.total_bytes(), 0);
        assert!(!cache.insert_if_current(avatar.clone(), "stale_av", 15, sg0, cg0));

        let sg1 = cache.session_generation();
        let cg1 = cache.channel_generation();
        assert!(cache.insert_if_current(avatar.clone(), "fresh", 15, sg1, cg1));
        cache.clear_for_disconnect();
        assert!(cache.is_empty());
        assert_eq!(cache.total_bytes(), 0);
        assert!(!cache.insert_if_current(avatar, "after_disc", 15, sg1, cg1));
    }

    #[test]
    fn estimate_decoded_rgba_bytes_saturates() {
        assert_eq!(estimate_decoded_rgba_bytes(10, 20), 800);
        assert_eq!(estimate_decoded_rgba_bytes(u32::MAX, u32::MAX), usize::MAX);
    }
}
