//! Typed HTTP client for the Mumbo control plane (`protocol/openapi.yaml`).
//!
//! Uses a clean [`HttpTransport`] trait so unit tests run fully offline while
//! [`StdHttpTransport`] provides zero-extra-dependency `http://` networking via
//! `std::net::TcpStream` for local development and integration testing.

use std::collections::{HashMap, VecDeque};
use std::fmt;
use std::io::{BufRead, BufReader, Cursor, Read, Write};
use std::net::{TcpStream, ToSocketAddrs};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use mumbo_core::{
    ApiErrorEnvelope, AuthLogoutRequest, AuthMeResponse, AuthRefreshRequest, AuthSessionRequest,
    AuthSessionResponse, Channel, ChannelsResponse, CreateChannelRequest, HealthResponse,
    JoinTokenRequest, JoinTokenResponse, PresenceParticipant, PresenceResponse,
    PublicStatusResponse, ServerInfo,
};
pub use mumbo_core::{
    AudioMixPreferences, AudioMixPreferencesUpdate, AudioMixReason, AudioMixSyncState,
    DownlinkAudioMode, SetTypingRequest, SpeakerMixPreference, TokenAudioMixConfig,
    TypingStatusResponse, TypingUpdatedEvent, TypingUpdatedPayload, TYPING_UPDATED_EVENT_TYPE,
};
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};

use crate::attachments::{
    build_multipart_upload_body, generate_multipart_boundary, is_iso_bmff_video,
    is_valid_attachment_id, normalize_image_mime_type, normalize_live_video_mime_type,
    AttachmentDownloadResult, AttachmentResponse, AttachmentVariant, CreateMessageRequest,
    MessageDto, MessageFormat, MessageListResponse, MessageMutationResponse,
    MAX_ATTACHMENTS_PER_MESSAGE, MAX_ATTACHMENT_DOWNLOAD_BYTES, MAX_LIVE_VIDEO_BYTES,
    MAX_LIVE_VIDEO_DOWNLOAD_BYTES, MAX_UPLOAD_BYTES,
};

fn default_true() -> bool {
    true
}

/// Optional server retention policy advertised on `GET /api/v1/server`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct RetentionPolicyInfo {
    pub message_retention_seconds: i64,
    pub attachment_retention_seconds: i64,
    pub max_retention_seconds: i64,
}

/// Optional server-level capability metadata parsed alongside [`ServerInfo`]
/// without modifying `mumbo_core::ServerInfo`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ServerCapabilities {
    #[serde(default)]
    pub server_loopback_enabled: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub retention_policy: Option<RetentionPolicyInfo>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub auth_mode: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub allow_local_accounts: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub guest_direct_messages: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub admin_api_available: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub server_audio_mix: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_downlink_audio_mode: Option<String>,
}

impl ServerCapabilities {
    /// Returns the trimmed, lowercased `auth_mode` when present and non-empty.
    pub fn normalized_auth_mode(&self) -> Option<String> {
        self.auth_mode
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(|s| s.to_ascii_lowercase())
    }

    /// Returns `true` when the server explicitly advertises `capabilities.server_audio_mix: true`.
    pub fn supports_server_audio_mix(&self) -> bool {
        self.server_audio_mix == Some(true)
    }

    /// Returns the trimmed, lowercased `default_downlink_audio_mode` when present and non-empty.
    pub fn normalized_default_downlink_audio_mode(&self) -> Option<String> {
        self.default_downlink_audio_mode
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(|s| s.to_ascii_lowercase())
    }

    /// Resolves the server's advertised default downlink mode, falling back
    /// safely to [`DownlinkAudioMode::Direct`] for unknown modes or legacy servers.
    pub fn default_downlink_mode(&self) -> DownlinkAudioMode {
        match self.normalized_default_downlink_audio_mode().as_deref() {
            Some("mixed") if self.supports_server_audio_mix() => DownlinkAudioMode::Mixed,
            Some("direct") => DownlinkAudioMode::Direct,
            None if self.supports_server_audio_mix() => DownlinkAudioMode::Mixed,
            _ => DownlinkAudioMode::Direct,
        }
    }

    /// Returns `true` only when the server explicitly advertises `allow_local_accounts: false`.
    pub fn are_local_accounts_explicitly_disabled(&self) -> bool {
        self.allow_local_accounts == Some(false)
    }

    /// Returns `true` only when the server explicitly advertises `guest_direct_messages: false`.
    pub fn are_guest_direct_messages_explicitly_disabled(&self) -> bool {
        self.guest_direct_messages == Some(false)
    }

    /// Returns `true` when `auth_mode` requires an invite code during local registration.
    pub fn requires_invite_for_registration(&self) -> bool {
        self.normalized_auth_mode().as_deref() == Some("invite_only")
    }

    /// Returns `true` when `auth_mode` requires a server passphrase during local registration.
    pub fn requires_passphrase_for_registration(&self) -> bool {
        self.normalized_auth_mode().as_deref() == Some("passphrase")
    }
}

/// Request payload for `POST /api/v1/channels/{id}/token/refresh`.
///
/// Always serializes an explicit `preferred_audio_mix_mode` (`"mixed"` or
/// `"direct"`) so the server never retains a stale preference across refreshes.
/// `Debug` strictly redacts `password` and `previous_token`.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RefreshJoinTokenRequest {
    pub identity: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub display_name: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub metadata: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub password: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub previous_token: Option<String>,
    pub preferred_audio_mix_mode: DownlinkAudioMode,
}

impl fmt::Debug for RefreshJoinTokenRequest {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("RefreshJoinTokenRequest")
            .field("identity", &self.identity)
            .field("display_name", &self.display_name)
            .field("metadata_len", &self.metadata.len())
            .field("password", &self.password.as_ref().map(|_| "[REDACTED]"))
            .field(
                "previous_token",
                &self.previous_token.as_ref().map(|_| "[REDACTED]"),
            )
            .field("preferred_audio_mix_mode", &self.preferred_audio_mix_mode)
            .finish()
    }
}

/// Request payload for `POST /api/v1/loopback/session`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CreateLoopbackSessionRequest {
    pub identity: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub channel_id: Option<String>,
}

/// Ephemeral dual-identity loopback session response from `POST /api/v1/loopback/session`.
/// `Debug` strictly redacts `publisher_token`, `subscriber_token`, and `room_name`.
#[derive(Clone, PartialEq, Eq, Deserialize)]
pub struct LoopbackSessionResponse {
    pub session_id: String,
    pub room_name: String,
    pub url: String,
    pub audio_profile: String,
    pub publisher_identity: String,
    pub subscriber_identity: String,
    pub publisher_token: String,
    pub subscriber_token: String,
    pub token_ttl_seconds: i64,
    pub expires_at: String,
}

impl fmt::Debug for LoopbackSessionResponse {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("LoopbackSessionResponse")
            .field("session_id", &self.session_id)
            .field("room_name", &"[REDACTED]")
            .field("url", &self.url)
            .field("audio_profile", &self.audio_profile)
            .field("publisher_identity", &self.publisher_identity)
            .field("subscriber_identity", &self.subscriber_identity)
            .field("publisher_token", &"[REDACTED]")
            .field("subscriber_token", &"[REDACTED]")
            .field("token_ttl_seconds", &self.token_ttl_seconds)
            .field("expires_at", &self.expires_at)
            .finish()
    }
}

/// Optional per-channel E2EE and media-ACL metadata parsed alongside
/// [`Channel`] without modifying `mumbo_core::Channel`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChannelCapabilities {
    #[serde(default)]
    pub e2ee_enabled: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub e2ee_mode: Option<String>,
    #[serde(default = "default_true")]
    pub allow_screen_share: bool,
    #[serde(default = "default_true")]
    pub allow_video: bool,
}

impl Default for ChannelCapabilities {
    fn default() -> Self {
        Self {
            e2ee_enabled: false,
            e2ee_mode: None,
            allow_screen_share: true,
            allow_video: true,
        }
    }
}

fn normalize_node_id(value: Option<String>) -> Option<String> {
    value
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
}

/// Optional per-channel media node routing metadata parsed alongside
/// [`Channel`] without modifying `mumbo_core::Channel`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChannelNodeRouting {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub voice_node_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stream_node_id: Option<String>,
}

impl ChannelNodeRouting {
    /// Trims whitespace and converts empty strings to `None`.
    pub fn normalized(self) -> Self {
        Self {
            voice_node_id: normalize_node_id(self.voice_node_id),
            stream_node_id: normalize_node_id(self.stream_node_id),
        }
    }

    /// Returns `true` when an explicit stream node differs from the voice node.
    pub fn is_explicitly_split(&self) -> bool {
        let Some(stream_id) = self
            .stream_node_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        else {
            return false;
        };
        let voice_id = self
            .voice_node_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty());
        Some(stream_id) != voice_id
    }
}

/// Optional split-node routing metadata parsed alongside
/// `mumbo_core::JoinTokenResponse` without modifying `mumbo-core`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct JoinTokenNodeRouting {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub voice_node_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub voice_node_region: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stream_node_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stream_node_region: Option<String>,
    #[serde(default)]
    pub stream_split: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub live_room_name: Option<String>,
}

impl JoinTokenNodeRouting {
    /// Normalizes optional string fields (empty strings become `None`).
    pub fn normalized(self) -> Self {
        Self {
            voice_node_id: normalize_node_id(self.voice_node_id),
            voice_node_region: normalize_node_id(self.voice_node_region),
            stream_node_id: normalize_node_id(self.stream_node_id),
            stream_node_region: normalize_node_id(self.stream_node_region),
            stream_split: self.stream_split,
            live_room_name: normalize_node_id(self.live_room_name),
        }
    }
}

/// Role requested when minting a secondary Live-Stream room token via
/// `POST /api/v1/channels/{id}/live/token`.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum LiveStreamTokenRole {
    #[default]
    Viewer,
    Broadcaster,
}

impl LiveStreamTokenRole {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Viewer => "viewer",
            Self::Broadcaster => "broadcaster",
        }
    }
}

/// Request payload for `POST /api/v1/channels/{id}/live/token`.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct LiveStreamTokenRequest {
    pub role: LiveStreamTokenRole,
}

/// Response payload for `POST /api/v1/channels/{id}/live/token`
/// (`LiveTokenResponse` in `protocol/openapi.yaml`).
///
/// Custom `Debug` redacts `token` and strips URL userinfo/query/fragment.
#[derive(Clone, PartialEq, Eq, Deserialize)]
pub struct LiveStreamTokenResponse {
    pub url: String,
    pub token: String,
    pub channel_id: String,
    pub room_name: String,
    pub stream_node_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stream_node_region: Option<String>,
    pub role: LiveStreamTokenRole,
    pub identity: String,
    pub display_name: String,
    pub expires_at: String,
    pub token_ttl_seconds: u64,
    pub server_time: String,
}

impl fmt::Debug for LiveStreamTokenResponse {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("LiveStreamTokenResponse")
            .field("url", &redact_url_for_debug(&self.url))
            .field("token", &"[REDACTED]")
            .field("channel_id", &self.channel_id)
            .field("room_name", &self.room_name)
            .field("stream_node_id", &self.stream_node_id)
            .field("stream_node_region", &self.stream_node_region)
            .field("role", &self.role)
            .field("identity", &self.identity)
            .field("display_name", &self.display_name)
            .field("expires_at", &self.expires_at)
            .field("token_ttl_seconds", &self.token_ttl_seconds)
            .field("server_time", &self.server_time)
            .finish()
    }
}

/// Media node capability advertised by `GET /api/v1/admin/nodes`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MediaNodeCapability {
    Voice,
    Stream,
}

/// Health probe status for a distributed media node.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MediaNodeHealthStatus {
    #[default]
    Unknown,
    Healthy,
    Degraded,
    Unhealthy,
}

impl MediaNodeHealthStatus {
    pub const fn label(self) -> &'static str {
        match self {
            Self::Unknown => "unknown",
            Self::Healthy => "healthy",
            Self::Degraded => "degraded",
            Self::Unhealthy => "unhealthy",
        }
    }
}

/// Redacted media node entry returned by `GET /api/v1/admin/nodes`
/// (`MediaNode` in `protocol/openapi.yaml`). Never contains `api_secret` or raw `api_key`.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MediaNode {
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub region: String,
    pub ws_url: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub api_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub public_whip_url: Option<String>,
    #[serde(default)]
    pub has_api_key: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub api_key_hint: Option<String>,
    #[serde(default)]
    pub has_api_secret: bool,
    #[serde(default)]
    pub capabilities: Vec<MediaNodeCapability>,
    #[serde(default)]
    pub enabled: bool,
    #[serde(default)]
    pub is_default: bool,
    #[serde(default)]
    pub priority: i32,
    #[serde(default)]
    pub max_rooms: i32,
    #[serde(default)]
    pub health_status: MediaNodeHealthStatus,
    #[serde(default)]
    pub health_latency_ms: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_probe_at: Option<String>,
    #[serde(default)]
    pub voice_channel_count: i64,
    #[serde(default)]
    pub stream_channel_count: i64,
    #[serde(default)]
    pub created_at: String,
    #[serde(default)]
    pub updated_at: String,
}

impl fmt::Debug for MediaNode {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("MediaNode")
            .field("id", &self.id)
            .field("name", &self.name)
            .field("region", &self.region)
            .field("ws_url", &redact_url_for_debug(&self.ws_url))
            .field(
                "api_url",
                &self.api_url.as_deref().map(redact_url_for_debug),
            )
            .field(
                "public_whip_url",
                &self.public_whip_url.as_deref().map(redact_url_for_debug),
            )
            .field("has_api_key", &self.has_api_key)
            .field("api_key_hint", &self.api_key_hint)
            .field("has_api_secret", &self.has_api_secret)
            .field("capabilities", &self.capabilities)
            .field("enabled", &self.enabled)
            .field("is_default", &self.is_default)
            .field("priority", &self.priority)
            .field("max_rooms", &self.max_rooms)
            .field("health_status", &self.health_status)
            .field("health_latency_ms", &self.health_latency_ms)
            .field("last_probe_at", &self.last_probe_at)
            .field("voice_channel_count", &self.voice_channel_count)
            .field("stream_channel_count", &self.stream_channel_count)
            .finish()
    }
}

impl MediaNode {
    pub fn supports_voice(&self) -> bool {
        self.capabilities.contains(&MediaNodeCapability::Voice)
    }

    pub fn supports_stream(&self) -> bool {
        self.capabilities.contains(&MediaNodeCapability::Stream)
    }

    /// Formats the Apple-aligned picker label (`name · region` with status suffix when degraded/unhealthy).
    pub fn picker_label(&self) -> String {
        let base = if self.region.trim().is_empty() {
            self.name.clone()
        } else {
            format!("{} · {}", self.name, self.region.trim())
        };
        match (self.enabled, self.health_status) {
            (false, _) => format!("{base} (disabled)"),
            (true, MediaNodeHealthStatus::Healthy) => base,
            (true, status) if status != MediaNodeHealthStatus::Unknown => {
                format!("{base} ({})", status.label())
            }
            (true, _) => base,
        }
    }
}

/// Response wrapper for `GET /api/v1/admin/nodes` (`MediaNodeListResponse`).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct MediaNodeListResponse {
    #[serde(default)]
    pub items: Vec<MediaNode>,
}

/// Extended `CreateChannelRequest` wrapper supporting optional media node
/// bindings without modifying `mumbo_core::CreateChannelRequest`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CreateChannelWithNodesRequest {
    #[serde(flatten)]
    pub base: CreateChannelRequest,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub voice_node_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stream_node_id: Option<String>,
}

impl CreateChannelWithNodesRequest {
    pub fn normalized(mut self) -> Self {
        self.voice_node_id = normalize_node_id(self.voice_node_id);
        self.stream_node_id = normalize_node_id(self.stream_node_id);
        self
    }
}

/// Partial update payload matching `UpdateChannelRequest` in
/// `protocol/openapi.yaml`. `Some("")` explicitly clears a node binding back
/// to the default node; `None` leaves it unchanged.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct UpdateChannelRequest {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub voice_node_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stream_node_id: Option<String>,
}

/// Caller effective permissions summary matching `protocol/openapi.yaml`,
/// including the `#531` `move` ACL flag (defaults to `false` when omitted by
/// older servers) without modifying `mumbo_core::EffectivePermissions`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct EffectivePermissions {
    #[serde(default)]
    pub traverse: bool,
    #[serde(default)]
    pub enter: bool,
    #[serde(default)]
    pub speak: bool,
    #[serde(default)]
    pub text_message: bool,
    #[serde(default)]
    pub screen_share: bool,
    #[serde(default)]
    pub screen_share_audio: bool,
    #[serde(default)]
    pub camera: bool,
    #[serde(default)]
    pub write_acl: bool,
    #[serde(default, rename = "move")]
    pub move_perm: bool,
    #[serde(default)]
    pub create_invite: bool,
}

impl EffectivePermissions {
    /// Returns whether the caller holds the `move` ACL permission on this channel.
    pub fn can_move(&self) -> bool {
        self.move_perm
    }
}

/// Request payload for `POST /api/v1/channels/{id}/participants/{identity}/move`.
/// `Debug` strictly redacts `password`.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MoveChannelParticipantRequest {
    pub target_channel_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub password: Option<String>,
}

impl fmt::Debug for MoveChannelParticipantRequest {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("MoveChannelParticipantRequest")
            .field("target_channel_id", &self.target_channel_id)
            .field("reason", &self.reason)
            .field("password", &self.password.as_ref().map(|_| "[REDACTED]"))
            .finish()
    }
}

/// Request payload for `POST /api/v1/admin/rooms/{roomName}/participants/{identity}/move`.
/// Matches `AdminMoveRequest` (`additionalProperties: false` — no password field).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct AdminMoveParticipantRequest {
    target_channel_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    reason: Option<String>,
}

/// Response payload for ACL and admin participant move endpoints (aligned with
/// `AdminModerationResponse` in `protocol/openapi.yaml`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MoveChannelParticipantResponse {
    pub room_name: String,
    pub identity: String,
    pub action: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    pub ok: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target_channel_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub destination_room: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub move_mode: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub request_id: Option<String>,
}

/// Target-channel password failure returned by the ACL move endpoint.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ChannelPasswordError {
    Required,
    Invalid,
}

/// Returns `true` when `err` is `403 move_permission_denied`.
pub fn is_move_permission_denied(err: &ApiError) -> bool {
    matches!(
        err,
        ApiError::Http {
            status: 403,
            code,
            ..
        } if code == "move_permission_denied"
    )
}

/// Returns `true` when `err` is `409 stream_not_split`.
pub fn is_stream_not_split_error(err: &ApiError) -> bool {
    matches!(
        err,
        ApiError::Http {
            status: 409,
            code,
            ..
        } if code == "stream_not_split"
    )
}

/// Returns `true` when `err` is `409 e2ee_live_split_forbidden`.
pub fn is_e2ee_live_split_forbidden_error(err: &ApiError) -> bool {
    matches!(
        err,
        ApiError::Http {
            status: 409,
            code,
            ..
        } if code == "e2ee_live_split_forbidden"
    )
}

/// Returns `true` when `err` indicates an expired attachment (`410 Gone` / `attachment_expired`).
pub fn is_attachment_expired_error(err: &ApiError) -> bool {
    matches!(
        err,
        ApiError::Http {
            status: 410,
            code,
            ..
        } if code.is_empty() || code == "http_error" || code == "attachment_expired"
    )
}

/// Classifies `403 channel_password_required` / `invalid_channel_password` errors.
pub fn channel_password_error(err: &ApiError) -> Option<ChannelPasswordError> {
    match err {
        ApiError::Http {
            status: 403, code, ..
        } if code == "channel_password_required" => Some(ChannelPasswordError::Required),
        ApiError::Http {
            status: 403, code, ..
        } if code == "invalid_channel_password" => Some(ChannelPasswordError::Invalid),
        _ => None,
    }
}

const DEFAULT_TIMEOUT: Duration = Duration::from_secs(10);
/// Bounded per-tick timeout for lightweight `GET /healthz` keep-alive probes.
pub const DEFAULT_PROBE_TIMEOUT: Duration = Duration::from_millis(2_500);
const MAX_IDLE_CONNS_PER_HOST: usize = 4;
const MAX_IDLE_HOSTS: usize = 32;
const IDLE_CONN_TTL: Duration = Duration::from_secs(30);
const PREWARM_TIMEOUT: Duration = Duration::from_millis(1_500);
const DEFAULT_SSE_READ_TIMEOUT: Duration = Duration::from_secs(35);
const MAX_RESPONSE_BYTES: usize = 4 * 1024 * 1024;
const MAX_SSE_HEADER_BYTES: usize = 64 * 1024;
const MAX_SSE_LINE_BYTES: usize = 1024 * 1024;
const MAX_SSE_DATA_BYTES: usize = 2 * 1024 * 1024;

/// Optional per-channel read-receipt summary parsed from authenticated
/// `GET /api/v1/channels` without modifying `mumbo_core::Channel`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChannelReadSummary {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub unread_count: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_read_message_id: Option<String>,
}

/// Request payload for `PUT /api/v1/channels/{id}/read-cursor` and
/// `PUT /api/v1/direct-messages/{identity}/read-cursor`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SetReadCursorRequest {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub identity: Option<String>,
    pub last_read_message_id: String,
}

/// Re-exported `mumbo-core` read-receipt and direct-message/mention DTOs.
/// `PeerReadReceipt` and `ReadCursorUpdatedPayload` strictly omit `unread_count`.
/// `DirectConversation` and `DirectMessageCreatedEvent` redact private DM data in `Debug`.
pub use mumbo_core::{
    ChatMessage, CreateMessageRequest as CoreCreateMessageRequest, DirectConversation,
    DirectConversationListResponse, DirectMessageCreatedEvent, MessageReactionResponse,
    MessageReactionsUpdatedPayload, PeerReadReceipt, ReactionSummary, ReadCursor,
    ReadCursorUpdatedPayload, DIRECT_MESSAGE_CREATED_EVENT_TYPE, DIRECT_MESSAGE_DELETED_EVENT_TYPE,
    MESSAGE_DELETED_EVENT_TYPE, MESSAGE_REACTIONS_UPDATED_EVENT_TYPE,
};

/// Response payload for `GET /api/v1/channels/{id}/read-cursors`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChannelReadCursorsResponse {
    pub channel_id: String,
    #[serde(default)]
    pub read_cursors: Vec<ReadCursor>,
    #[serde(default)]
    pub total_readers: usize,
}

/// Caller's own DM read cursor matching `protocol/openapi.yaml` (`DirectReadCursor`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DirectReadCursor {
    pub identity: String,
    pub peer_identity: String,
    pub last_read_message_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_read_seq: Option<u64>,
    #[serde(default)]
    pub unread_count: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub updated_at: Option<String>,
}

/// Response payload for `GET/PUT /api/v1/direct-messages/{identity}/read-cursor`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DirectReadCursorResponse {
    pub peer_identity: String,
    pub self_cursor: DirectReadCursor,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub peer_cursor: Option<PeerReadReceipt>,
}

/// Response payload for `GET /api/v1/direct-messages/{identity}`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DirectMessageListResponse {
    #[serde(default)]
    pub messages: Vec<MessageDto>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub next_cursor: Option<String>,
    pub has_more: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub self_cursor: Option<DirectReadCursor>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub peer_cursor: Option<PeerReadReceipt>,
}

/// Scope for `read_cursor_updated` SSE payloads.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ReadCursorScope {
    Channel,
    Direct,
}

impl ReadCursorScope {
    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "channel" => Some(Self::Channel),
            "direct" => Some(Self::Direct),
            _ => None,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Channel => "channel",
            Self::Direct => "direct",
        }
    }
}

/// Wire-format `read_cursor_updated` SSE event (`protocol/openapi.yaml`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReadCursorUpdatedEvent {
    #[serde(default)]
    pub id: u64,
    #[serde(default)]
    pub timestamp: String,
    #[serde(rename = "type")]
    pub event_type: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub channel_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub room_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub identity: Option<String>,
    pub read_cursor: ReadCursorUpdatedPayload,
}

impl ReadCursorUpdatedEvent {
    pub fn scope(&self) -> Option<ReadCursorScope> {
        ReadCursorScope::parse(&self.read_cursor.scope)
    }
}

/// Result of `GET /api/v1/users/{id}/avatar`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AvatarDownloadResult {
    Data {
        bytes: Vec<u8>,
        mime_type: String,
        etag: Option<String>,
    },
    NotModified,
    NotFound,
}

/// Public event types emitted by `GET /api/v1/events` (`server/internal/api/events_stream.go`).
pub const SSE_EVENT_CHANNEL_CREATED: &str = "channel_created";
pub const SSE_EVENT_CHANNEL_UPDATED: &str = "channel_updated";
pub const SSE_EVENT_CHANNEL_DELETED: &str = "channel_deleted";
pub const SSE_EVENT_PRESENCE_UPDATED: &str = "presence_updated";
pub const SSE_EVENT_MESSAGE_CREATED: &str = "message_created";
pub const SSE_EVENT_MESSAGE_UPDATED: &str = "message_updated";
pub const SSE_EVENT_MESSAGE_EDITED_ALIAS: &str = "message_edited";
pub const SSE_EVENT_MESSAGE_DELETED: &str = MESSAGE_DELETED_EVENT_TYPE;
pub const SSE_EVENT_DIRECT_MESSAGE_CREATED: &str = DIRECT_MESSAGE_CREATED_EVENT_TYPE;
pub const SSE_EVENT_DIRECT_MESSAGE_UPDATED: &str = "direct_message_updated";
pub const SSE_EVENT_DIRECT_MESSAGE_EDITED_ALIAS: &str = "direct_message_edited";
pub const SSE_EVENT_DIRECT_MESSAGE_DELETED: &str = DIRECT_MESSAGE_DELETED_EVENT_TYPE;
pub const SSE_EVENT_MESSAGE_REACTIONS_UPDATED: &str = MESSAGE_REACTIONS_UPDATED_EVENT_TYPE;
pub const MAX_MESSAGE_BODY_BYTES: usize = 4096;
pub const MAX_REACTION_EMOJI_BYTES: usize = 64;

/// Response payload for `DELETE /api/v1/channels/{id}/messages/{messageId}` and
/// `DELETE /api/v1/direct-messages/{identity}/messages/{messageId}` matching
/// `protocol/openapi.yaml` (`MessageDeleteResponse`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MessageDeleteResponse {
    pub message: MessageDto,
    #[serde(default)]
    pub deleted: bool,
    #[serde(default)]
    pub already_deleted: bool,
}

/// Request payload for `PATCH /api/v1/channels/{id}/messages/{messageId}` and
/// `PATCH /api/v1/direct-messages/{identity}/messages/{messageId}` matching
/// `protocol/openapi.yaml` (`UpdateMessageRequest`).
///
/// Omitted optional fields (`None`) preserve existing server values;
/// `mention_identities: Some(vec![])` explicitly clears mentions.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UpdateMessageRequest {
    pub body: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub format: Option<MessageFormat>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mention_identities: Option<Vec<String>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mention_all: Option<bool>,
}

/// Ephemeral private SSE event delivered exclusively to DM participants when a
/// direct message is edited. Always carries `id == 0` and redacts `identity`
/// and `message` in `Debug`.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DirectMessageUpdatedEvent {
    #[serde(default)]
    pub id: u64,
    #[serde(default)]
    pub timestamp: String,
    #[serde(rename = "type")]
    pub event_type: String,
    #[serde(default)]
    pub identity: String,
    pub message: ChatMessage,
}

impl fmt::Debug for DirectMessageUpdatedEvent {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("DirectMessageUpdatedEvent")
            .field("id", &self.id)
            .field("timestamp", &self.timestamp)
            .field("event_type", &self.event_type)
            .field("identity", &"<redacted>")
            .field("message", &"<redacted>")
            .finish()
    }
}
pub const SSE_EVENT_READ_CURSOR_UPDATED: &str = "read_cursor_updated";
pub const SSE_EVENT_TYPING_UPDATED: &str = TYPING_UPDATED_EVENT_TYPE;
pub const SSE_EVENT_LIVE_STREAM_STARTED: &str = "live_stream_started";
pub const SSE_EVENT_LIVE_STREAM_UPDATED: &str = "live_stream_updated";
pub const SSE_EVENT_LIVE_STREAM_ENDED: &str = "live_stream_ended";
pub const SSE_EVENT_LAG: &str = "lag";

/// Dual-track live stream origin (`screen_share` direct publish vs `whip` ingress).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum LiveStreamSource {
    ScreenShare,
    Whip,
}

impl LiveStreamSource {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::ScreenShare => "screen_share",
            Self::Whip => "whip",
        }
    }

    pub const fn badge_label(self) -> &'static str {
        match self {
            Self::ScreenShare => "SCREEN",
            Self::Whip => "WHIP",
        }
    }
}

/// Supported WHIP live stream encoding presets (`protocol/openapi.yaml`).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub enum LiveStreamPreset {
    #[default]
    #[serde(rename = "bypass")]
    Bypass,
    #[serde(rename = "720p30")]
    P720Fps30,
    #[serde(rename = "1080p60")]
    P1080Fps60,
}

impl LiveStreamPreset {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Bypass => "bypass",
            Self::P720Fps30 => "720p30",
            Self::P1080Fps60 => "1080p60",
        }
    }

    pub const fn display_label(self) -> &'static str {
        match self {
            Self::Bypass => "Bypass",
            Self::P720Fps30 => "720p30",
            Self::P1080Fps60 => "1080p60",
        }
    }
}

/// Lifecycle state for a tracked channel live stream.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum LiveStreamStatus {
    Pending,
    Buffering,
    Live,
    Ending,
    Error,
}

impl LiveStreamStatus {
    pub const fn is_active(self) -> bool {
        matches!(self, Self::Pending | Self::Buffering | Self::Live)
    }
}

/// Sanitized live stream entry returned by `GET /api/v1/channels/{id}/live`
/// and `live_stream_*` SSE events. Strictly omits `stream_key` and `whip_url`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LiveStream {
    pub stream_id: String,
    pub channel_id: String,
    pub room_name: String,
    pub source: LiveStreamSource,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ingress_id: Option<String>,
    pub participant_identity: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub owner_identity: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub preset: Option<LiveStreamPreset>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub enable_transcoding: Option<bool>,
    pub status: LiveStreamStatus,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub has_stream_key: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub track_sid: Option<String>,
    #[serde(default)]
    pub has_audio: bool,
    #[serde(default)]
    pub has_video: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub started_at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub updated_at: Option<String>,
}

/// Sanitized response for `GET /api/v1/channels/{id}/live`.
/// Strictly omits `stream_key` and `whip_url`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChannelLiveResponse {
    pub channel_id: String,
    pub room_name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub voice_node_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stream_node_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stream_node_region: Option<String>,
    #[serde(default)]
    pub stream_split: bool,
    pub e2ee_enabled: bool,
    pub whip_available: bool,
    pub max_concurrent_streams: usize,
    pub active_count: usize,
    #[serde(default)]
    pub streams: Vec<LiveStream>,
}

/// Request payload for `POST /api/v1/channels/{id}/live/whip`.
/// `Debug` strictly redacts `password`.
#[derive(Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct CreateWhipIngressRequest {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub preset: Option<LiveStreamPreset>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub password: Option<String>,
}

impl fmt::Debug for CreateWhipIngressRequest {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("CreateWhipIngressRequest")
            .field("title", &self.title)
            .field("preset", &self.preset)
            .field("password", &self.password.as_ref().map(|_| "[REDACTED]"))
            .finish()
    }
}

/// One-time response for `POST /api/v1/channels/{id}/live/whip`.
/// `Debug` strictly redacts `whip_url` and `stream_key`.
#[derive(Clone, PartialEq, Eq, Deserialize)]
pub struct CreateWhipIngressResponse {
    pub ingress_id: String,
    pub channel_id: String,
    pub room_name: String,
    pub participant_identity: String,
    pub owner_identity: String,
    pub title: String,
    pub preset: LiveStreamPreset,
    pub enable_transcoding: bool,
    pub whip_url: String,
    pub stream_key: String,
    pub has_stream_key: bool,
    pub status: LiveStreamStatus,
    pub created_at: String,
    #[serde(default)]
    pub idle_expires_at: Option<String>,
}

impl fmt::Debug for CreateWhipIngressResponse {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("CreateWhipIngressResponse")
            .field("ingress_id", &self.ingress_id)
            .field("channel_id", &self.channel_id)
            .field("room_name", &self.room_name)
            .field("participant_identity", &self.participant_identity)
            .field("owner_identity", &self.owner_identity)
            .field("title", &self.title)
            .field("preset", &self.preset)
            .field("enable_transcoding", &self.enable_transcoding)
            .field("whip_url", &"[REDACTED]")
            .field("stream_key", &"[REDACTED]")
            .field("has_stream_key", &self.has_stream_key)
            .field("status", &self.status)
            .field("created_at", &self.created_at)
            .field("idle_expires_at", &self.idle_expires_at)
            .finish()
    }
}

/// Response payload for `DELETE /api/v1/channels/{id}/live/whip/{ingressID}`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DeleteWhipIngressResponse {
    pub ingress_id: String,
    pub channel_id: String,
    pub room_name: String,
    pub deleted: bool,
}

/// Wire-format JSON payload for `GET /api/v1/events` frames.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PublicEvent {
    #[serde(default)]
    pub id: u64,
    #[serde(default)]
    pub timestamp: String,
    #[serde(rename = "type")]
    pub event_type: String,
    #[serde(default)]
    pub channel_id: Option<String>,
    #[serde(default)]
    pub room_name: Option<String>,
    #[serde(default)]
    pub identity: Option<String>,
    #[serde(default)]
    pub action: Option<String>,
    #[serde(default)]
    pub channel: Option<Channel>,
    #[serde(default)]
    pub participants: Option<Vec<PresenceParticipant>>,
}

/// Raw Server-Sent Event frame emitted by [`SseParser`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SseFrame {
    pub id: Option<String>,
    pub event: Option<String>,
    pub data: String,
}

/// Typed control-plane event decoded from a `GET /api/v1/events` SSE frame.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DecodedSseEvent {
    ChannelCreated {
        channel: Channel,
        capabilities: ChannelCapabilities,
        node_routing: ChannelNodeRouting,
    },
    ChannelUpdated {
        channel: Channel,
        capabilities: ChannelCapabilities,
        node_routing: ChannelNodeRouting,
    },
    ChannelDeleted {
        channel_id: String,
    },
    PresenceUpdated {
        channel_id: Option<String>,
        room_name: Option<String>,
        identity: Option<String>,
        action: Option<String>,
        participants: Vec<PresenceParticipant>,
    },
    MessageCreated {
        id: u64,
        channel_id: String,
        message: MessageDto,
    },
    MessageUpdated {
        id: u64,
        channel_id: String,
        message: MessageDto,
    },
    MessageDeleted {
        id: u64,
        channel_id: String,
        message: MessageDto,
    },
    DirectMessageCreated {
        event: DirectMessageCreatedEvent,
    },
    DirectMessageUpdated {
        event: DirectMessageUpdatedEvent,
    },
    DirectMessageDeleted {
        event: DirectMessageUpdatedEvent,
    },
    MessageReactionsUpdated {
        id: u64,
        reaction: MessageReactionsUpdatedPayload,
    },
    ReadCursorUpdated {
        event: ReadCursorUpdatedEvent,
    },
    TypingUpdated {
        event: TypingUpdatedEvent,
    },
    LiveStreamStarted {
        live_stream: LiveStream,
    },
    LiveStreamUpdated {
        live_stream: LiveStream,
    },
    LiveStreamEnded {
        live_stream: LiveStream,
    },
    Lag {
        reason: String,
        after_id: Option<u64>,
        dropped: Option<u64>,
    },
}

/// Incremental, chunk-boundary-safe Server-Sent Events parser.
///
/// Handles `\n`, `\r\n`, and lone `\r` line endings split across arbitrary byte
/// chunks, ignores comment/heartbeat lines starting with `:`, concatenates
/// repeated `data:` lines with `\n`, and ignores `id:` values containing NUL.
#[derive(Debug, Default)]
pub struct SseParser {
    line_buf: Vec<u8>,
    pending_cr: bool,
    cur_event: Option<String>,
    cur_data: String,
    has_data: bool,
    last_event_id: Option<String>,
}

impl SseParser {
    pub fn new() -> Self {
        Self::default()
    }

    /// Returns the most recent valid `id:` value observed on the stream.
    pub fn last_event_id(&self) -> Option<&str> {
        self.last_event_id.as_deref()
    }

    /// Feeds an arbitrary chunk of UTF-8 SSE bytes and returns all completed frames.
    pub fn push(&mut self, chunk: &[u8]) -> Result<Vec<SseFrame>, ApiError> {
        let mut frames = Vec::new();
        for &byte in chunk {
            if self.pending_cr {
                self.pending_cr = false;
                if byte == b'\n' {
                    continue;
                }
            }
            if byte == b'\r' {
                self.pending_cr = true;
                self.process_line(&mut frames)?;
            } else if byte == b'\n' {
                self.process_line(&mut frames)?;
            } else {
                if self.line_buf.len() >= MAX_SSE_LINE_BYTES {
                    return Err(ApiError::Transport(
                        "SSE line exceeded 1 MiB safety limit".to_string(),
                    ));
                }
                self.line_buf.push(byte);
            }
        }
        Ok(frames)
    }

    /// Flushes any trailing buffered frame on EOF if data lines were received.
    pub fn finish(&mut self) -> Result<Option<SseFrame>, ApiError> {
        if !self.line_buf.is_empty() {
            let mut tmp = Vec::new();
            self.process_line(&mut tmp)?;
            if let Some(frame) = tmp.into_iter().next() {
                return Ok(Some(frame));
            }
        }
        Ok(self.dispatch_frame())
    }

    fn process_line(&mut self, frames: &mut Vec<SseFrame>) -> Result<(), ApiError> {
        let line = String::from_utf8_lossy(&self.line_buf).into_owned();
        self.line_buf.clear();

        if line.is_empty() {
            if let Some(frame) = self.dispatch_frame() {
                frames.push(frame);
            }
            return Ok(());
        }
        // Comment / heartbeat line (`: connected`, `: keepalive`).
        if line.starts_with(':') {
            return Ok(());
        }

        let (field, raw_value) = match line.split_once(':') {
            Some((k, v)) => (k, v.strip_prefix(' ').unwrap_or(v)),
            None => (line.as_str(), ""),
        };

        match field {
            "event" => {
                self.cur_event = Some(raw_value.to_string());
            }
            "data" => {
                let extra = usize::from(self.has_data) + raw_value.len();
                if self.cur_data.len().saturating_add(extra) > MAX_SSE_DATA_BYTES {
                    return Err(ApiError::Transport(
                        "SSE event payload exceeded 2 MiB safety limit".to_string(),
                    ));
                }
                if self.has_data {
                    self.cur_data.push('\n');
                }
                self.cur_data.push_str(raw_value);
                self.has_data = true;
            }
            "id" if is_valid_numeric_event_id(raw_value) => {
                self.last_event_id = Some(raw_value.to_string());
            }
            _ => {
                // Unknown fields and `retry:` are safely ignored.
            }
        }
        Ok(())
    }

    fn dispatch_frame(&mut self) -> Option<SseFrame> {
        let event = self.cur_event.take();
        if !self.has_data {
            self.cur_data.clear();
            return None;
        }
        self.has_data = false;
        let data = std::mem::take(&mut self.cur_data);
        Some(SseFrame {
            id: self.last_event_id.clone(),
            event,
            data,
        })
    }
}

/// Decodes a raw [`SseFrame`] into a typed [`DecodedSseEvent`].
///
/// Malformed JSON payloads, unknown event types, and incomplete frames are
/// safely ignored by returning `None`.
pub fn decode_sse_frame(frame: &SseFrame) -> Option<DecodedSseEvent> {
    let payload: serde_json::Value = serde_json::from_str(&frame.data).ok()?;
    let frame_event = frame
        .event
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());

    if frame_event == Some(SSE_EVENT_LAG) {
        let reason = payload
            .get("reason")
            .and_then(|v| v.as_str())
            .unwrap_or("lag")
            .to_string();
        let after_id = payload.get("after_id").and_then(|v| v.as_u64());
        let dropped = payload.get("dropped").and_then(|v| v.as_u64());
        return Some(DecodedSseEvent::Lag {
            reason,
            after_id,
            dropped,
        });
    }

    let event_type =
        frame_event.or_else(|| payload.get("type").and_then(|v| v.as_str()).map(str::trim))?;

    match event_type {
        SSE_EVENT_CHANNEL_CREATED | SSE_EVENT_CHANNEL_UPDATED => {
            let channel_val = payload.get("channel")?;
            let channel: Channel = serde_json::from_value(channel_val.clone()).ok()?;
            let capabilities: ChannelCapabilities =
                serde_json::from_value(channel_val.clone()).unwrap_or_default();
            let node_routing: ChannelNodeRouting =
                serde_json::from_value::<ChannelNodeRouting>(channel_val.clone())
                    .unwrap_or_default()
                    .normalized();
            if event_type == SSE_EVENT_CHANNEL_CREATED {
                Some(DecodedSseEvent::ChannelCreated {
                    channel,
                    capabilities,
                    node_routing,
                })
            } else {
                Some(DecodedSseEvent::ChannelUpdated {
                    channel,
                    capabilities,
                    node_routing,
                })
            }
        }
        SSE_EVENT_CHANNEL_DELETED => {
            let channel_id = payload
                .get("channel_id")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .or_else(|| {
                    payload
                        .get("channel")
                        .and_then(|c| c.get("id"))
                        .and_then(|v| v.as_str())
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                })?
                .to_string();
            Some(DecodedSseEvent::ChannelDeleted { channel_id })
        }
        SSE_EVENT_PRESENCE_UPDATED => {
            let participants: Vec<PresenceParticipant> = match payload.get("participants") {
                Some(v) if !v.is_null() => serde_json::from_value(v.clone()).ok()?,
                _ => Vec::new(),
            };
            Some(DecodedSseEvent::PresenceUpdated {
                channel_id: payload
                    .get("channel_id")
                    .and_then(|v| v.as_str())
                    .map(str::to_string),
                room_name: payload
                    .get("room_name")
                    .and_then(|v| v.as_str())
                    .map(str::to_string),
                identity: payload
                    .get("identity")
                    .and_then(|v| v.as_str())
                    .map(str::to_string),
                action: payload
                    .get("action")
                    .and_then(|v| v.as_str())
                    .map(str::to_string),
                participants,
            })
        }
        SSE_EVENT_MESSAGE_CREATED
        | SSE_EVENT_MESSAGE_UPDATED
        | SSE_EVENT_MESSAGE_EDITED_ALIAS
        | SSE_EVENT_MESSAGE_DELETED => {
            let msg_val = payload.get("message")?;
            let message: MessageDto = serde_json::from_value(msg_val.clone()).ok()?;
            let channel_id = payload
                .get("channel_id")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .or_else(|| {
                    message
                        .channel_id
                        .as_deref()
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                })?
                .to_string();
            let id = payload
                .get("id")
                .and_then(|v| v.as_u64())
                .or_else(|| {
                    frame
                        .id
                        .as_deref()
                        .and_then(|s| s.trim().parse::<u64>().ok())
                })
                .unwrap_or(0);
            if event_type == SSE_EVENT_MESSAGE_CREATED {
                Some(DecodedSseEvent::MessageCreated {
                    id,
                    channel_id,
                    message,
                })
            } else if event_type == SSE_EVENT_MESSAGE_DELETED {
                Some(DecodedSseEvent::MessageDeleted {
                    id,
                    channel_id,
                    message,
                })
            } else {
                Some(DecodedSseEvent::MessageUpdated {
                    id,
                    channel_id,
                    message,
                })
            }
        }
        SSE_EVENT_DIRECT_MESSAGE_CREATED => {
            let mut event: DirectMessageCreatedEvent = serde_json::from_value(payload).ok()?;
            if event.message.scope != mumbo_core::MessageScope::Direct {
                return None;
            }
            if event.message.sender_identity.trim().is_empty()
                || event
                    .message
                    .recipient_identity
                    .as_deref()
                    .is_none_or(|r| r.trim().is_empty())
            {
                return None;
            }
            // Private ephemeral DM frames never carry @all and never advance Last-Event-ID.
            event.id = 0;
            event.message.mention_all = false;
            Some(DecodedSseEvent::DirectMessageCreated { event })
        }
        SSE_EVENT_DIRECT_MESSAGE_UPDATED
        | SSE_EVENT_DIRECT_MESSAGE_EDITED_ALIAS
        | SSE_EVENT_DIRECT_MESSAGE_DELETED => {
            let is_deleted = event_type == SSE_EVENT_DIRECT_MESSAGE_DELETED;
            let mut event: DirectMessageUpdatedEvent = serde_json::from_value(payload).ok()?;
            if event.message.scope != mumbo_core::MessageScope::Direct {
                return None;
            }
            if event.message.sender_identity.trim().is_empty()
                || event
                    .message
                    .recipient_identity
                    .as_deref()
                    .is_none_or(|r| r.trim().is_empty())
            {
                return None;
            }
            // Private ephemeral DM edit/delete frames never carry @all and never advance Last-Event-ID.
            event.id = 0;
            event.message.mention_all = false;
            if is_deleted {
                Some(DecodedSseEvent::DirectMessageDeleted { event })
            } else {
                Some(DecodedSseEvent::DirectMessageUpdated { event })
            }
        }
        SSE_EVENT_MESSAGE_REACTIONS_UPDATED => {
            let rx_val = payload.get("reaction")?;
            let reaction: MessageReactionsUpdatedPayload =
                serde_json::from_value(rx_val.clone()).ok()?;
            if reaction.message_id.trim().is_empty()
                || reaction.emoji.trim().is_empty()
                || reaction.actor.trim().is_empty()
            {
                return None;
            }
            let id = if reaction.scope == "direct" {
                0
            } else {
                payload
                    .get("id")
                    .and_then(|v| v.as_u64())
                    .or_else(|| {
                        frame
                            .id
                            .as_deref()
                            .and_then(|s| s.trim().parse::<u64>().ok())
                    })
                    .unwrap_or(0)
            };
            Some(DecodedSseEvent::MessageReactionsUpdated { id, reaction })
        }
        SSE_EVENT_READ_CURSOR_UPDATED => {
            let event: ReadCursorUpdatedEvent = serde_json::from_value(payload).ok()?;
            Some(DecodedSseEvent::ReadCursorUpdated { event })
        }
        SSE_EVENT_TYPING_UPDATED => {
            let mut event: TypingUpdatedEvent = serde_json::from_value(payload).ok()?;
            let scope = event.typing.scope.trim();
            if scope != "channel" && scope != "direct" {
                return None;
            }
            if event.typing.identity.trim().is_empty() {
                return None;
            }
            if scope == "channel" {
                let ch_id = event
                    .typing
                    .channel_id
                    .as_deref()
                    .or(event.channel_id.as_deref())
                    .map(str::trim)
                    .filter(|c| !c.is_empty())?
                    .to_string();
                event.typing.channel_id = Some(ch_id);
            } else if event
                .typing
                .peer_identity
                .as_deref()
                .is_none_or(|p| p.trim().is_empty())
            {
                return None;
            }
            // Ephemeral typing frames never carry a public replay cursor.
            event.id = 0;
            Some(DecodedSseEvent::TypingUpdated { event })
        }
        SSE_EVENT_LIVE_STREAM_STARTED
        | SSE_EVENT_LIVE_STREAM_UPDATED
        | SSE_EVENT_LIVE_STREAM_ENDED => {
            let stream_val = payload.get("live_stream")?;
            let live_stream: LiveStream = serde_json::from_value(stream_val.clone()).ok()?;
            match event_type {
                SSE_EVENT_LIVE_STREAM_STARTED => {
                    Some(DecodedSseEvent::LiveStreamStarted { live_stream })
                }
                SSE_EVENT_LIVE_STREAM_UPDATED => {
                    Some(DecodedSseEvent::LiveStreamUpdated { live_stream })
                }
                _ => Some(DecodedSseEvent::LiveStreamEnded { live_stream }),
            }
        }
        _ => None,
    }
}

/// Returns `false` for ephemeral private SSE events (such as `direct_message_created`
/// and `typing_updated`) so they never advance the public reconnect cursor `Last-Event-ID`.
pub fn should_advance_public_event_id(event: &DecodedSseEvent) -> bool {
    !matches!(
        event,
        DecodedSseEvent::DirectMessageCreated { .. }
            | DecodedSseEvent::DirectMessageUpdated { .. }
            | DecodedSseEvent::DirectMessageDeleted { .. }
            | DecodedSseEvent::TypingUpdated { .. }
            | DecodedSseEvent::MessageReactionsUpdated { id: 0, .. }
    )
}

/// Returns `true` when the server rejected `Last-Event-ID` with HTTP 400 so the
/// caller should clear the cursor and perform a clean full resync.
pub fn should_clear_last_event_id(err: &ApiError) -> bool {
    matches!(
        err,
        ApiError::Http { status: 400, code, .. } if code == "invalid_last_event_id"
    )
}

/// Raw streaming HTTP response for `GET /api/v1/events`.
pub struct SseStreamResponse {
    pub status: u16,
    pub reader: Box<dyn Read + Send>,
}

/// Pluggable streaming transport for Server-Sent Events (`GET /api/v1/events`).
pub trait SseTransport: Send + Sync {
    fn open_events_stream(
        &self,
        url: &str,
        last_event_id: Option<&str>,
    ) -> Result<SseStreamResponse, ApiError>;

    /// Opens `GET /api/v1/events` with an optional `Authorization: Bearer <token>`
    /// header (never appended to the URL query string).
    fn open_events_stream_with_auth(
        &self,
        url: &str,
        last_event_id: Option<&str>,
        _bearer_token: Option<&str>,
    ) -> Result<SseStreamResponse, ApiError> {
        self.open_events_stream(url, last_event_id)
    }
}

/// Zero-dependency HTTP/1.1 streaming SSE transport supporting `http://` URLs
/// and incremental `Transfer-Encoding: chunked` decoding.
#[derive(Debug, Clone)]
pub struct StdSseTransport {
    connect_timeout: Duration,
    read_timeout: Duration,
}

impl Default for StdSseTransport {
    fn default() -> Self {
        Self {
            connect_timeout: DEFAULT_TIMEOUT,
            read_timeout: DEFAULT_SSE_READ_TIMEOUT,
        }
    }
}

impl StdSseTransport {
    pub fn new(connect_timeout: Duration, read_timeout: Duration) -> Self {
        Self {
            connect_timeout,
            read_timeout,
        }
    }
}

impl SseTransport for StdSseTransport {
    fn open_events_stream(
        &self,
        url: &str,
        last_event_id: Option<&str>,
    ) -> Result<SseStreamResponse, ApiError> {
        self.open_events_stream_with_auth(url, last_event_id, None)
    }

    fn open_events_stream_with_auth(
        &self,
        url: &str,
        last_event_id: Option<&str>,
        bearer_token: Option<&str>,
    ) -> Result<SseStreamResponse, ApiError> {
        let parsed = ParsedUrl::parse(url)?;
        if let Some(id) = last_event_id {
            if has_ctl_or_whitespace(id) {
                return Err(ApiError::InvalidArgument(
                    "Last-Event-ID must not contain whitespace or control characters".to_string(),
                ));
            }
        }
        let auth_header = match bearer_token.map(str::trim).filter(|s| !s.is_empty()) {
            Some(tok) => Some(build_bearer_header(tok)?),
            None => None,
        };

        let addr_str = format!("{}:{}", parsed.connect_host(), parsed.port);
        let mut addrs = addr_str
            .to_socket_addrs()
            .map_err(|err| ApiError::Transport(format!("resolve {addr_str}: {err}")))?;
        let sock_addr = addrs
            .next()
            .ok_or_else(|| ApiError::Transport(format!("no addresses resolved for {addr_str}")))?;

        let mut stream = TcpStream::connect_timeout(&sock_addr, self.connect_timeout)
            .map_err(|err| ApiError::Transport(format!("connect {addr_str}: {err}")))?;
        let _ = stream.set_read_timeout(Some(self.read_timeout));
        let _ = stream.set_write_timeout(Some(self.connect_timeout));

        let mut raw = format!(
            "GET {} HTTP/1.1\r\nHost: {}\r\nAccept: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n",
            parsed.path_and_query,
            parsed.host_header()
        );
        if let Some(id) = last_event_id.map(str::trim).filter(|s| !s.is_empty()) {
            raw.push_str(&format!("Last-Event-ID: {id}\r\n"));
        }
        if let Some(ref auth) = auth_header {
            raw.push_str(&format!("Authorization: {auth}\r\n"));
        }
        raw.push_str("\r\n");

        stream
            .write_all(raw.as_bytes())
            .map_err(|err| ApiError::Transport(format!("write SSE request headers: {err}")))?;
        stream
            .flush()
            .map_err(|err| ApiError::Transport(format!("flush SSE request: {err}")))?;

        let (head_bytes, leftover) = read_http_header_bytes(&mut stream)?;
        let (status, is_chunked) = parse_sse_response_head(&head_bytes)?;

        let chained = Cursor::new(leftover).chain(stream);
        if !(200..300).contains(&status) {
            let mut err_body = Vec::new();
            let reader: Box<dyn Read> = if is_chunked {
                Box::new(ChunkedStreamReader::new(chained))
            } else {
                Box::new(chained)
            };
            let _ = reader.take(64 * 1024).read_to_end(&mut err_body);
            return Err(build_http_error_redacted(
                &HttpResponse {
                    status,
                    headers: Vec::new(),
                    body: err_body,
                },
                bearer_token.map(str::trim).filter(|s| !s.is_empty()),
            ));
        }

        let reader: Box<dyn Read + Send> = if is_chunked {
            Box::new(ChunkedStreamReader::new(chained))
        } else {
            Box::new(chained)
        };
        Ok(SseStreamResponse { status, reader })
    }
}

/// Pull-based reader yielding decoded [`DecodedSseEvent`]s from an SSE stream
/// while tracking the latest valid numeric `Last-Event-ID` cursor.
pub struct SseEventReader {
    reader: Box<dyn Read + Send>,
    parser: SseParser,
    buf: [u8; 4096],
    pending: VecDeque<DecodedSseEvent>,
    last_numeric_event_id: Option<String>,
    eof: bool,
}

impl SseEventReader {
    pub fn from_reader(reader: Box<dyn Read + Send>, initial_last_event_id: Option<&str>) -> Self {
        let initial = initial_last_event_id
            .map(str::trim)
            .filter(|s| is_valid_numeric_event_id(s))
            .map(str::to_string);
        Self {
            reader,
            parser: SseParser::new(),
            buf: [0u8; 4096],
            pending: VecDeque::new(),
            last_numeric_event_id: initial,
            eof: false,
        }
    }

    /// Returns the last valid numeric event ID seen on this stream, safe to
    /// send as `Last-Event-ID` on reconnect to `mumbo-server`.
    pub fn last_event_id(&self) -> Option<&str> {
        self.last_numeric_event_id.as_deref()
    }

    /// Reads and returns the next decoded event, skipping comments, heartbeats,
    /// unknown event types, and malformed JSON frames.
    ///
    /// Returns `Ok(None)` when the stream ends cleanly.
    pub fn next_event(&mut self) -> Result<Option<DecodedSseEvent>, ApiError> {
        loop {
            if let Some(ev) = self.pending.pop_front() {
                return Ok(Some(ev));
            }
            if self.eof {
                return Ok(None);
            }
            match self.reader.read(&mut self.buf) {
                Ok(0) => {
                    self.eof = true;
                    if let Some(frame) = self.parser.finish()? {
                        self.enqueue_frame(frame, true);
                    }
                }
                Ok(n) => {
                    let frames = self.parser.push(&self.buf[..n])?;
                    for frame in frames {
                        self.enqueue_frame(frame, false);
                    }
                }
                Err(err) if err.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(err) => {
                    return Err(ApiError::Transport(format!("read SSE stream: {err}")));
                }
            }
        }
    }

    fn enqueue_frame(&mut self, frame: SseFrame, is_eof_partial: bool) {
        let decoded = decode_sse_frame(&frame);
        let may_advance_id = decoded.as_ref().is_none_or(should_advance_public_event_id)
            && !matches!(
                frame.event.as_deref().map(str::trim),
                Some(
                    SSE_EVENT_DIRECT_MESSAGE_CREATED
                        | SSE_EVENT_DIRECT_MESSAGE_UPDATED
                        | SSE_EVENT_DIRECT_MESSAGE_EDITED_ALIAS
                        | SSE_EVENT_DIRECT_MESSAGE_DELETED
                        | SSE_EVENT_TYPING_UPDATED
                )
            );
        // Only advance the cursor for truncated EOF frames (missing terminating
        // blank line) when the payload actually decoded cleanly, so reconnect
        // replays any cut-off event. Ephemeral private DM events never advance it.
        if may_advance_id && (!is_eof_partial || decoded.is_some()) {
            if let Some(id) = frame
                .id
                .as_deref()
                .map(str::trim)
                .filter(|s| is_valid_numeric_event_id(s))
            {
                self.last_numeric_event_id = Some(id.to_string());
            }
        }
        if let Some(event) = decoded {
            self.pending.push_back(event);
        }
    }
}

fn is_valid_numeric_event_id(s: &str) -> bool {
    !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit()) && s.parse::<u64>().is_ok_and(|n| n > 0)
}

fn decode_base64url_no_pad(input: &str) -> Option<Vec<u8>> {
    let mut out = Vec::with_capacity(input.len() * 3 / 4);
    let mut buf: u32 = 0;
    let mut bits: u8 = 0;
    for b in input.bytes() {
        let val = match b {
            b'A'..=b'Z' => b - b'A',
            b'a'..=b'z' => b - b'a' + 26,
            b'0'..=b'9' => b - b'0' + 52,
            b'-' => 62,
            b'_' => 63,
            b'=' => continue,
            _ => return None,
        };
        buf = (buf << 6) | u32::from(val);
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out.push((buf >> bits) as u8);
        }
    }
    Some(out)
}

/// Best-effort extraction of the `sub` claim from a 3-segment JWT payload for
/// client-side self-target validation (never logs the token or claim).
fn extract_jwt_subject(token: &str) -> Option<String> {
    let mut parts = token.split('.');
    let _header = parts.next()?;
    let payload_b64 = parts.next()?;
    let _sig = parts.next()?;
    if parts.next().is_some() {
        return None;
    }
    let decoded = decode_base64url_no_pad(payload_b64)?;
    let value: serde_json::Value = serde_json::from_slice(&decoded).ok()?;
    value
        .get("sub")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
}

fn read_http_header_bytes<R: Read>(reader: &mut R) -> Result<(Vec<u8>, Vec<u8>), ApiError> {
    let mut raw = Vec::new();
    let mut tmp = [0u8; 1024];
    loop {
        let n = match reader.read(&mut tmp) {
            Ok(0) => {
                return Err(ApiError::Transport(
                    "unexpected EOF while reading SSE response headers".to_string(),
                ));
            }
            Ok(n) => n,
            Err(err) if err.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(err) => {
                return Err(ApiError::Transport(format!(
                    "read SSE response headers: {err}"
                )));
            }
        };
        raw.extend_from_slice(&tmp[..n]);
        if let Some(pos) = raw.windows(4).position(|w| w == b"\r\n\r\n") {
            let leftover = raw.split_off(pos + 4);
            raw.truncate(pos);
            return Ok((raw, leftover));
        }
        if raw.len() > MAX_SSE_HEADER_BYTES {
            return Err(ApiError::Transport(
                "SSE response headers exceeded 64 KiB safety limit".to_string(),
            ));
        }
    }
}

fn parse_sse_response_head(head_bytes: &[u8]) -> Result<(u16, bool), ApiError> {
    let head = std::str::from_utf8(head_bytes)
        .map_err(|_| ApiError::Transport("non-UTF-8 SSE response headers".to_string()))?;
    let mut lines = head.split("\r\n");
    let status_line = lines
        .next()
        .ok_or_else(|| ApiError::Transport("missing HTTP status line".to_string()))?;
    let mut parts = status_line.split_whitespace();
    let proto = parts
        .next()
        .ok_or_else(|| ApiError::Transport(format!("invalid HTTP status line: {status_line}")))?;
    if proto != "HTTP/1.0" && proto != "HTTP/1.1" {
        return Err(ApiError::Transport(format!(
            "unsupported HTTP protocol version in status line: {status_line}"
        )));
    }
    let status = parts
        .next()
        .and_then(|s| s.parse::<u16>().ok())
        .filter(|code| (100..=599).contains(code))
        .ok_or_else(|| ApiError::Transport(format!("invalid HTTP status line: {status_line}")))?;

    let mut is_chunked = false;
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            if k.trim().eq_ignore_ascii_case("transfer-encoding")
                && v.to_ascii_lowercase().contains("chunked")
            {
                is_chunked = true;
            }
        }
    }
    Ok((status, is_chunked))
}

/// Streaming HTTP/1.1 `Transfer-Encoding: chunked` decoder yielding chunk
/// payload bytes immediately without waiting for subsequent chunks.
struct ChunkedStreamReader<R> {
    inner: R,
    remaining: usize,
    need_crlf: bool,
    done: bool,
}

impl<R: Read> ChunkedStreamReader<R> {
    fn new(inner: R) -> Self {
        Self {
            inner,
            remaining: 0,
            need_crlf: false,
            done: false,
        }
    }

    fn read_byte(&mut self) -> std::io::Result<Option<u8>> {
        let mut b = [0u8; 1];
        loop {
            match self.inner.read(&mut b) {
                Ok(0) => return Ok(None),
                Ok(_) => return Ok(Some(b[0])),
                Err(err) if err.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(err) => return Err(err),
            }
        }
    }

    fn read_line_crlf(&mut self) -> std::io::Result<Option<String>> {
        let mut line = Vec::new();
        loop {
            let Some(b) = self.read_byte()? else {
                if line.is_empty() {
                    return Ok(None);
                }
                return Err(std::io::Error::new(
                    std::io::ErrorKind::UnexpectedEof,
                    "truncated chunk line",
                ));
            };
            if b == b'\n' {
                if line.last() == Some(&b'\r') {
                    line.pop();
                } else {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::InvalidData,
                        "chunk line missing CR before LF",
                    ));
                }
                let text = String::from_utf8(line).map_err(|_| {
                    std::io::Error::new(std::io::ErrorKind::InvalidData, "invalid UTF-8 chunk size")
                })?;
                return Ok(Some(text));
            }
            if line.len() >= 1024 {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::InvalidData,
                    "chunk size line too long",
                ));
            }
            line.push(b);
        }
    }
}

impl<R: Read> Read for ChunkedStreamReader<R> {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        if self.done || buf.is_empty() {
            return Ok(0);
        }
        loop {
            if self.need_crlf {
                let line = self.read_line_crlf()?;
                if line.as_deref() != Some("") {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::InvalidData,
                        "missing CRLF after chunk payload",
                    ));
                }
                self.need_crlf = false;
            }
            if self.remaining > 0 {
                let to_read = buf.len().min(self.remaining);
                let n = self.inner.read(&mut buf[..to_read])?;
                if n == 0 {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::UnexpectedEof,
                        "truncated chunk payload",
                    ));
                }
                self.remaining -= n;
                if self.remaining == 0 {
                    self.need_crlf = true;
                }
                return Ok(n);
            }
            let Some(size_line) = self.read_line_crlf()? else {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::UnexpectedEof,
                    "unexpected EOF before terminating zero chunk",
                ));
            };
            let hex = size_line.split(';').next().unwrap_or(&size_line).trim();
            if hex.is_empty() || !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::InvalidData,
                    "invalid chunk size",
                ));
            }
            let size = usize::from_str_radix(hex, 16).map_err(|_| {
                std::io::Error::new(std::io::ErrorKind::InvalidData, "chunk size overflow")
            })?;
            if size == 0 {
                // Consume terminating empty line (ignoring any trailers up to blank line).
                loop {
                    match self.read_line_crlf()? {
                        Some(trailer) if trailer.is_empty() => break,
                        Some(_) => continue,
                        None => break,
                    }
                }
                self.done = true;
                return Ok(0);
            }
            self.remaining = size;
        }
    }
}

/// Errors returned by [`MumboApiClient`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ApiError {
    InvalidBaseUrl(String),
    UnsupportedScheme(String),
    InvalidArgument(String),
    Transport(String),
    Json(String),
    Http {
        status: u16,
        code: String,
        message: String,
    },
}

impl fmt::Display for ApiError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidBaseUrl(msg) => write!(f, "invalid base URL: {msg}"),
            Self::UnsupportedScheme(scheme) => write!(
                f,
                "unsupported URL scheme '{scheme}': built-in transport supports http:// only; supply a TLS-capable HttpTransport for https://"
            ),
            Self::InvalidArgument(msg) => write!(f, "invalid argument: {msg}"),
            Self::Transport(msg) => write!(f, "HTTP transport error: {msg}"),
            Self::Json(msg) => write!(f, "JSON error: {msg}"),
            Self::Http {
                status,
                code,
                message,
            } => write!(f, "Mumbo API error ({status} {code}): {message}"),
        }
    }
}

impl std::error::Error for ApiError {}

/// Error returned by [`MumboApiClient::get_public_status_with_retry_info`],
/// carrying an optional parsed HTTP `Retry-After` delay (seconds) on `429`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ServerProbeError {
    pub error: ApiError,
    pub retry_after_secs: Option<u64>,
}

impl fmt::Display for ServerProbeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        self.error.fmt(f)
    }
}

impl std::error::Error for ServerProbeError {}

/// Parses a numeric `Retry-After` header value in seconds, clamped to `1..=3600`.
/// Returns `None` for empty, zero, or non-numeric values so callers apply a safe
/// default backoff instead of tight retries.
pub(crate) fn parse_retry_after_secs(header: &str) -> Option<u64> {
    let secs = header.trim().parse::<u64>().ok()?;
    if secs == 0 {
        return None;
    }
    Some(secs.min(3600))
}

/// Outgoing HTTP request descriptor passed to [`HttpTransport`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HttpRequest {
    pub method: String,
    pub url: String,
    pub headers: Vec<(String, String)>,
    pub body: Option<Vec<u8>>,
    /// Optional per-request response byte cap (clamped to [`MAX_ATTACHMENT_DOWNLOAD_BYTES`]).
    pub max_response_bytes: Option<usize>,
}

impl HttpRequest {
    /// Builds a JSON/control-plane request with default headers and the 4 MiB cap.
    pub fn new(method: impl Into<String>, url: impl Into<String>, body: Option<Vec<u8>>) -> Self {
        Self {
            method: method.into(),
            url: url.into(),
            headers: Vec::new(),
            body,
            max_response_bytes: None,
        }
    }
}

/// Raw HTTP response returned by [`HttpTransport`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HttpResponse {
    pub status: u16,
    pub headers: Vec<(String, String)>,
    pub body: Vec<u8>,
}

impl HttpResponse {
    /// Looks up the first response header matching `name` case-insensitively.
    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers
            .iter()
            .find(|(k, _)| k.eq_ignore_ascii_case(name))
            .map(|(_, v)| v.as_str())
    }
}

/// Pluggable HTTP transport for [`MumboApiClient`].
pub trait HttpTransport: Send + Sync {
    fn send(&self, request: &HttpRequest) -> Result<HttpResponse, ApiError>;
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct PoolKey {
    host: String,
    port: u16,
}

struct PooledConnection {
    reader: BufReader<TcpStream>,
    last_used: Instant,
}

#[derive(Default)]
struct KeepAlivePool {
    idle: HashMap<PoolKey, Vec<PooledConnection>>,
}

impl KeepAlivePool {
    fn prune_expired(&mut self) {
        self.idle.retain(|_, conns| {
            conns.retain(|conn| conn.last_used.elapsed() <= IDLE_CONN_TTL);
            !conns.is_empty()
        });
    }

    fn take(&mut self, key: &PoolKey) -> Option<BufReader<TcpStream>> {
        self.prune_expired();
        let conns = self.idle.get_mut(key)?;
        let conn = conns.pop()?;
        if conns.is_empty() {
            self.idle.remove(key);
        }
        Some(conn.reader)
    }

    fn put(&mut self, key: PoolKey, reader: BufReader<TcpStream>) {
        if !reader.buffer().is_empty() {
            return;
        }
        self.prune_expired();
        if !self.idle.contains_key(&key) && self.idle.len() >= MAX_IDLE_HOSTS {
            return;
        }
        let conns = self.idle.entry(key).or_default();
        if conns.len() < MAX_IDLE_CONNS_PER_HOST {
            conns.push(PooledConnection {
                reader,
                last_used: Instant::now(),
            });
        }
    }
}

/// Minimal zero-dependency HTTP/1.1 transport supporting `http://` URLs with
/// a bounded per-host keep-alive connection pool.
#[derive(Clone)]
pub struct StdHttpTransport {
    timeout: Duration,
    pool: Arc<Mutex<KeepAlivePool>>,
}

impl fmt::Debug for StdHttpTransport {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("StdHttpTransport")
            .field("timeout", &self.timeout)
            .finish()
    }
}

impl Default for StdHttpTransport {
    fn default() -> Self {
        Self::new(DEFAULT_TIMEOUT)
    }
}

impl StdHttpTransport {
    pub fn new(timeout: Duration) -> Self {
        Self {
            timeout,
            pool: Arc::new(Mutex::new(KeepAlivePool::default())),
        }
    }

    fn take_pooled(&self, key: &PoolKey) -> Option<BufReader<TcpStream>> {
        self.pool.lock().ok().and_then(|mut pool| pool.take(key))
    }

    fn put_pooled(&self, key: PoolKey, reader: BufReader<TcpStream>) {
        let _ = self.pool.lock().map(|mut pool| pool.put(key, reader));
    }

    fn connect_stream(&self, parsed: &ParsedUrl) -> Result<BufReader<TcpStream>, ApiError> {
        let addr_str = format!("{}:{}", parsed.connect_host(), parsed.port);
        let mut addrs = addr_str
            .to_socket_addrs()
            .map_err(|err| ApiError::Transport(format!("resolve {addr_str}: {err}")))?;
        let sock_addr = addrs
            .next()
            .ok_or_else(|| ApiError::Transport(format!("no addresses resolved for {addr_str}")))?;
        let stream = TcpStream::connect_timeout(&sock_addr, self.timeout)
            .map_err(|err| ApiError::Transport(format!("connect {addr_str}: {err}")))?;
        let _ = stream.set_read_timeout(Some(self.timeout));
        let _ = stream.set_write_timeout(Some(self.timeout));
        Ok(BufReader::new(stream))
    }

    fn send_once(
        &self,
        mut reader: BufReader<TcpStream>,
        method: &str,
        raw_headers: &str,
        body: Option<&[u8]>,
        max_bytes: usize,
        allow_stale_retry: bool,
    ) -> Result<(HttpResponse, bool, BufReader<TcpStream>), (ApiError, bool)> {
        let _ = reader.get_ref().set_read_timeout(Some(self.timeout));
        let _ = reader.get_ref().set_write_timeout(Some(self.timeout));

        if let Err(err) = reader.get_mut().write_all(raw_headers.as_bytes()) {
            let retry =
                allow_stale_retry && is_idempotent_for_retry(method) && is_stale_write_error(&err);
            return Err((
                ApiError::Transport(format!("write request headers: {err}")),
                retry,
            ));
        }
        if let Some(payload) = body {
            if let Err(err) = reader.get_mut().write_all(payload) {
                let retry = allow_stale_retry
                    && is_idempotent_for_retry(method)
                    && is_stale_write_error(&err);
                return Err((
                    ApiError::Transport(format!("write request body: {err}")),
                    retry,
                ));
            }
        }
        if let Err(err) = reader.get_mut().flush() {
            let retry =
                allow_stale_retry && is_idempotent_for_retry(method) && is_stale_write_error(&err);
            return Err((ApiError::Transport(format!("flush request: {err}")), retry));
        }

        match read_http_response_from_reader(&mut reader, method, max_bytes) {
            Ok((resp, keep_alive)) => Ok((resp, keep_alive, reader)),
            Err(ReadResponseError::StaleConnection(err)) => {
                let retry = allow_stale_retry && is_idempotent_for_retry(method);
                Err((err, retry))
            }
            Err(ReadResponseError::Fatal(err)) => Err((err, false)),
        }
    }
}

impl HttpTransport for StdHttpTransport {
    fn send(&self, request: &HttpRequest) -> Result<HttpResponse, ApiError> {
        if !is_valid_http_token(&request.method) {
            return Err(ApiError::InvalidArgument(format!(
                "invalid HTTP method '{}'",
                request.method
            )));
        }
        let parsed = ParsedUrl::parse(&request.url)?;

        let mut has_accept = false;
        let mut has_content_type = false;
        for (name, value) in &request.headers {
            if !is_valid_http_token(name) {
                return Err(ApiError::InvalidArgument(
                    "invalid HTTP header name".to_string(),
                ));
            }
            if has_ctl_char(value) {
                return Err(ApiError::InvalidArgument(format!(
                    "HTTP header '{name}' must not contain control characters"
                )));
            }
            if name.eq_ignore_ascii_case("host")
                || name.eq_ignore_ascii_case("content-length")
                || name.eq_ignore_ascii_case("connection")
            {
                return Err(ApiError::InvalidArgument(format!(
                    "header '{name}' is managed by the HTTP transport"
                )));
            }
            if name.eq_ignore_ascii_case("accept") {
                has_accept = true;
            }
            if name.eq_ignore_ascii_case("content-type") {
                has_content_type = true;
            }
        }

        let mut raw = format!(
            "{} {} HTTP/1.1\r\nHost: {}\r\nConnection: keep-alive\r\n",
            request.method,
            parsed.path_and_query,
            parsed.host_header()
        );
        if !has_accept {
            raw.push_str("Accept: application/json\r\n");
        }
        for (name, value) in &request.headers {
            raw.push_str(&format!("{name}: {value}\r\n"));
        }
        if let Some(body) = &request.body {
            if !has_content_type {
                raw.push_str("Content-Type: application/json\r\n");
            }
            raw.push_str(&format!("Content-Length: {}\r\n", body.len()));
        }
        raw.push_str("\r\n");

        let max_bytes = request
            .max_response_bytes
            .unwrap_or(MAX_RESPONSE_BYTES)
            .min(MAX_LIVE_VIDEO_DOWNLOAD_BYTES);
        let key = PoolKey {
            host: parsed.host.to_ascii_lowercase(),
            port: parsed.port,
        };

        if let Some(pooled) = self.take_pooled(&key) {
            match self.send_once(
                pooled,
                &request.method,
                &raw,
                request.body.as_deref(),
                max_bytes,
                true,
            ) {
                Ok((resp, keep_alive, reader)) => {
                    if keep_alive {
                        self.put_pooled(key, reader);
                    }
                    return Ok(resp);
                }
                Err((_, true)) => {
                    // Server closed the idle keep-alive socket; fall back cleanly once.
                }
                Err((err, false)) => return Err(err),
            }
        }

        let fresh = self.connect_stream(&parsed)?;
        match self.send_once(
            fresh,
            &request.method,
            &raw,
            request.body.as_deref(),
            max_bytes,
            false,
        ) {
            Ok((resp, keep_alive, reader)) => {
                if keep_alive {
                    self.put_pooled(key, reader);
                }
                Ok(resp)
            }
            Err((err, _)) => Err(err),
        }
    }
}

fn is_idempotent_for_retry(method: &str) -> bool {
    method.eq_ignore_ascii_case("GET")
        || method.eq_ignore_ascii_case("HEAD")
        || method.eq_ignore_ascii_case("OPTIONS")
}

fn is_stale_write_error(err: &std::io::Error) -> bool {
    matches!(
        err.kind(),
        std::io::ErrorKind::BrokenPipe
            | std::io::ErrorKind::ConnectionReset
            | std::io::ErrorKind::ConnectionAborted
            | std::io::ErrorKind::NotConnected
    )
}

fn is_stale_read_error(err: &std::io::Error) -> bool {
    matches!(
        err.kind(),
        std::io::ErrorKind::UnexpectedEof
            | std::io::ErrorKind::BrokenPipe
            | std::io::ErrorKind::ConnectionReset
            | std::io::ErrorKind::ConnectionAborted
    )
}

enum ReadResponseError {
    StaleConnection(ApiError),
    Fatal(ApiError),
}

fn has_header_token(header_value: &str, token: &str) -> bool {
    header_value
        .split(',')
        .any(|part| part.trim().eq_ignore_ascii_case(token))
}

fn read_crlf_line_limited(
    reader: &mut BufReader<TcpStream>,
    max_len: usize,
) -> Result<Option<Vec<u8>>, std::io::Error> {
    let mut line = Vec::new();
    loop {
        let available = match reader.fill_buf() {
            Ok(buf) => buf,
            Err(err) if err.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(err) => return Err(err),
        };
        if available.is_empty() {
            if line.is_empty() {
                return Ok(None);
            }
            return Err(std::io::Error::new(
                std::io::ErrorKind::UnexpectedEof,
                "unexpected EOF before CRLF line terminator",
            ));
        }
        if let Some(pos) = available.iter().position(|&b| b == b'\n') {
            let take = pos + 1;
            if line.len().saturating_add(take) > max_len {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::InvalidData,
                    "HTTP header or chunk line exceeded safety limit",
                ));
            }
            line.extend_from_slice(&available[..take]);
            reader.consume(take);
            if line.ends_with(b"\r\n") {
                line.truncate(line.len() - 2);
                return Ok(Some(line));
            }
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "HTTP line missing CR before LF",
            ));
        }
        let len = available.len();
        if line.len().saturating_add(len) > max_len {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "HTTP header or chunk line exceeded safety limit",
            ));
        }
        line.extend_from_slice(available);
        reader.consume(len);
    }
}

fn read_http_response_from_reader(
    reader: &mut BufReader<TcpStream>,
    method: &str,
    max_bytes: usize,
) -> Result<(HttpResponse, bool), ReadResponseError> {
    let mut header_bytes = 0usize;
    let status_line_bytes = match read_crlf_line_limited(reader, MAX_SSE_HEADER_BYTES) {
        Ok(Some(line)) => line,
        Ok(None) => {
            return Err(ReadResponseError::StaleConnection(ApiError::Transport(
                "unexpected EOF before HTTP status line".to_string(),
            )));
        }
        Err(err) => {
            let api_err = ApiError::Transport(format!("read HTTP status line: {err}"));
            return Err(if is_stale_read_error(&err) {
                ReadResponseError::StaleConnection(api_err)
            } else {
                ReadResponseError::Fatal(api_err)
            });
        }
    };
    header_bytes = header_bytes.saturating_add(status_line_bytes.len() + 2);
    let status_line = std::str::from_utf8(&status_line_bytes).map_err(|_| {
        ReadResponseError::Fatal(ApiError::Transport(
            "non-UTF-8 HTTP status line".to_string(),
        ))
    })?;

    let mut parts = status_line.split_whitespace();
    let proto = parts.next().ok_or_else(|| {
        ReadResponseError::Fatal(ApiError::Transport(format!(
            "invalid HTTP status line: {status_line}"
        )))
    })?;
    if proto != "HTTP/1.0" && proto != "HTTP/1.1" {
        return Err(ReadResponseError::Fatal(ApiError::Transport(format!(
            "unsupported HTTP protocol version in status line: {status_line}"
        ))));
    }
    let status = parts
        .next()
        .and_then(|s| s.parse::<u16>().ok())
        .filter(|code| (100..=599).contains(code))
        .ok_or_else(|| {
            ReadResponseError::Fatal(ApiError::Transport(format!(
                "invalid HTTP status line: {status_line}"
            )))
        })?;

    let mut is_chunked = false;
    let mut content_length: Option<usize> = None;
    let mut conn_close = false;
    let mut conn_keep_alive = false;
    let mut headers = Vec::new();
    loop {
        let remaining = MAX_SSE_HEADER_BYTES.saturating_sub(header_bytes).max(2);
        let line_bytes = match read_crlf_line_limited(reader, remaining) {
            Ok(Some(line)) => line,
            Ok(None) => {
                return Err(ReadResponseError::Fatal(ApiError::Transport(
                    "malformed HTTP response headers".to_string(),
                )));
            }
            Err(err) => {
                return Err(ReadResponseError::Fatal(ApiError::Transport(format!(
                    "read HTTP response headers: {err}"
                ))));
            }
        };
        header_bytes = header_bytes.saturating_add(line_bytes.len() + 2);
        if line_bytes.is_empty() {
            break;
        }
        if header_bytes > MAX_SSE_HEADER_BYTES {
            return Err(ReadResponseError::Fatal(ApiError::Transport(
                "HTTP response headers exceeded safety limit".to_string(),
            )));
        }
        let line = std::str::from_utf8(&line_bytes).map_err(|_| {
            ReadResponseError::Fatal(ApiError::Transport(
                "non-UTF-8 HTTP response headers".to_string(),
            ))
        })?;
        if let Some((k, v)) = line.split_once(':') {
            let key = k.trim();
            let val = v.trim();
            headers.push((key.to_string(), val.to_string()));
            if key.eq_ignore_ascii_case("transfer-encoding")
                && val.to_ascii_lowercase().contains("chunked")
            {
                is_chunked = true;
            } else if key.eq_ignore_ascii_case("connection") {
                conn_close |= has_header_token(val, "close");
                conn_keep_alive |= has_header_token(val, "keep-alive");
            } else if key.eq_ignore_ascii_case("content-length") {
                if val.is_empty() || !val.bytes().all(|b| b.is_ascii_digit()) {
                    return Err(ReadResponseError::Fatal(ApiError::Transport(format!(
                        "invalid Content-Length header: '{val}'"
                    ))));
                }
                let parsed = val.parse::<usize>().map_err(|_| {
                    ReadResponseError::Fatal(ApiError::Transport(format!(
                        "invalid Content-Length header: '{val}'"
                    )))
                })?;
                if let Some(prev) = content_length {
                    if prev != parsed {
                        return Err(ReadResponseError::Fatal(ApiError::Transport(
                            "conflicting Content-Length headers".to_string(),
                        )));
                    }
                }
                content_length = Some(parsed);
            }
        }
    }

    let ambiguous_framing = is_chunked && content_length.is_some();
    let mut keep_alive = if proto == "HTTP/1.1" {
        !conn_close
    } else {
        conn_keep_alive && !conn_close
    };
    if status < 200 || ambiguous_framing {
        keep_alive = false;
    }

    let body = if method.eq_ignore_ascii_case("HEAD") || matches!(status, 204 | 304) {
        Vec::new()
    } else if is_chunked {
        read_chunked_body_from_reader(reader, max_bytes).map_err(ReadResponseError::Fatal)?
    } else if let Some(expected_len) = content_length {
        if expected_len > max_bytes {
            return Err(ReadResponseError::Fatal(ApiError::Transport(format!(
                "Content-Length exceeded {max_bytes} byte safety limit"
            ))));
        }
        let mut body = Vec::new();
        reader
            .take(expected_len as u64)
            .read_to_end(&mut body)
            .map_err(|err| {
                ReadResponseError::Fatal(ApiError::Transport(format!("read response body: {err}")))
            })?;
        if body.len() < expected_len {
            return Err(ReadResponseError::Fatal(ApiError::Transport(format!(
                "truncated HTTP response body: expected {expected_len} bytes, got {}",
                body.len()
            ))));
        }
        body
    } else {
        keep_alive = false;
        let mut body = Vec::new();
        reader
            .take((max_bytes + 1) as u64)
            .read_to_end(&mut body)
            .map_err(|err| {
                ReadResponseError::Fatal(ApiError::Transport(format!("read response body: {err}")))
            })?;
        if body.len() > max_bytes {
            return Err(ReadResponseError::Fatal(ApiError::Transport(format!(
                "response body exceeded {max_bytes} byte safety limit"
            ))));
        }
        body
    };

    Ok((
        HttpResponse {
            status,
            headers,
            body,
        },
        keep_alive,
    ))
}

fn read_chunked_body_from_reader(
    reader: &mut BufReader<TcpStream>,
    max_bytes: usize,
) -> Result<Vec<u8>, ApiError> {
    let mut out = Vec::new();
    loop {
        let size_line_bytes = read_crlf_line_limited(reader, 4 * 1024)
            .map_err(|err| ApiError::Transport(format!("read chunk size line: {err}")))?
            .ok_or_else(|| {
                ApiError::Transport("unexpected EOF before terminating zero chunk".to_string())
            })?;
        let size_line = std::str::from_utf8(&size_line_bytes)
            .map_err(|_| ApiError::Transport("invalid UTF-8 chunk size".to_string()))?;
        let hex = size_line.split(';').next().unwrap_or(size_line).trim();
        if hex.is_empty() || !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(ApiError::Transport(format!("invalid chunk size '{hex}'")));
        }
        let size = usize::from_str_radix(hex, 16)
            .map_err(|_| ApiError::Transport(format!("invalid chunk size '{hex}'")))?;
        if size == 0 {
            let mut trailer_bytes = 0usize;
            loop {
                let remaining = MAX_SSE_HEADER_BYTES.saturating_sub(trailer_bytes).max(2);
                let line = read_crlf_line_limited(reader, remaining)
                    .map_err(|err| ApiError::Transport(format!("read chunk trailer: {err}")))?
                    .ok_or_else(|| {
                        ApiError::Transport(
                            "missing trailing CRLF after terminating zero chunk".to_string(),
                        )
                    })?;
                trailer_bytes = trailer_bytes.saturating_add(line.len() + 2);
                if line.is_empty() {
                    return Ok(out);
                }
                if trailer_bytes > MAX_SSE_HEADER_BYTES {
                    return Err(ApiError::Transport(
                        "chunk trailer headers exceeded safety limit".to_string(),
                    ));
                }
            }
        }
        if out.len().saturating_add(size) > max_bytes {
            return Err(ApiError::Transport(format!(
                "chunked response exceeded {max_bytes} byte safety limit"
            )));
        }
        let mut chunk = Vec::new();
        reader
            .take(size as u64)
            .read_to_end(&mut chunk)
            .map_err(|err| ApiError::Transport(format!("read chunk payload: {err}")))?;
        if chunk.len() != size {
            return Err(ApiError::Transport("truncated chunk payload".to_string()));
        }
        let mut crlf = [0u8; 2];
        reader
            .read_exact(&mut crlf)
            .map_err(|err| ApiError::Transport(format!("read chunk terminator: {err}")))?;
        if &crlf != b"\r\n" {
            return Err(ApiError::Transport(
                "missing trailing CRLF after chunk payload".to_string(),
            ));
        }
        out.extend_from_slice(&chunk);
    }
}

/// Typed client for `protocol/openapi.yaml` endpoints.
#[derive(Clone)]
pub struct MumboApiClient {
    base_url: String,
    transport: Arc<dyn HttpTransport>,
}

/// Bundled result returned by [`MumboApiClient::list_channels_with_metadata`].
pub struct ChannelsWithMetadata {
    pub channels: Vec<Channel>,
    pub capabilities: HashMap<String, ChannelCapabilities>,
    pub node_routing: HashMap<String, ChannelNodeRouting>,
    pub read_summaries: HashMap<String, ChannelReadSummary>,
    pub move_permissions: HashMap<String, bool>,
}

/// Privacy-safe parsed `Server-Timing` durations (numeric milliseconds only)
/// returned by `POST /api/v1/channels/{id}/token`. Never stores raw headers,
/// metric descriptions, tokens, passwords, or identities.
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct TokenServerTiming {
    pub acl_ms: Option<f64>,
    pub conflict_ms: Option<f64>,
    pub mint_ms: Option<f64>,
}

impl TokenServerTiming {
    /// Returns `true` when at least one server stage duration was parsed.
    pub fn has_any(&self) -> bool {
        self.acl_ms.is_some() || self.conflict_ms.is_some() || self.mint_ms.is_some()
    }
}

impl fmt::Display for TokenServerTiming {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let mut parts = Vec::with_capacity(3);
        if let Some(ms) = self.acl_ms {
            parts.push(format!("acl={ms:.1}ms"));
        }
        if let Some(ms) = self.conflict_ms {
            parts.push(format!("conflict={ms:.1}ms"));
        }
        if let Some(ms) = self.mint_ms {
            parts.push(format!("mint={ms:.1}ms"));
        }
        if parts.is_empty() {
            f.write_str("none")
        } else {
            f.write_str(&parts.join(" "))
        }
    }
}

/// Parses an HTTP `Server-Timing` response header into numeric-only stage
/// durations (`acl`, `conflict`, `mint`).
///
/// Unknown metrics, descriptions (`desc=...`), malformed entries, negative
/// values, `NaN`, and infinities are silently ignored so no untrusted header
/// text is ever retained.
pub fn parse_server_timing(header: &str) -> TokenServerTiming {
    let mut timing = TokenServerTiming::default();
    for entry in header.split(',') {
        let mut segments = entry.split(';');
        let Some(name) = segments.next().map(str::trim) else {
            continue;
        };
        let target = if name.eq_ignore_ascii_case("acl") {
            &mut timing.acl_ms
        } else if name.eq_ignore_ascii_case("conflict") {
            &mut timing.conflict_ms
        } else if name.eq_ignore_ascii_case("mint") {
            &mut timing.mint_ms
        } else {
            continue;
        };
        for param in segments {
            let Some((k, v)) = param.split_once('=') else {
                continue;
            };
            if !k.trim().eq_ignore_ascii_case("dur") {
                continue;
            }
            let raw = v.trim().trim_matches('"');
            if let Ok(ms) = raw.parse::<f64>() {
                if ms.is_finite() && ms >= 0.0 {
                    *target = Some(ms);
                }
            }
        }
    }
    timing
}

/// Validates a LiveKit endpoint URL for bounded DNS/TCP pre-warming without
/// ever exposing raw URLs, userinfo, or query strings in returned errors.
fn parse_prewarm_target(url: &str) -> Result<(String, u16, bool), ApiError> {
    let trimmed = url.trim();
    if trimmed.is_empty() {
        return Err(ApiError::InvalidBaseUrl(
            "prewarm URL must not be empty".to_string(),
        ));
    }
    if has_ctl_or_whitespace(trimmed) {
        return Err(ApiError::InvalidBaseUrl(
            "prewarm URL must not contain whitespace or control characters".to_string(),
        ));
    }
    if trimmed.contains('#') {
        return Err(ApiError::InvalidBaseUrl(
            "prewarm URL must not contain fragment".to_string(),
        ));
    }
    let (scheme, rest) = trimmed
        .split_once("://")
        .ok_or_else(|| ApiError::InvalidBaseUrl("prewarm URL is missing scheme".to_string()))?;
    let default_port = if scheme.eq_ignore_ascii_case("ws") || scheme.eq_ignore_ascii_case("http") {
        80
    } else if scheme.eq_ignore_ascii_case("wss") || scheme.eq_ignore_ascii_case("https") {
        443
    } else {
        return Err(ApiError::UnsupportedScheme(
            "unsupported prewarm scheme".to_string(),
        ));
    };
    let authority = match rest.find(['/', '?']) {
        Some(idx) => &rest[..idx],
        None => rest,
    };
    if authority.is_empty() {
        return Err(ApiError::InvalidBaseUrl(
            "prewarm URL authority must not be empty".to_string(),
        ));
    }
    if authority.contains('@') {
        return Err(ApiError::InvalidBaseUrl(
            "prewarm URL must not contain userinfo credentials".to_string(),
        ));
    }
    if authority.contains('\\') {
        return Err(ApiError::InvalidBaseUrl(
            "prewarm URL authority contains invalid separator".to_string(),
        ));
    }

    let (host, port, is_ipv6) = if let Some(after_open) = authority.strip_prefix('[') {
        let (addr, tail) = after_open
            .split_once(']')
            .ok_or_else(|| ApiError::InvalidBaseUrl("unclosed IPv6 host".to_string()))?;
        let port = if tail.is_empty() {
            default_port
        } else if let Some(port_str) = tail.strip_prefix(':') {
            port_str
                .parse::<u16>()
                .map_err(|_| ApiError::InvalidBaseUrl("invalid prewarm port".to_string()))?
        } else {
            return Err(ApiError::InvalidBaseUrl(
                "unexpected prewarm authority suffix".to_string(),
            ));
        };
        (addr.to_string(), port, true)
    } else if let Some((h, port_str)) = authority.rsplit_once(':') {
        let port = port_str
            .parse::<u16>()
            .map_err(|_| ApiError::InvalidBaseUrl("invalid prewarm port".to_string()))?;
        (h.to_string(), port, false)
    } else {
        (authority.to_string(), default_port, false)
    };

    if host.is_empty() || host.contains(['[', ']']) {
        return Err(ApiError::InvalidBaseUrl(
            "prewarm URL host is invalid".to_string(),
        ));
    }
    if port == 0 {
        return Err(ApiError::InvalidBaseUrl(
            "prewarm URL port must be non-zero".to_string(),
        ));
    }
    Ok((host, port, is_ipv6))
}

/// Performs a bounded, best-effort DNS resolution and TCP connect pre-warm
/// toward a LiveKit SFU endpoint (`ws://`, `wss://`, `http://`, or `https://`).
///
/// Rejects userinfo, fragments, invalid schemes, and sends zero bytes or auth
/// credentials (closes the socket immediately on connect).
pub fn prewarm_livekit_endpoint(url: &str) -> Result<Duration, ApiError> {
    prewarm_livekit_endpoint_with_timeout(url, PREWARM_TIMEOUT)
}

/// Same as [`prewarm_livekit_endpoint`] with an explicit bounded timeout.
pub fn prewarm_livekit_endpoint_with_timeout(
    url: &str,
    timeout: Duration,
) -> Result<Duration, ApiError> {
    let (host, port, is_ipv6) = parse_prewarm_target(url)?;
    let budget = if timeout.is_zero() {
        Duration::from_millis(1)
    } else {
        timeout.min(PREWARM_TIMEOUT)
    };
    let start = Instant::now();
    let deadline = start + budget;
    let addr_str = if is_ipv6 {
        format!("[{host}]:{port}")
    } else {
        format!("{host}:{port}")
    };
    let addrs = addr_str
        .to_socket_addrs()
        .map_err(|_| ApiError::Transport("livekit prewarm DNS resolution failed".to_string()))?;
    let mut attempted = false;
    for sock_addr in addrs {
        attempted = true;
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            return Err(ApiError::Transport("livekit prewarm timed out".to_string()));
        }
        if let Ok(stream) = TcpStream::connect_timeout(&sock_addr, remaining) {
            drop(stream);
            return Ok(start.elapsed());
        }
    }
    if !attempted {
        return Err(ApiError::Transport(
            "livekit prewarm resolved no addresses".to_string(),
        ));
    }
    Err(ApiError::Transport(
        "livekit prewarm TCP connect failed".to_string(),
    ))
}

/// Fires a non-blocking, best-effort background pre-warm for `url` only when
/// `url` passes strict validation. Failures are silently discarded and never
/// block or fail server connect.
pub fn spawn_livekit_prewarm(url: String) -> Option<std::thread::JoinHandle<()>> {
    if parse_prewarm_target(&url).is_err() {
        return None;
    }
    std::thread::Builder::new()
        .name("mumbo-sfu-prewarm".to_string())
        .spawn(move || {
            let _ = prewarm_livekit_endpoint(&url);
        })
        .ok()
}

impl MumboApiClient {
    /// Creates a client backed by [`StdHttpTransport`].
    pub fn new(base_url: &str) -> Result<Self, ApiError> {
        Self::with_transport(base_url, Arc::new(StdHttpTransport::default()))
    }

    /// Creates a client backed by a custom [`HttpTransport`].
    pub fn with_transport(
        base_url: &str,
        transport: Arc<dyn HttpTransport>,
    ) -> Result<Self, ApiError> {
        let normalized = normalize_base_url(base_url)?;
        Ok(Self {
            base_url: normalized,
            transport,
        })
    }

    /// Returns the normalized base URL (without trailing slash).
    pub fn base_url(&self) -> &str {
        &self.base_url
    }

    /// `GET /healthz`
    pub fn health(&self) -> Result<HealthResponse, ApiError> {
        self.get_json("/healthz")
    }

    /// Lightweight unauthenticated `GET /healthz` with `Cache-Control: no-cache`,
    /// `Accept: application/json`, and zero `Authorization`, cookie, or identity headers.
    pub fn health_no_cache(&self) -> Result<HealthResponse, ApiError> {
        let resp = self.get_response_with_headers(
            "/healthz",
            &[
                ("Cache-Control", "no-cache"),
                ("Accept", "application/json"),
            ],
        )?;
        decode_json_response(&resp)
    }

    /// Unauthenticated `GET /api/v1/status` with `Cache-Control: no-store`,
    /// falling back to `GET /healthz` only on HTTP `404` (preserving
    /// `active_users = None` and `max_users = None`).
    pub fn get_public_status(&self) -> Result<PublicStatusResponse, ApiError> {
        self.get_public_status_with_retry_info()
            .map_err(|probe_err| probe_err.error)
    }

    /// Same as [`Self::get_public_status`], also preserving a parsed numeric
    /// `Retry-After` delay (seconds) when the server returns HTTP `429`.
    pub fn get_public_status_with_retry_info(
        &self,
    ) -> Result<PublicStatusResponse, ServerProbeError> {
        let resp = self
            .get_response_with_headers(
                "/api/v1/status",
                &[
                    ("Cache-Control", "no-store"),
                    ("Accept", "application/json"),
                ],
            )
            .map_err(|error| ServerProbeError {
                error,
                retry_after_secs: None,
            })?;
        if resp.status == 404 {
            let health = self.health().map_err(|error| ServerProbeError {
                error,
                retry_after_secs: None,
            })?;
            return Ok(PublicStatusResponse {
                status: health.status,
                version: String::new(),
                channel_count: 0,
                active_users: None,
                max_users: None,
                allow_anonymous: false,
                server_loopback_enabled: None,
                server_time: String::new(),
            });
        }
        if resp.status == 429 {
            let retry_after_secs = resp.header("Retry-After").and_then(parse_retry_after_secs);
            return Err(ServerProbeError {
                error: build_http_error_redacted(&resp, None),
                retry_after_secs,
            });
        }
        decode_json_response(&resp).map_err(|error| ServerProbeError {
            error,
            retry_after_secs: None,
        })
    }

    /// `GET /api/v1/server`
    pub fn server_info(&self) -> Result<ServerInfo, ApiError> {
        self.server_info_with_capabilities().map(|(info, _)| info)
    }

    /// `GET /api/v1/server`, also parsing optional `server_loopback_enabled`,
    /// `capabilities.server_audio_mix`, and `capabilities.default_downlink_audio_mode`
    /// while tolerating missing/empty/null `livekit_url` on legacy servers.
    pub fn server_info_with_capabilities(
        &self,
    ) -> Result<(ServerInfo, ServerCapabilities), ApiError> {
        let mut raw: serde_json::Value = self.get_json("/api/v1/server")?;
        if let Some(obj) = raw.as_object_mut() {
            match obj.get("livekit_url") {
                None | Some(serde_json::Value::Null) => {
                    obj.insert(
                        "livekit_url".to_string(),
                        serde_json::Value::String(String::new()),
                    );
                }
                _ => {}
            }
        }
        let raw_caps_obj = raw.get("capabilities").and_then(|v| v.as_object());
        let server_audio_mix = raw_caps_obj
            .and_then(|c| c.get("server_audio_mix"))
            .and_then(|v| v.as_bool())
            .or_else(|| raw.get("server_audio_mix").and_then(|v| v.as_bool()));
        let default_downlink_audio_mode = raw_caps_obj
            .and_then(|c| c.get("default_downlink_audio_mode"))
            .and_then(|v| v.as_str())
            .or_else(|| {
                raw.get("default_downlink_audio_mode")
                    .and_then(|v| v.as_str())
            })
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        normalize_server_capabilities_json(&mut raw);
        let info: ServerInfo = serde_json::from_value(raw.clone())
            .map_err(|err| ApiError::Json(format!("decode server info: {err}")))?;
        let retention_policy = raw
            .get("retention_policy")
            .filter(|v| !v.is_null())
            .and_then(|v| serde_json::from_value::<RetentionPolicyInfo>(v.clone()).ok());
        let caps = ServerCapabilities {
            server_loopback_enabled: raw.get("server_loopback_enabled").and_then(|v| v.as_bool()),
            retention_policy,
            auth_mode: raw
                .get("auth_mode")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string),
            allow_local_accounts: raw.get("allow_local_accounts").and_then(|v| v.as_bool()),
            guest_direct_messages: raw.get("guest_direct_messages").and_then(|v| v.as_bool()),
            admin_api_available: raw.get("admin_api_available").and_then(|v| v.as_bool()),
            server_audio_mix,
            default_downlink_audio_mode,
        };
        Ok((info, caps))
    }

    /// `POST /api/v1/auth/session` (`Cache-Control: no-store`, redacts submitted secrets).
    pub fn create_auth_session(
        &self,
        request: &AuthSessionRequest,
    ) -> Result<AuthSessionResponse, ApiError> {
        let body = serde_json::to_vec(request)
            .map_err(|_| ApiError::Json("encode auth session request failed".to_string()))?;
        let resp = self.transport.send(&HttpRequest {
            method: "POST".to_string(),
            url: format!("{}/api/v1/auth/session", self.base_url),
            headers: vec![
                ("Cache-Control".to_string(), "no-store".to_string()),
                ("Content-Type".to_string(), "application/json".to_string()),
            ],
            body: Some(body),
            max_response_bytes: Some(MAX_RESPONSE_BYTES),
        })?;
        decode_json_response_with_secrets(
            &resp,
            &[
                request.password.as_deref(),
                request.passphrase.as_deref(),
                request.invite_code.as_deref(),
            ],
        )
    }

    /// `POST /api/v1/auth/refresh` (`Cache-Control: no-store`, redacts refresh token).
    pub fn refresh_auth_session(
        &self,
        request: &AuthRefreshRequest,
    ) -> Result<AuthSessionResponse, ApiError> {
        if request.refresh_token.trim().is_empty() {
            return Err(ApiError::InvalidArgument(
                "refresh token must not be empty".to_string(),
            ));
        }
        let body = serde_json::to_vec(request)
            .map_err(|_| ApiError::Json("encode auth refresh request failed".to_string()))?;
        let resp = self.transport.send(&HttpRequest {
            method: "POST".to_string(),
            url: format!("{}/api/v1/auth/refresh", self.base_url),
            headers: vec![
                ("Cache-Control".to_string(), "no-store".to_string()),
                ("Content-Type".to_string(), "application/json".to_string()),
            ],
            body: Some(body),
            max_response_bytes: Some(MAX_RESPONSE_BYTES),
        })?;
        decode_json_response_with_secret(&resp, Some(request.refresh_token.as_str()))
    }

    /// `POST /api/v1/auth/logout` (`Cache-Control: no-store`, header-only Bearer auth).
    pub fn logout_auth_session(
        &self,
        access_token: Option<&str>,
        request: &AuthLogoutRequest,
    ) -> Result<(), ApiError> {
        let mut headers = vec![
            ("Cache-Control".to_string(), "no-store".to_string()),
            ("Content-Type".to_string(), "application/json".to_string()),
        ];
        if let Some(tok) = access_token.map(str::trim).filter(|s| !s.is_empty()) {
            headers.push(("Authorization".to_string(), build_bearer_header(tok)?));
        }
        let body = serde_json::to_vec(request)
            .map_err(|_| ApiError::Json("encode auth logout request failed".to_string()))?;
        let resp = self.transport.send(&HttpRequest {
            method: "POST".to_string(),
            url: format!("{}/api/v1/auth/logout", self.base_url),
            headers,
            body: Some(body),
            max_response_bytes: Some(MAX_RESPONSE_BYTES),
        })?;
        ensure_success_with_secrets(&resp, &[access_token, request.refresh_token.as_deref()])
    }

    /// `GET /api/v1/auth/me` (`Cache-Control: no-store`, header-only Bearer auth).
    pub fn auth_me(&self, access_token: &str) -> Result<AuthMeResponse, ApiError> {
        let auth_header = build_bearer_header(access_token)?;
        let resp = self.transport.send(&HttpRequest {
            method: "GET".to_string(),
            url: format!("{}/api/v1/auth/me", self.base_url),
            headers: vec![
                ("Authorization".to_string(), auth_header),
                ("Cache-Control".to_string(), "no-store".to_string()),
            ],
            body: None,
            max_response_bytes: Some(MAX_RESPONSE_BYTES),
        })?;
        decode_json_response_with_secret(&resp, Some(access_token.trim()))
    }

    /// `POST /api/v1/loopback/session`
    pub fn create_loopback_session(
        &self,
        request: &CreateLoopbackSessionRequest,
    ) -> Result<LoopbackSessionResponse, ApiError> {
        if request.identity.trim().is_empty() {
            return Err(ApiError::InvalidArgument(
                "identity must not be empty".to_string(),
            ));
        }
        self.post_json("/api/v1/loopback/session", request)
    }

    /// `DELETE /api/v1/loopback/session/{session_id}` (idempotent).
    pub fn delete_loopback_session(&self, session_id: &str) -> Result<(), ApiError> {
        let trimmed = session_id.trim();
        if trimmed.is_empty() {
            return Err(ApiError::InvalidArgument(
                "loopback session_id must not be empty".to_string(),
            ));
        }
        let encoded = percent_encode_path_segment(trimmed);
        let resp = self.transport.send(&HttpRequest::new(
            "DELETE",
            format!("{}/api/v1/loopback/session/{encoded}", self.base_url),
            None,
        ))?;
        if resp.status == 404 {
            return Ok(());
        }
        ensure_success(&resp)
    }

    /// `GET /api/v1/channels`
    pub fn list_channels(&self) -> Result<Vec<Channel>, ApiError> {
        let resp: ChannelsResponse = self.get_json("/api/v1/channels")?;
        Ok(resp.channels)
    }

    /// `GET /api/v1/channels`, also parsing optional E2EE/media-ACL capabilities
    /// and read-receipt summaries (`unread_count`, `last_read_message_id`) when
    /// an optional Bearer join JWT is provided. Never sends `?identity=` or
    /// `X-Mumbo-Identity`.
    pub fn list_channels_with_metadata(
        &self,
        bearer_token: Option<&str>,
    ) -> Result<ChannelsWithMetadata, ApiError> {
        let mut headers = Vec::new();
        let secret = bearer_token.map(str::trim).filter(|s| !s.is_empty());
        if let Some(tok) = secret {
            headers.push(("Authorization".to_string(), build_bearer_header(tok)?));
        }
        let resp = self.transport.send(&HttpRequest {
            method: "GET".to_string(),
            url: format!("{}/api/v1/channels", self.base_url),
            headers,
            body: None,
            max_response_bytes: Some(MAX_RESPONSE_BYTES),
        })?;
        let raw: serde_json::Value = decode_json_response_with_secret(&resp, secret)?;
        let items = raw
            .get("channels")
            .and_then(|v| v.as_array())
            .ok_or_else(|| {
                ApiError::Json("decode response: missing 'channels' array".to_string())
            })?;

        let mut channels = Vec::with_capacity(items.len());
        let mut capabilities = HashMap::with_capacity(items.len());
        let mut node_routing = HashMap::with_capacity(items.len());
        let mut read_summaries = HashMap::with_capacity(items.len());
        let mut move_permissions = HashMap::with_capacity(items.len());
        for item in items {
            let channel: Channel = serde_json::from_value(item.clone())
                .map_err(|err| ApiError::Json(format!("decode channel: {err}")))?;
            let caps: ChannelCapabilities =
                serde_json::from_value(item.clone()).unwrap_or_default();
            let routing: ChannelNodeRouting =
                serde_json::from_value::<ChannelNodeRouting>(item.clone())
                    .unwrap_or_default()
                    .normalized();
            let summary: ChannelReadSummary =
                serde_json::from_value(item.clone()).unwrap_or_default();
            let can_move = item
                .get("my_permissions")
                .and_then(|v| serde_json::from_value::<EffectivePermissions>(v.clone()).ok())
                .is_some_and(|p| p.can_move());
            move_permissions.insert(channel.id.clone(), can_move);
            capabilities.insert(channel.id.clone(), caps);
            node_routing.insert(channel.id.clone(), routing);
            if summary.unread_count.is_some() || summary.last_read_message_id.is_some() {
                read_summaries.insert(channel.id.clone(), summary);
            }
            channels.push(channel);
        }
        Ok(ChannelsWithMetadata {
            channels,
            capabilities,
            node_routing,
            read_summaries,
            move_permissions,
        })
    }

    /// `GET /api/v1/channels`, also parsing optional E2EE and media-ACL fields
    /// into a per-channel capability map for backward-compatible badge display.
    pub fn list_channels_with_capabilities(
        &self,
    ) -> Result<(Vec<Channel>, HashMap<String, ChannelCapabilities>), ApiError> {
        let meta = self.list_channels_with_metadata(None)?;
        Ok((meta.channels, meta.capabilities))
    }

    /// `POST /api/v1/channels`
    pub fn create_channel(&self, request: &CreateChannelRequest) -> Result<Channel, ApiError> {
        if request.name.trim().is_empty() {
            return Err(ApiError::InvalidArgument(
                "channel name must not be empty".to_string(),
            ));
        }
        self.post_json("/api/v1/channels", request)
    }

    /// `POST /api/v1/channels` with optional `voice_node_id` / `stream_node_id`
    /// bindings (omitted when `None` or empty).
    pub fn create_channel_with_nodes(
        &self,
        request: &CreateChannelWithNodesRequest,
    ) -> Result<(Channel, ChannelNodeRouting), ApiError> {
        if request.base.name.trim().is_empty() {
            return Err(ApiError::InvalidArgument(
                "channel name must not be empty".to_string(),
            ));
        }
        let normalized = request.clone().normalized();
        let body = serde_json::to_vec(&normalized)
            .map_err(|err| ApiError::Json(format!("encode request: {err}")))?;
        let resp = self.transport.send(&HttpRequest::new(
            "POST",
            format!("{}/api/v1/channels", self.base_url),
            Some(body),
        ))?;
        let raw: serde_json::Value = decode_json_response(&resp)?;
        let channel: Channel = serde_json::from_value(raw.clone())
            .map_err(|err| ApiError::Json(format!("decode channel: {err}")))?;
        let routing: ChannelNodeRouting = serde_json::from_value::<ChannelNodeRouting>(raw)
            .unwrap_or_default()
            .normalized();
        Ok((channel, routing))
    }

    /// `PATCH /api/v1/channels/{id}` (session Bearer auth, `updateChannel`).
    pub fn update_channel(
        &self,
        channel_id: &str,
        bearer_token: &str,
        request: &UpdateChannelRequest,
    ) -> Result<(Channel, ChannelNodeRouting), ApiError> {
        self.patch_channel_at("/api/v1/channels", channel_id, bearer_token, request)
    }

    /// `PATCH /api/v1/admin/channels/{id}` (admin/moderator Bearer auth, `adminUpdateChannel`).
    pub fn admin_update_channel(
        &self,
        channel_id: &str,
        admin_bearer_token: &str,
        request: &UpdateChannelRequest,
    ) -> Result<(Channel, ChannelNodeRouting), ApiError> {
        self.patch_channel_at(
            "/api/v1/admin/channels",
            channel_id,
            admin_bearer_token,
            request,
        )
    }

    fn patch_channel_at(
        &self,
        prefix: &str,
        channel_id: &str,
        bearer_token: &str,
        request: &UpdateChannelRequest,
    ) -> Result<(Channel, ChannelNodeRouting), ApiError> {
        let trimmed = channel_id.trim();
        if trimmed.is_empty() {
            return Err(ApiError::InvalidArgument(
                "channel id must not be empty".to_string(),
            ));
        }
        let auth_header = build_bearer_header(bearer_token)?;
        let encoded = percent_encode_path_segment(trimmed);
        let body = serde_json::to_vec(request)
            .map_err(|err| ApiError::Json(format!("encode update channel request: {err}")))?;
        let resp = self.transport.send(&HttpRequest {
            method: "PATCH".to_string(),
            url: format!("{}{prefix}/{encoded}", self.base_url),
            headers: vec![
                ("Authorization".to_string(), auth_header),
                ("Content-Type".to_string(), "application/json".to_string()),
            ],
            body: Some(body),
            max_response_bytes: Some(MAX_RESPONSE_BYTES),
        })?;
        let raw: serde_json::Value = decode_json_response_with_secret(&resp, Some(bearer_token))?;
        let channel: Channel = serde_json::from_value(raw.clone()).map_err(|err| {
            ApiError::Json(redact_error_message(
                &format!("decode channel: {err}"),
                Some(bearer_token),
            ))
        })?;
        let routing: ChannelNodeRouting = serde_json::from_value::<ChannelNodeRouting>(raw)
            .unwrap_or_default()
            .normalized();
        Ok((channel, routing))
    }

    /// `GET /api/v1/admin/nodes` (viewer+ admin Bearer auth, `adminListMediaNodes`).
    pub fn admin_list_media_nodes(
        &self,
        admin_bearer_token: &str,
    ) -> Result<Vec<MediaNode>, ApiError> {
        let auth_header = build_bearer_header(admin_bearer_token)?;
        let resp = self.transport.send(&HttpRequest {
            method: "GET".to_string(),
            url: format!("{}/api/v1/admin/nodes", self.base_url),
            headers: vec![("Authorization".to_string(), auth_header)],
            body: None,
            max_response_bytes: Some(MAX_RESPONSE_BYTES),
        })?;
        let list: MediaNodeListResponse =
            decode_json_response_with_secret(&resp, Some(admin_bearer_token))?;
        Ok(list.items)
    }

    /// `DELETE /api/v1/channels/{id}`
    pub fn delete_channel(&self, channel_id: &str) -> Result<(), ApiError> {
        let trimmed = channel_id.trim();
        if trimmed.is_empty() {
            return Err(ApiError::InvalidArgument(
                "channel id must not be empty".to_string(),
            ));
        }
        let encoded = percent_encode_path_segment(trimmed);
        let resp = self.transport.send(&HttpRequest::new(
            "DELETE",
            format!("{}/api/v1/channels/{encoded}", self.base_url),
            None,
        ))?;
        ensure_success(&resp)
    }

    /// `POST /api/v1/channels/{id}/token`
    pub fn request_join_token(
        &self,
        channel_id: &str,
        request: &JoinTokenRequest,
        auth_bearer_token: Option<&str>,
    ) -> Result<JoinTokenResponse, ApiError> {
        self.request_join_token_with_timing(channel_id, request, auth_bearer_token)
            .map(|(tok, _)| tok)
    }

    /// `POST /api/v1/channels/{id}/token`, also parsing optional numeric-only
    /// `Server-Timing` durations (`acl`, `conflict`, `mint`) without storing
    /// raw headers, tokens, or identities.
    pub fn request_join_token_with_timing(
        &self,
        channel_id: &str,
        request: &JoinTokenRequest,
        auth_bearer_token: Option<&str>,
    ) -> Result<(JoinTokenResponse, TokenServerTiming), ApiError> {
        self.request_join_token_with_timing_and_routing(channel_id, request, auth_bearer_token)
            .map(|(tok, _, timing)| (tok, timing))
    }

    /// `POST /api/v1/channels/{id}/token`, parsing optional split-node routing
    /// metadata (with legacy single-node fallback) and numeric `Server-Timing`.
    pub fn request_join_token_with_timing_and_routing(
        &self,
        channel_id: &str,
        request: &JoinTokenRequest,
        auth_bearer_token: Option<&str>,
    ) -> Result<(JoinTokenResponse, JoinTokenNodeRouting, TokenServerTiming), ApiError> {
        let trimmed = channel_id.trim();
        if trimmed.is_empty() {
            return Err(ApiError::InvalidArgument(
                "channel id must not be empty".to_string(),
            ));
        }
        let bearer = auth_bearer_token.map(str::trim).filter(|s| !s.is_empty());
        if bearer.is_none() && request.identity.trim().is_empty() {
            return Err(ApiError::InvalidArgument(
                "identity must not be empty".to_string(),
            ));
        }
        let mut headers = vec![
            ("Content-Type".to_string(), "application/json".to_string()),
            ("Cache-Control".to_string(), "no-store".to_string()),
        ];
        if let Some(tok) = bearer {
            headers.push(("Authorization".to_string(), build_bearer_header(tok)?));
        }
        let encoded = percent_encode_path_segment(trimmed);
        // Always send an explicit `preferred_audio_mix_mode` ("mixed" or "direct")
        // so the server never retains a previously stored "direct" preference when
        // the client expects "mixed" (ADR-0009 §3).
        let mut normalized_req = request.clone();
        if normalized_req.preferred_audio_mix_mode.is_none() {
            normalized_req.preferred_audio_mix_mode = Some(DownlinkAudioMode::Mixed);
        }
        let body = serde_json::to_vec(&normalized_req)
            .map_err(|_| ApiError::Json("encode join token request failed".to_string()))?;
        let resp = self.transport.send(&HttpRequest {
            method: "POST".to_string(),
            url: format!("{}/api/v1/channels/{encoded}/token", self.base_url),
            headers,
            body: Some(body),
            max_response_bytes: Some(MAX_RESPONSE_BYTES),
        })?;
        let timing = resp
            .header("server-timing")
            .map(parse_server_timing)
            .unwrap_or_default();
        let secrets = [
            bearer,
            request.password.as_deref(),
            request.passphrase.as_deref(),
        ];
        let mut raw: serde_json::Value = decode_json_response_with_secrets(&resp, &secrets)?;
        normalize_join_token_audio_mix_json(&mut raw);
        let token: JoinTokenResponse = serde_json::from_value(raw.clone()).map_err(|err| {
            ApiError::Json(redact_error_messages(
                &format!("decode response: {err}"),
                &secrets,
            ))
        })?;
        let routing: JoinTokenNodeRouting = serde_json::from_value::<JoinTokenNodeRouting>(raw)
            .unwrap_or_default()
            .normalized();
        Ok((token, routing, timing))
    }

    /// `POST /api/v1/channels/{id}/token/refresh`
    ///
    /// Always sends an explicit `preferred_audio_mix_mode` (`"mixed"` or
    /// `"direct"`), decodes additive `audio_mix` metadata tolerantly, and
    /// redacts auth bearer, `previous_token`, and channel password from errors.
    pub fn refresh_join_token(
        &self,
        channel_id: &str,
        request: &RefreshJoinTokenRequest,
        auth_bearer_token: Option<&str>,
    ) -> Result<(JoinTokenResponse, JoinTokenNodeRouting, TokenServerTiming), ApiError> {
        let trimmed = channel_id.trim();
        if trimmed.is_empty() {
            return Err(ApiError::InvalidArgument(
                "channel id must not be empty".to_string(),
            ));
        }
        if request.identity.trim().is_empty() {
            return Err(ApiError::InvalidArgument(
                "identity must not be empty".to_string(),
            ));
        }
        let bearer = auth_bearer_token.map(str::trim).filter(|s| !s.is_empty());
        let mut headers = vec![
            ("Content-Type".to_string(), "application/json".to_string()),
            ("Cache-Control".to_string(), "no-store".to_string()),
        ];
        if let Some(tok) = bearer {
            headers.push(("Authorization".to_string(), build_bearer_header(tok)?));
        }
        let encoded = percent_encode_path_segment(trimmed);
        let body = serde_json::to_vec(request)
            .map_err(|_| ApiError::Json("encode refresh token request failed".to_string()))?;
        let resp = self.transport.send(&HttpRequest {
            method: "POST".to_string(),
            url: format!("{}/api/v1/channels/{encoded}/token/refresh", self.base_url),
            headers,
            body: Some(body),
            max_response_bytes: Some(MAX_RESPONSE_BYTES),
        })?;
        let timing = resp
            .header("server-timing")
            .map(parse_server_timing)
            .unwrap_or_default();
        let secrets = [
            bearer,
            request.previous_token.as_deref(),
            request.password.as_deref(),
        ];
        let mut raw: serde_json::Value = decode_json_response_with_secrets(&resp, &secrets)?;
        normalize_join_token_audio_mix_json(&mut raw);
        let token: JoinTokenResponse = serde_json::from_value(raw.clone()).map_err(|err| {
            ApiError::Json(redact_error_messages(
                &format!("decode response: {err}"),
                &secrets,
            ))
        })?;
        let routing: JoinTokenNodeRouting = serde_json::from_value::<JoinTokenNodeRouting>(raw)
            .unwrap_or_default()
            .normalized();
        Ok((token, routing, timing))
    }

    /// `GET /api/v1/channels/{id}/audio-mix/preferences` (authenticated with active join JWT).
    pub fn get_audio_mix_preferences(
        &self,
        channel_id: &str,
        join_bearer_token: &str,
    ) -> Result<AudioMixPreferences, ApiError> {
        let trimmed = channel_id.trim();
        if trimmed.is_empty() {
            return Err(ApiError::InvalidArgument(
                "channel id must not be empty".to_string(),
            ));
        }
        let auth_header = build_bearer_header(join_bearer_token)?;
        let encoded = percent_encode_path_segment(trimmed);
        let resp = self.transport.send(&HttpRequest {
            method: "GET".to_string(),
            url: format!(
                "{}/api/v1/channels/{encoded}/audio-mix/preferences",
                self.base_url
            ),
            headers: vec![
                ("Authorization".to_string(), auth_header),
                ("Cache-Control".to_string(), "no-store".to_string()),
            ],
            body: None,
            max_response_bytes: Some(MAX_RESPONSE_BYTES),
        })?;
        decode_audio_mix_preferences_response(&resp, join_bearer_token)
    }

    /// `PUT /api/v1/channels/{id}/audio-mix/preferences` (authenticated with active join JWT).
    pub fn put_audio_mix_preferences(
        &self,
        channel_id: &str,
        join_bearer_token: &str,
        update: &AudioMixPreferencesUpdate,
    ) -> Result<AudioMixPreferences, ApiError> {
        let trimmed = channel_id.trim();
        if trimmed.is_empty() {
            return Err(ApiError::InvalidArgument(
                "channel id must not be empty".to_string(),
            ));
        }
        update
            .validate()
            .map_err(|err| ApiError::InvalidArgument(err.to_string()))?;
        let auth_header = build_bearer_header(join_bearer_token)?;
        let encoded = percent_encode_path_segment(trimmed);
        let body = serde_json::to_vec(update).map_err(|_| {
            ApiError::Json("encode audio-mix preferences update failed".to_string())
        })?;
        let resp = self.transport.send(&HttpRequest {
            method: "PUT".to_string(),
            url: format!(
                "{}/api/v1/channels/{encoded}/audio-mix/preferences",
                self.base_url
            ),
            headers: vec![
                ("Authorization".to_string(), auth_header),
                ("Content-Type".to_string(), "application/json".to_string()),
                ("Cache-Control".to_string(), "no-store".to_string()),
            ],
            body: Some(body),
            max_response_bytes: Some(MAX_RESPONSE_BYTES),
        })?;
        decode_audio_mix_preferences_response(&resp, join_bearer_token)
    }

    /// `DELETE /api/v1/channels/{id}/audio-mix/preferences` (authenticated with active join JWT).
    pub fn delete_audio_mix_preferences(
        &self,
        channel_id: &str,
        join_bearer_token: &str,
    ) -> Result<AudioMixPreferences, ApiError> {
        let trimmed = channel_id.trim();
        if trimmed.is_empty() {
            return Err(ApiError::InvalidArgument(
                "channel id must not be empty".to_string(),
            ));
        }
        let auth_header = build_bearer_header(join_bearer_token)?;
        let encoded = percent_encode_path_segment(trimmed);
        let resp = self.transport.send(&HttpRequest {
            method: "DELETE".to_string(),
            url: format!(
                "{}/api/v1/channels/{encoded}/audio-mix/preferences",
                self.base_url
            ),
            headers: vec![
                ("Authorization".to_string(), auth_header),
                ("Cache-Control".to_string(), "no-store".to_string()),
            ],
            body: None,
            max_response_bytes: Some(MAX_RESPONSE_BYTES),
        })?;
        decode_audio_mix_preferences_response(&resp, join_bearer_token)
    }

    /// `POST /api/v1/channels/{id}/live/token` (requires active voice join JWT).
    /// Mints a scoped LiveKit token for a split channel's secondary Live-Stream room.
    pub fn request_live_stream_token(
        &self,
        channel_id: &str,
        bearer_token: &str,
        role: LiveStreamTokenRole,
    ) -> Result<LiveStreamTokenResponse, ApiError> {
        let trimmed = channel_id.trim();
        if trimmed.is_empty() {
            return Err(ApiError::InvalidArgument(
                "channel id must not be empty".to_string(),
            ));
        }
        let auth_header = build_bearer_header(bearer_token)?;
        let encoded = percent_encode_path_segment(trimmed);
        let body = serde_json::to_vec(&LiveStreamTokenRequest { role })
            .map_err(|err| ApiError::Json(format!("encode live token request: {err}")))?;
        let resp = self.transport.send(&HttpRequest {
            method: "POST".to_string(),
            url: format!("{}/api/v1/channels/{encoded}/live/token", self.base_url),
            headers: vec![
                ("Authorization".to_string(), auth_header),
                ("Content-Type".to_string(), "application/json".to_string()),
            ],
            body: Some(body),
            max_response_bytes: Some(MAX_RESPONSE_BYTES),
        })?;
        decode_json_response_with_secret(&resp, Some(bearer_token)).map_err(|err| match err {
            ApiError::Json(msg) => ApiError::Json(redact_error_message(&msg, Some(bearer_token))),
            other => other,
        })
    }

    /// `POST /api/v1/channels/{id}/participants/{identity}/move`
    ///
    /// Authenticates strictly via `Authorization: Bearer <join_jwt>` header
    /// (zero query-string tokens, zero `X-Mumbo-Identity`, zero body identity).
    /// Redacts both `join_jwt` and optional target `password` from any error.
    pub fn move_channel_participant(
        &self,
        source_channel_id: &str,
        identity: &str,
        request: &MoveChannelParticipantRequest,
        join_jwt: &str,
    ) -> Result<MoveChannelParticipantResponse, ApiError> {
        let src = source_channel_id.trim();
        if src.is_empty() {
            return Err(ApiError::InvalidArgument(
                "source channel id must not be empty".to_string(),
            ));
        }
        let target_identity = identity.trim();
        if target_identity.is_empty() {
            return Err(ApiError::InvalidArgument(
                "participant identity must not be empty".to_string(),
            ));
        }
        let target_channel = request.target_channel_id.trim();
        if target_channel.is_empty() {
            return Err(ApiError::InvalidArgument(
                "target channel id must not be empty".to_string(),
            ));
        }
        if let Some(reason) = request.reason.as_deref() {
            if reason.chars().count() > 256 {
                return Err(ApiError::InvalidArgument(
                    "move reason must be at most 256 characters".to_string(),
                ));
            }
        }
        let auth_header = build_bearer_header(join_jwt)?;
        let encoded_channel = percent_encode_path_segment(src);
        let encoded_identity = percent_encode_path_segment(target_identity);
        let body = serde_json::to_vec(&MoveChannelParticipantRequest {
            target_channel_id: target_channel.to_string(),
            reason: request
                .reason
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string),
            password: request.password.as_ref().filter(|s| !s.is_empty()).cloned(),
        })
        .map_err(|err| ApiError::Json(format!("encode move request: {err}")))?;
        let resp = self.transport.send(&HttpRequest {
            method: "POST".to_string(),
            url: format!(
                "{}/api/v1/channels/{encoded_channel}/participants/{encoded_identity}/move",
                self.base_url
            ),
            headers: vec![
                ("Authorization".to_string(), auth_header),
                ("Content-Type".to_string(), "application/json".to_string()),
            ],
            body: Some(body),
            max_response_bytes: Some(MAX_RESPONSE_BYTES),
        })?;
        decode_json_response_with_secrets(&resp, &[Some(join_jwt), request.password.as_deref()])
    }

    /// `POST /api/v1/admin/rooms/{roomName}/participants/{identity}/move`
    ///
    /// Moderator fallback when `can_moderate_participants` is true and either
    /// `active_join_token` is absent or the ACL move endpoint returned
    /// `403 move_permission_denied`.
    pub fn admin_move_channel_participant(
        &self,
        room_name: &str,
        identity: &str,
        target_channel_id: &str,
        reason: Option<&str>,
        admin_bearer_token: &str,
    ) -> Result<MoveChannelParticipantResponse, ApiError> {
        let room = room_name.trim();
        if room.is_empty() {
            return Err(ApiError::InvalidArgument(
                "room name must not be empty".to_string(),
            ));
        }
        let target_identity = identity.trim();
        if target_identity.is_empty() {
            return Err(ApiError::InvalidArgument(
                "participant identity must not be empty".to_string(),
            ));
        }
        let target_channel = target_channel_id.trim();
        if target_channel.is_empty() {
            return Err(ApiError::InvalidArgument(
                "target channel id must not be empty".to_string(),
            ));
        }
        if let Some(r) = reason {
            if r.chars().count() > 256 {
                return Err(ApiError::InvalidArgument(
                    "move reason must be at most 256 characters".to_string(),
                ));
            }
        }
        let auth_header = build_bearer_header(admin_bearer_token)?;
        let encoded_room = percent_encode_path_segment(room);
        let encoded_identity = percent_encode_path_segment(target_identity);
        let body = serde_json::to_vec(&AdminMoveParticipantRequest {
            target_channel_id: target_channel.to_string(),
            reason: reason
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string),
        })
        .map_err(|err| ApiError::Json(format!("encode admin move request: {err}")))?;
        let resp = self.transport.send(&HttpRequest {
            method: "POST".to_string(),
            url: format!(
                "{}/api/v1/admin/rooms/{encoded_room}/participants/{encoded_identity}/move",
                self.base_url
            ),
            headers: vec![
                ("Authorization".to_string(), auth_header),
                ("Content-Type".to_string(), "application/json".to_string()),
            ],
            body: Some(body),
            max_response_bytes: Some(MAX_RESPONSE_BYTES),
        })?;
        decode_json_response_with_secrets(&resp, &[Some(admin_bearer_token)])
    }

    /// `GET /api/v1/presence`
    pub fn list_presence(&self) -> Result<Vec<PresenceParticipant>, ApiError> {
        let resp: PresenceResponse = self.get_json("/api/v1/presence")?;
        Ok(resp.participants)
    }

    /// `GET /api/v1/channels/{id}/live` (public or optional Bearer join JWT).
    /// Response strictly omits `stream_key` and `whip_url`.
    pub fn list_channel_live_streams(
        &self,
        channel_id: &str,
        bearer_token: Option<&str>,
    ) -> Result<ChannelLiveResponse, ApiError> {
        let trimmed = channel_id.trim();
        if trimmed.is_empty() {
            return Err(ApiError::InvalidArgument(
                "channel id must not be empty".to_string(),
            ));
        }
        let encoded = percent_encode_path_segment(trimmed);
        let mut req = HttpRequest::new(
            "GET",
            format!("{}/api/v1/channels/{encoded}/live", self.base_url),
            None,
        );
        if let Some(tok) = bearer_token.map(str::trim).filter(|t| !t.is_empty()) {
            let auth_header = build_bearer_header(tok)?;
            req.headers.push(("Authorization".to_string(), auth_header));
        }
        let resp = self.transport.send(&req)?;
        decode_json_response_with_secret(&resp, bearer_token)
    }

    /// `POST /api/v1/channels/{id}/live/whip` (requires Bearer join JWT).
    /// Returns a one-time `stream_key` that callers must keep strictly in memory
    /// and zeroize immediately when stopped, reset, dismissed, or disconnected.
    pub fn create_whip_ingress(
        &self,
        channel_id: &str,
        bearer_token: &str,
        request: &CreateWhipIngressRequest,
    ) -> Result<CreateWhipIngressResponse, ApiError> {
        let trimmed = channel_id.trim();
        if trimmed.is_empty() {
            return Err(ApiError::InvalidArgument(
                "channel id must not be empty".to_string(),
            ));
        }
        if let Some(title) = request.title.as_deref() {
            if title.chars().count() > 128 {
                return Err(ApiError::InvalidArgument(
                    "WHIP stream title must be 128 characters or fewer".to_string(),
                ));
            }
        }
        let auth_header = build_bearer_header(bearer_token)?;
        let encoded = percent_encode_path_segment(trimmed);
        let body = serde_json::to_vec(request)
            .map_err(|err| ApiError::Json(format!("encode request: {err}")))?;
        let mut req = HttpRequest::new(
            "POST",
            format!("{}/api/v1/channels/{encoded}/live/whip", self.base_url),
            Some(body),
        );
        req.headers.push(("Authorization".to_string(), auth_header));
        let resp = self.transport.send(&req)?;
        let secret = request.password.as_deref().or(Some(bearer_token));
        let mut decoded: CreateWhipIngressResponse =
            decode_json_response_with_secret(&resp, secret).map_err(|err| {
                // Ensure neither bearer token nor password leaks in error strings.
                match err {
                    ApiError::Http {
                        status,
                        code,
                        message,
                    } => ApiError::Http {
                        status,
                        code,
                        message: redact_error_message(&message, Some(bearer_token)),
                    },
                    other => other,
                }
            })?;
        // Never allow trailing whitespace or accidental empty keys to slip silently.
        decoded.whip_url = decoded.whip_url.trim().to_string();
        decoded.stream_key = decoded.stream_key.trim().to_string();
        Ok(decoded)
    }

    /// `DELETE /api/v1/channels/{id}/live/whip/{ingressID}` (requires Bearer join JWT).
    pub fn delete_whip_ingress(
        &self,
        channel_id: &str,
        bearer_token: &str,
        ingress_id: &str,
    ) -> Result<DeleteWhipIngressResponse, ApiError> {
        let ch_trimmed = channel_id.trim();
        if ch_trimmed.is_empty() {
            return Err(ApiError::InvalidArgument(
                "channel id must not be empty".to_string(),
            ));
        }
        let ing_trimmed = ingress_id.trim();
        if ing_trimmed.is_empty() {
            return Err(ApiError::InvalidArgument(
                "ingress id must not be empty".to_string(),
            ));
        }
        let auth_header = build_bearer_header(bearer_token)?;
        let enc_ch = percent_encode_path_segment(ch_trimmed);
        let enc_ing = percent_encode_path_segment(ing_trimmed);
        let mut req = HttpRequest::new(
            "DELETE",
            format!(
                "{}/api/v1/channels/{enc_ch}/live/whip/{enc_ing}",
                self.base_url
            ),
            None,
        );
        req.headers.push(("Authorization".to_string(), auth_header));
        let resp = self.transport.send(&req)?;
        decode_json_response_with_secret(&resp, Some(bearer_token))
    }

    /// `POST /api/v1/attachments` (`multipart/form-data`, requires bearer join JWT).
    pub fn upload_attachment(
        &self,
        bearer_token: &str,
        bytes: &[u8],
        filename: &str,
        mime_type: &str,
        channel_id: Option<&str>,
    ) -> Result<AttachmentResponse, ApiError> {
        let auth_header = build_bearer_header(bearer_token)?;
        if bytes.len() > MAX_UPLOAD_BYTES {
            return Err(ApiError::InvalidArgument(
                "attachment exceeds 10 MiB upload limit".to_string(),
            ));
        }
        let boundary = generate_multipart_boundary();
        let upload = build_multipart_upload_body(bytes, filename, mime_type, channel_id, &boundary)
            .map_err(ApiError::InvalidArgument)?;

        let resp = self.transport.send(&HttpRequest {
            method: "POST".to_string(),
            url: format!("{}/api/v1/attachments", self.base_url),
            headers: vec![
                ("Authorization".to_string(), auth_header),
                ("Content-Type".to_string(), upload.content_type),
                ("Accept".to_string(), "application/json".to_string()),
            ],
            body: Some(upload.body),
            max_response_bytes: Some(MAX_RESPONSE_BYTES),
        })?;
        decode_json_response_with_secret(&resp, Some(bearer_token.trim()))
    }

    /// `PUT /api/v1/attachments/{id}/live-video` (requires uploader bearer join JWT).
    /// Validates `video/mp4` / `video/quicktime`, ISO BMFF `ftyp`, and `15 MiB` cap.
    pub fn upload_attachment_live_video(
        &self,
        bearer_token: &str,
        attachment_id: &str,
        bytes: &[u8],
        mime_type: &str,
    ) -> Result<AttachmentResponse, ApiError> {
        let auth_header = build_bearer_header(bearer_token)?;
        let trimmed_id = attachment_id.trim();
        if !is_valid_attachment_id(trimmed_id) {
            return Err(ApiError::InvalidArgument(
                "invalid attachment id format".to_string(),
            ));
        }
        let canonical_mime = normalize_live_video_mime_type(mime_type).ok_or_else(|| {
            ApiError::InvalidArgument(
                "unsupported Live Photo video MIME type (expected video/mp4 or video/quicktime)"
                    .to_string(),
            )
        })?;
        if bytes.is_empty() {
            return Err(ApiError::InvalidArgument(
                "Live Photo video payload must not be empty".to_string(),
            ));
        }
        if bytes.len() > MAX_LIVE_VIDEO_BYTES {
            return Err(ApiError::InvalidArgument(
                "Live Photo video exceeds 15 MiB upload limit".to_string(),
            ));
        }
        if !is_iso_bmff_video(bytes) {
            return Err(ApiError::InvalidArgument(
                "Live Photo video payload is not a valid ISO BMFF container".to_string(),
            ));
        }

        let resp = self.transport.send(&HttpRequest {
            method: "PUT".to_string(),
            url: format!(
                "{}/api/v1/attachments/{trimmed_id}/live-video",
                self.base_url
            ),
            headers: vec![
                ("Authorization".to_string(), auth_header),
                ("Content-Type".to_string(), canonical_mime.to_string()),
                ("Accept".to_string(), "application/json".to_string()),
            ],
            body: Some(bytes.to_vec()),
            max_response_bytes: Some(MAX_RESPONSE_BYTES),
        })?;
        decode_json_response_with_secret(&resp, Some(bearer_token.trim()))
    }

    /// `GET /api/v1/attachments/{id}?variant=original|thumb|live_video` with `ETag` / `304` support.
    pub fn download_attachment(
        &self,
        bearer_token: &str,
        attachment_id: &str,
        variant: AttachmentVariant,
        if_none_match: Option<&str>,
    ) -> Result<AttachmentDownloadResult, ApiError> {
        self.download_attachment_with_range(
            bearer_token,
            attachment_id,
            variant,
            if_none_match,
            None,
        )
    }

    /// `GET /api/v1/attachments/{id}?variant=original|thumb|live_video` with optional
    /// HTTP `Range` (`206 Partial Content`) support for `variant=live_video`.
    pub fn download_attachment_with_range(
        &self,
        bearer_token: &str,
        attachment_id: &str,
        variant: AttachmentVariant,
        if_none_match: Option<&str>,
        range: Option<&str>,
    ) -> Result<AttachmentDownloadResult, ApiError> {
        let auth_header = build_bearer_header(bearer_token)?;
        let trimmed_id = attachment_id.trim();
        if !is_valid_attachment_id(trimmed_id) {
            return Err(ApiError::InvalidArgument(
                "invalid attachment id format".to_string(),
            ));
        }

        let is_live_video = variant == AttachmentVariant::LiveVideo;
        let accept = if is_live_video {
            "video/mp4, video/quicktime"
        } else {
            "image/png, image/jpeg, image/webp, image/gif"
        };
        let max_bytes = if is_live_video {
            MAX_LIVE_VIDEO_DOWNLOAD_BYTES
        } else {
            MAX_ATTACHMENT_DOWNLOAD_BYTES
        };

        let mut headers = vec![
            ("Authorization".to_string(), auth_header),
            ("Accept".to_string(), accept.to_string()),
        ];
        if let Some(etag) = if_none_match.map(str::trim).filter(|s| !s.is_empty()) {
            if has_ctl_char(etag) {
                return Err(ApiError::InvalidArgument(
                    "If-None-Match header must not contain control characters".to_string(),
                ));
            }
            headers.push(("If-None-Match".to_string(), etag.to_string()));
        }
        if let Some(range_val) = range.map(str::trim).filter(|s| !s.is_empty()) {
            if has_ctl_char(range_val) {
                return Err(ApiError::InvalidArgument(
                    "Range header must not contain control characters".to_string(),
                ));
            }
            if !range_val
                .get(..6)
                .is_some_and(|prefix| prefix.eq_ignore_ascii_case("bytes="))
            {
                return Err(ApiError::InvalidArgument(
                    "Range header must use bytes= unit".to_string(),
                ));
            }
            headers.push(("Range".to_string(), range_val.to_string()));
        }

        let url = format!(
            "{}/api/v1/attachments/{}?variant={}",
            self.base_url,
            trimmed_id,
            variant.as_query_value()
        );
        let resp = self.transport.send(&HttpRequest {
            method: "GET".to_string(),
            url,
            headers,
            body: None,
            max_response_bytes: Some(max_bytes),
        })?;

        if resp.status == 304 {
            return Ok(AttachmentDownloadResult::NotModified);
        }
        ensure_success_with_secret(&resp, Some(bearer_token.trim()))?;
        if resp.status != 200 && resp.status != 206 {
            return Err(ApiError::Transport(format!(
                "unexpected attachment HTTP status {}",
                resp.status
            )));
        }
        if resp.body.len() > max_bytes {
            return Err(ApiError::Transport(
                "attachment response exceeded maximum download size".to_string(),
            ));
        }

        let mime_type = resp
            .header("content-type")
            .and_then(|raw| {
                if is_live_video {
                    normalize_live_video_mime_type(raw)
                } else {
                    normalize_image_mime_type(raw)
                }
            })
            .ok_or_else(|| {
                ApiError::Transport(
                    "attachment response returned unsupported MIME type".to_string(),
                )
            })?
            .to_string();
        let etag = resp
            .header("etag")
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);

        Ok(AttachmentDownloadResult::Data {
            bytes: resp.body,
            mime_type,
            etag,
        })
    }

    /// `POST /api/v1/channels/{id}/messages` (supports `attachment_ids` with optional empty body).
    pub fn send_channel_message(
        &self,
        bearer_token: &str,
        channel_id: &str,
        request: &CreateMessageRequest,
    ) -> Result<MessageMutationResponse, ApiError> {
        let auth_header = build_bearer_header(bearer_token)?;
        let trimmed_channel = channel_id.trim();
        if trimmed_channel.is_empty() {
            return Err(ApiError::InvalidArgument(
                "channel id must not be empty".to_string(),
            ));
        }
        if request.client_msg_id.trim().is_empty() {
            return Err(ApiError::InvalidArgument(
                "client_msg_id must not be empty".to_string(),
            ));
        }
        if request.attachment_ids.len() > MAX_ATTACHMENTS_PER_MESSAGE {
            return Err(ApiError::InvalidArgument(format!(
                "at most {MAX_ATTACHMENTS_PER_MESSAGE} attachments are allowed per message"
            )));
        }
        for att_id in &request.attachment_ids {
            if !is_valid_attachment_id(att_id) {
                return Err(ApiError::InvalidArgument(
                    "invalid attachment id in message request".to_string(),
                ));
            }
        }
        if request.body.trim().is_empty() && request.attachment_ids.is_empty() {
            return Err(ApiError::InvalidArgument(
                "message body or attachment_ids must be non-empty".to_string(),
            ));
        }

        let encoded = percent_encode_path_segment(trimmed_channel);
        let body = serde_json::to_vec(request)
            .map_err(|err| ApiError::Json(format!("encode request: {err}")))?;
        let resp = self.transport.send(&HttpRequest {
            method: "POST".to_string(),
            url: format!("{}/api/v1/channels/{encoded}/messages", self.base_url),
            headers: vec![("Authorization".to_string(), auth_header)],
            body: Some(body),
            max_response_bytes: Some(MAX_RESPONSE_BYTES),
        })?;
        decode_json_response_with_secret(&resp, Some(bearer_token.trim()))
    }

    /// `PATCH /api/v1/channels/{id}/messages/{messageId}` (author-only edit).
    pub fn update_channel_message(
        &self,
        bearer_token: &str,
        channel_id: &str,
        message_id: &str,
        request: &UpdateMessageRequest,
    ) -> Result<MessageMutationResponse, ApiError> {
        let auth_header = build_bearer_header(bearer_token)?;
        let trimmed_channel = channel_id.trim();
        let trimmed_msg = message_id.trim();
        if trimmed_channel.is_empty() || has_ctl_char(trimmed_channel) {
            return Err(ApiError::InvalidArgument(
                "channel id must not be empty or contain control characters".to_string(),
            ));
        }
        if trimmed_msg.is_empty() || has_ctl_char(trimmed_msg) {
            return Err(ApiError::InvalidArgument(
                "message id must not be empty or contain control characters".to_string(),
            ));
        }
        if request.body.len() > MAX_MESSAGE_BODY_BYTES {
            return Err(ApiError::InvalidArgument(format!(
                "message body must not exceed {MAX_MESSAGE_BODY_BYTES} UTF-8 bytes"
            )));
        }

        let encoded_ch = percent_encode_path_segment(trimmed_channel);
        let encoded_msg = percent_encode_path_segment(trimmed_msg);
        let body = serde_json::to_vec(request)
            .map_err(|err| ApiError::Json(format!("encode request: {err}")))?;
        let resp = self.transport.send(&HttpRequest {
            method: "PATCH".to_string(),
            url: format!(
                "{}/api/v1/channels/{encoded_ch}/messages/{encoded_msg}",
                self.base_url
            ),
            headers: vec![
                ("Authorization".to_string(), auth_header),
                ("Content-Type".to_string(), "application/json".to_string()),
            ],
            body: Some(body),
            max_response_bytes: Some(MAX_RESPONSE_BYTES),
        })?;
        decode_json_response_with_secret(&resp, Some(bearer_token.trim()))
    }

    /// `DELETE /api/v1/channels/{id}/messages/{messageId}` (author or `manage_messages`).
    pub fn delete_channel_message(
        &self,
        bearer_token: &str,
        channel_id: &str,
        message_id: &str,
    ) -> Result<MessageDeleteResponse, ApiError> {
        let auth_header = build_bearer_header(bearer_token)?;
        let trimmed_channel = channel_id.trim();
        let trimmed_msg = message_id.trim();
        if trimmed_channel.is_empty() || has_ctl_char(trimmed_channel) {
            return Err(ApiError::InvalidArgument(
                "channel id must not be empty or contain control characters".to_string(),
            ));
        }
        if trimmed_msg.is_empty() || has_ctl_char(trimmed_msg) {
            return Err(ApiError::InvalidArgument(
                "message id must not be empty or contain control characters".to_string(),
            ));
        }
        let encoded_ch = percent_encode_path_segment(trimmed_channel);
        let encoded_msg = percent_encode_path_segment(trimmed_msg);
        let resp = self.transport.send(&HttpRequest {
            method: "DELETE".to_string(),
            url: format!(
                "{}/api/v1/channels/{encoded_ch}/messages/{encoded_msg}",
                self.base_url
            ),
            headers: vec![("Authorization".to_string(), auth_header)],
            body: None,
            max_response_bytes: Some(MAX_RESPONSE_BYTES),
        })?;
        decode_json_response_with_secret(&resp, Some(bearer_token.trim()))
    }

    /// `PUT` or `DELETE /api/v1/channels/{id}/messages/{messageId}/reactions/{emoji}`.
    pub fn set_channel_message_reaction(
        &self,
        bearer_token: &str,
        channel_id: &str,
        message_id: &str,
        emoji: &str,
        add: bool,
    ) -> Result<MessageReactionResponse, ApiError> {
        let auth_header = build_bearer_header(bearer_token)?;
        let trimmed_channel = channel_id.trim();
        let trimmed_msg = message_id.trim();
        let trimmed_emoji = emoji.trim();
        if trimmed_channel.is_empty() || has_ctl_char(trimmed_channel) {
            return Err(ApiError::InvalidArgument(
                "channel id must not be empty or contain control characters".to_string(),
            ));
        }
        if trimmed_msg.is_empty() || has_ctl_char(trimmed_msg) {
            return Err(ApiError::InvalidArgument(
                "message id must not be empty or contain control characters".to_string(),
            ));
        }
        if trimmed_emoji.is_empty()
            || trimmed_emoji.len() > MAX_REACTION_EMOJI_BYTES
            || has_ctl_char(trimmed_emoji)
        {
            return Err(ApiError::InvalidArgument(
                "emoji must be 1..=64 UTF-8 bytes without control characters".to_string(),
            ));
        }
        let encoded_ch = percent_encode_path_segment(trimmed_channel);
        let encoded_msg = percent_encode_path_segment(trimmed_msg);
        let encoded_emoji = percent_encode_path_segment(trimmed_emoji);
        let resp = self.transport.send(&HttpRequest {
            method: if add { "PUT" } else { "DELETE" }.to_string(),
            url: format!(
                "{}/api/v1/channels/{encoded_ch}/messages/{encoded_msg}/reactions/{encoded_emoji}",
                self.base_url
            ),
            headers: vec![("Authorization".to_string(), auth_header)],
            body: None,
            max_response_bytes: Some(MAX_RESPONSE_BYTES),
        })?;
        decode_json_response_with_secret(&resp, Some(bearer_token.trim()))
    }

    /// `GET /api/v1/channels/{id}/messages` with optional bearer JWT and pagination.
    pub fn list_channel_messages(
        &self,
        channel_id: &str,
        bearer_token: Option<&str>,
        before: Option<&str>,
        limit: Option<u32>,
    ) -> Result<MessageListResponse, ApiError> {
        let trimmed_channel = channel_id.trim();
        if trimmed_channel.is_empty() {
            return Err(ApiError::InvalidArgument(
                "channel id must not be empty".to_string(),
            ));
        }
        let encoded = percent_encode_path_segment(trimmed_channel);
        let mut query_parts = Vec::new();
        if let Some(cursor) = before.map(str::trim).filter(|s| !s.is_empty()) {
            query_parts.push(format!("before={}", percent_encode_path_segment(cursor)));
        }
        if let Some(lim) = limit {
            query_parts.push(format!("limit={}", lim.clamp(1, 100)));
        }
        let url = if query_parts.is_empty() {
            format!("{}/api/v1/channels/{encoded}/messages", self.base_url)
        } else {
            format!(
                "{}/api/v1/channels/{encoded}/messages?{}",
                self.base_url,
                query_parts.join("&")
            )
        };
        let mut headers = Vec::new();
        if let Some(token) = bearer_token.filter(|s| !s.trim().is_empty()) {
            headers.push(("Authorization".to_string(), build_bearer_header(token)?));
        }
        let resp = self.transport.send(&HttpRequest {
            method: "GET".to_string(),
            url,
            headers,
            body: None,
            max_response_bytes: Some(MAX_RESPONSE_BYTES),
        })?;
        decode_json_response_with_secret(
            &resp,
            bearer_token.map(str::trim).filter(|s| !s.is_empty()),
        )
    }

    /// `GET /api/v1/channels/{id}/read-cursor` (requires Bearer join JWT).
    pub fn get_channel_read_cursor(
        &self,
        channel_id: &str,
        bearer_token: &str,
    ) -> Result<ReadCursor, ApiError> {
        let trimmed = channel_id.trim();
        if trimmed.is_empty() {
            return Err(ApiError::InvalidArgument(
                "channel id must not be empty".to_string(),
            ));
        }
        let auth_header = build_bearer_header(bearer_token)?;
        let encoded = percent_encode_path_segment(trimmed);
        let resp = self.transport.send(&HttpRequest {
            method: "GET".to_string(),
            url: format!("{}/api/v1/channels/{encoded}/read-cursor", self.base_url),
            headers: vec![
                ("Authorization".to_string(), auth_header),
                ("Cache-Control".to_string(), "no-store".to_string()),
            ],
            body: None,
            max_response_bytes: Some(MAX_RESPONSE_BYTES),
        })?;
        decode_json_response_with_secret(&resp, Some(bearer_token.trim()))
    }

    /// `PUT /api/v1/channels/{id}/read-cursor` (requires Bearer join JWT).
    pub fn put_channel_read_cursor(
        &self,
        channel_id: &str,
        bearer_token: &str,
        request: &SetReadCursorRequest,
    ) -> Result<ReadCursor, ApiError> {
        let trimmed = channel_id.trim();
        if trimmed.is_empty() {
            return Err(ApiError::InvalidArgument(
                "channel id must not be empty".to_string(),
            ));
        }
        if request.last_read_message_id.trim().is_empty() {
            return Err(ApiError::InvalidArgument(
                "last_read_message_id must not be empty".to_string(),
            ));
        }
        let auth_header = build_bearer_header(bearer_token)?;
        let encoded = percent_encode_path_segment(trimmed);
        let body = serde_json::to_vec(request)
            .map_err(|err| ApiError::Json(format!("encode request: {err}")))?;
        let resp = self.transport.send(&HttpRequest {
            method: "PUT".to_string(),
            url: format!("{}/api/v1/channels/{encoded}/read-cursor", self.base_url),
            headers: vec![
                ("Authorization".to_string(), auth_header),
                ("Cache-Control".to_string(), "no-store".to_string()),
            ],
            body: Some(body),
            max_response_bytes: Some(MAX_RESPONSE_BYTES),
        })?;
        decode_json_response_with_secret(&resp, Some(bearer_token.trim()))
    }

    /// `GET /api/v1/users/{id}/avatar` with header-only Bearer auth and `ETag` / `304` / `404` support.
    pub fn fetch_user_avatar(
        &self,
        bearer_token: &str,
        user_id: &str,
        if_none_match: Option<&str>,
    ) -> Result<AvatarDownloadResult, ApiError> {
        let auth_header = build_bearer_header(bearer_token)?;
        let trimmed_id = user_id.trim();
        if trimmed_id.is_empty() || has_ctl_char(trimmed_id) {
            return Err(ApiError::InvalidArgument(
                "user id must not be empty or contain control characters".to_string(),
            ));
        }

        let mut headers = vec![
            ("Authorization".to_string(), auth_header),
            (
                "Accept".to_string(),
                "image/png, image/jpeg, image/webp, image/gif".to_string(),
            ),
        ];
        if let Some(etag) = if_none_match.map(str::trim).filter(|s| !s.is_empty()) {
            if has_ctl_char(etag) {
                return Err(ApiError::InvalidArgument(
                    "If-None-Match header must not contain control characters".to_string(),
                ));
            }
            headers.push(("If-None-Match".to_string(), etag.to_string()));
        }

        let url = format!(
            "{}/api/v1/users/{}/avatar",
            self.base_url,
            percent_encode_path_segment(trimmed_id)
        );
        let resp = self.transport.send(&HttpRequest {
            method: "GET".to_string(),
            url,
            headers,
            body: None,
            max_response_bytes: Some(crate::read_receipts::MAX_AVATAR_DOWNLOAD_BYTES),
        })?;

        if resp.status == 304 {
            return Ok(AvatarDownloadResult::NotModified);
        }
        if resp.status == 404 {
            return Ok(AvatarDownloadResult::NotFound);
        }
        ensure_success_with_secret(&resp, Some(bearer_token.trim()))?;

        let mime_type = resp
            .header("content-type")
            .and_then(normalize_image_mime_type)
            .ok_or_else(|| {
                ApiError::Transport("avatar response returned unsupported MIME type".to_string())
            })?
            .to_string();
        let etag = resp
            .header("etag")
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);

        Ok(AvatarDownloadResult::Data {
            bytes: resp.body,
            mime_type,
            etag,
        })
    }

    /// `GET /api/v1/channels/{id}/read-cursors` (requires Bearer join JWT).
    pub fn get_channel_read_cursors(
        &self,
        channel_id: &str,
        bearer_token: &str,
    ) -> Result<ChannelReadCursorsResponse, ApiError> {
        let trimmed = channel_id.trim();
        if trimmed.is_empty() {
            return Err(ApiError::InvalidArgument(
                "channel id must not be empty".to_string(),
            ));
        }
        let auth_header = build_bearer_header(bearer_token)?;
        let encoded = percent_encode_path_segment(trimmed);
        let resp = self.transport.send(&HttpRequest {
            method: "GET".to_string(),
            url: format!("{}/api/v1/channels/{encoded}/read-cursors", self.base_url),
            headers: vec![
                ("Authorization".to_string(), auth_header),
                ("Cache-Control".to_string(), "no-store".to_string()),
            ],
            body: None,
            max_response_bytes: Some(MAX_RESPONSE_BYTES),
        })?;
        decode_json_response_with_secret(&resp, Some(bearer_token.trim()))
    }

    /// `GET /api/v1/direct-messages` (requires Bearer join JWT, `Cache-Control: no-store`).
    /// Returns the caller's active 1:1 direct message conversations sorted newest-first.
    pub fn list_direct_conversations(
        &self,
        bearer_token: &str,
        limit: Option<u32>,
    ) -> Result<DirectConversationListResponse, ApiError> {
        let auth_header = build_bearer_header(bearer_token)?;
        let url = match limit {
            Some(lim) => format!(
                "{}/api/v1/direct-messages?limit={}",
                self.base_url,
                lim.clamp(1, 100)
            ),
            None => format!("{}/api/v1/direct-messages", self.base_url),
        };
        let resp = self.transport.send(&HttpRequest {
            method: "GET".to_string(),
            url,
            headers: vec![
                ("Authorization".to_string(), auth_header),
                ("Cache-Control".to_string(), "no-store".to_string()),
            ],
            body: None,
            max_response_bytes: Some(MAX_RESPONSE_BYTES),
        })?;
        decode_json_response_with_secret(&resp, Some(bearer_token.trim()))
    }

    /// `POST /api/v1/direct-messages/{identity}` (requires Bearer join JWT, `Cache-Control: no-store`).
    /// Fails closed client-side when `request.mention_all` is `true`.
    pub fn send_direct_message(
        &self,
        bearer_token: &str,
        peer_identity: &str,
        request: &CreateMessageRequest,
    ) -> Result<MessageMutationResponse, ApiError> {
        if request.mention_all {
            return Err(ApiError::InvalidArgument(
                "@all mentions are forbidden in direct messages".to_string(),
            ));
        }
        let trimmed_peer = peer_identity.trim();
        if trimmed_peer.is_empty() || has_ctl_char(trimmed_peer) {
            return Err(ApiError::InvalidArgument(
                "peer identity must not be empty or contain control characters".to_string(),
            ));
        }
        let auth_header = build_bearer_header(bearer_token)?;
        let encoded = percent_encode_path_segment(trimmed_peer);
        let body = serde_json::to_vec(request)
            .map_err(|err| ApiError::Json(format!("encode request: {err}")))?;
        let resp = self.transport.send(&HttpRequest {
            method: "POST".to_string(),
            url: format!("{}/api/v1/direct-messages/{encoded}", self.base_url),
            headers: vec![
                ("Authorization".to_string(), auth_header),
                ("Cache-Control".to_string(), "no-store".to_string()),
                ("Content-Type".to_string(), "application/json".to_string()),
            ],
            body: Some(body),
            max_response_bytes: Some(MAX_RESPONSE_BYTES),
        })?;
        decode_json_response_with_secret(&resp, Some(bearer_token.trim()))
    }

    /// `PATCH /api/v1/direct-messages/{identity}/messages/{messageId}` (author-only edit, `Cache-Control: no-store`).
    /// Fails closed client-side when `request.mention_all` is `Some(true)`.
    pub fn update_direct_message(
        &self,
        bearer_token: &str,
        peer_identity: &str,
        message_id: &str,
        request: &UpdateMessageRequest,
    ) -> Result<MessageMutationResponse, ApiError> {
        if request.mention_all == Some(true) {
            return Err(ApiError::InvalidArgument(
                "@all mentions are forbidden in direct messages".to_string(),
            ));
        }
        let trimmed_peer = peer_identity.trim();
        let trimmed_msg = message_id.trim();
        if trimmed_peer.is_empty() || has_ctl_char(trimmed_peer) {
            return Err(ApiError::InvalidArgument(
                "peer identity must not be empty or contain control characters".to_string(),
            ));
        }
        if trimmed_msg.is_empty() || has_ctl_char(trimmed_msg) {
            return Err(ApiError::InvalidArgument(
                "message id must not be empty or contain control characters".to_string(),
            ));
        }
        if request.body.len() > MAX_MESSAGE_BODY_BYTES {
            return Err(ApiError::InvalidArgument(format!(
                "message body must not exceed {MAX_MESSAGE_BODY_BYTES} UTF-8 bytes"
            )));
        }
        let auth_header = build_bearer_header(bearer_token)?;
        let encoded_peer = percent_encode_path_segment(trimmed_peer);
        let encoded_msg = percent_encode_path_segment(trimmed_msg);
        let body = serde_json::to_vec(request)
            .map_err(|err| ApiError::Json(format!("encode request: {err}")))?;
        let resp = self.transport.send(&HttpRequest {
            method: "PATCH".to_string(),
            url: format!(
                "{}/api/v1/direct-messages/{encoded_peer}/messages/{encoded_msg}",
                self.base_url
            ),
            headers: vec![
                ("Authorization".to_string(), auth_header),
                ("Cache-Control".to_string(), "no-store".to_string()),
                ("Content-Type".to_string(), "application/json".to_string()),
            ],
            body: Some(body),
            max_response_bytes: Some(MAX_RESPONSE_BYTES),
        })?;
        decode_json_response_with_secret(&resp, Some(bearer_token.trim()))
    }

    /// `DELETE /api/v1/direct-messages/{identity}/messages/{messageId}` (author-only, `Cache-Control: no-store`).
    pub fn delete_direct_message(
        &self,
        bearer_token: &str,
        peer_identity: &str,
        message_id: &str,
    ) -> Result<MessageDeleteResponse, ApiError> {
        let trimmed_peer = peer_identity.trim();
        let trimmed_msg = message_id.trim();
        if trimmed_peer.is_empty() || has_ctl_char(trimmed_peer) {
            return Err(ApiError::InvalidArgument(
                "peer identity must not be empty or contain control characters".to_string(),
            ));
        }
        if trimmed_msg.is_empty() || has_ctl_char(trimmed_msg) {
            return Err(ApiError::InvalidArgument(
                "message id must not be empty or contain control characters".to_string(),
            ));
        }
        let auth_header = build_bearer_header(bearer_token)?;
        let encoded_peer = percent_encode_path_segment(trimmed_peer);
        let encoded_msg = percent_encode_path_segment(trimmed_msg);
        let resp = self.transport.send(&HttpRequest {
            method: "DELETE".to_string(),
            url: format!(
                "{}/api/v1/direct-messages/{encoded_peer}/messages/{encoded_msg}",
                self.base_url
            ),
            headers: vec![
                ("Authorization".to_string(), auth_header),
                ("Cache-Control".to_string(), "no-store".to_string()),
            ],
            body: None,
            max_response_bytes: Some(MAX_RESPONSE_BYTES),
        })?;
        decode_json_response_with_secret(&resp, Some(bearer_token.trim()))
    }

    /// `PUT` or `DELETE /api/v1/direct-messages/{identity}/messages/{messageId}/reactions/{emoji}`
    /// (`Cache-Control: no-store`).
    pub fn set_direct_message_reaction(
        &self,
        bearer_token: &str,
        peer_identity: &str,
        message_id: &str,
        emoji: &str,
        add: bool,
    ) -> Result<MessageReactionResponse, ApiError> {
        let trimmed_peer = peer_identity.trim();
        let trimmed_msg = message_id.trim();
        let trimmed_emoji = emoji.trim();
        if trimmed_peer.is_empty() || has_ctl_char(trimmed_peer) {
            return Err(ApiError::InvalidArgument(
                "peer identity must not be empty or contain control characters".to_string(),
            ));
        }
        if trimmed_msg.is_empty() || has_ctl_char(trimmed_msg) {
            return Err(ApiError::InvalidArgument(
                "message id must not be empty or contain control characters".to_string(),
            ));
        }
        if trimmed_emoji.is_empty()
            || trimmed_emoji.len() > MAX_REACTION_EMOJI_BYTES
            || has_ctl_char(trimmed_emoji)
        {
            return Err(ApiError::InvalidArgument(
                "emoji must be 1..=64 UTF-8 bytes without control characters".to_string(),
            ));
        }
        let auth_header = build_bearer_header(bearer_token)?;
        let encoded_peer = percent_encode_path_segment(trimmed_peer);
        let encoded_msg = percent_encode_path_segment(trimmed_msg);
        let encoded_emoji = percent_encode_path_segment(trimmed_emoji);
        let resp = self.transport.send(&HttpRequest {
            method: if add { "PUT" } else { "DELETE" }.to_string(),
            url: format!(
                "{}/api/v1/direct-messages/{encoded_peer}/messages/{encoded_msg}/reactions/{encoded_emoji}",
                self.base_url
            ),
            headers: vec![
                ("Authorization".to_string(), auth_header),
                ("Cache-Control".to_string(), "no-store".to_string()),
            ],
            body: None,
            max_response_bytes: Some(MAX_RESPONSE_BYTES),
        })?;
        decode_json_response_with_secret(&resp, Some(bearer_token.trim()))
    }

    /// `GET /api/v1/direct-messages/{identity}` (requires Bearer join JWT, `Cache-Control: no-store`).
    pub fn list_direct_messages(
        &self,
        peer_identity: &str,
        bearer_token: &str,
        before: Option<&str>,
        limit: Option<u32>,
    ) -> Result<DirectMessageListResponse, ApiError> {
        let trimmed_peer = peer_identity.trim();
        if trimmed_peer.is_empty() {
            return Err(ApiError::InvalidArgument(
                "peer identity must not be empty".to_string(),
            ));
        }
        let auth_header = build_bearer_header(bearer_token)?;
        let encoded = percent_encode_path_segment(trimmed_peer);
        let mut query_parts = Vec::new();
        if let Some(cursor) = before.map(str::trim).filter(|s| !s.is_empty()) {
            query_parts.push(format!("before={}", percent_encode_path_segment(cursor)));
        }
        if let Some(lim) = limit {
            query_parts.push(format!("limit={}", lim.clamp(1, 100)));
        }
        let url = if query_parts.is_empty() {
            format!("{}/api/v1/direct-messages/{encoded}", self.base_url)
        } else {
            format!(
                "{}/api/v1/direct-messages/{encoded}?{}",
                self.base_url,
                query_parts.join("&")
            )
        };
        let resp = self.transport.send(&HttpRequest {
            method: "GET".to_string(),
            url,
            headers: vec![
                ("Authorization".to_string(), auth_header),
                ("Cache-Control".to_string(), "no-store".to_string()),
            ],
            body: None,
            max_response_bytes: Some(MAX_RESPONSE_BYTES),
        })?;
        decode_json_response_with_secret(&resp, Some(bearer_token.trim()))
    }

    /// `GET /api/v1/direct-messages/{identity}/read-cursor` (requires Bearer join JWT, `Cache-Control: no-store`).
    pub fn get_direct_read_cursor(
        &self,
        peer_identity: &str,
        bearer_token: &str,
    ) -> Result<DirectReadCursorResponse, ApiError> {
        let trimmed_peer = peer_identity.trim();
        if trimmed_peer.is_empty() {
            return Err(ApiError::InvalidArgument(
                "peer identity must not be empty".to_string(),
            ));
        }
        let auth_header = build_bearer_header(bearer_token)?;
        let encoded = percent_encode_path_segment(trimmed_peer);
        let resp = self.transport.send(&HttpRequest {
            method: "GET".to_string(),
            url: format!(
                "{}/api/v1/direct-messages/{encoded}/read-cursor",
                self.base_url
            ),
            headers: vec![
                ("Authorization".to_string(), auth_header),
                ("Cache-Control".to_string(), "no-store".to_string()),
            ],
            body: None,
            max_response_bytes: Some(MAX_RESPONSE_BYTES),
        })?;
        decode_json_response_with_secret(&resp, Some(bearer_token.trim()))
    }

    /// `PUT /api/v1/direct-messages/{identity}/read-cursor` (requires Bearer join JWT, `Cache-Control: no-store`).
    pub fn put_direct_read_cursor(
        &self,
        peer_identity: &str,
        bearer_token: &str,
        request: &SetReadCursorRequest,
    ) -> Result<DirectReadCursorResponse, ApiError> {
        let trimmed_peer = peer_identity.trim();
        if trimmed_peer.is_empty() {
            return Err(ApiError::InvalidArgument(
                "peer identity must not be empty".to_string(),
            ));
        }
        if request.last_read_message_id.trim().is_empty() {
            return Err(ApiError::InvalidArgument(
                "last_read_message_id must not be empty".to_string(),
            ));
        }
        let auth_header = build_bearer_header(bearer_token)?;
        let encoded = percent_encode_path_segment(trimmed_peer);
        let body = serde_json::to_vec(request)
            .map_err(|err| ApiError::Json(format!("encode request: {err}")))?;
        let resp = self.transport.send(&HttpRequest {
            method: "PUT".to_string(),
            url: format!(
                "{}/api/v1/direct-messages/{encoded}/read-cursor",
                self.base_url
            ),
            headers: vec![
                ("Authorization".to_string(), auth_header),
                ("Cache-Control".to_string(), "no-store".to_string()),
            ],
            body: Some(body),
            max_response_bytes: Some(MAX_RESPONSE_BYTES),
        })?;
        decode_json_response_with_secret(&resp, Some(bearer_token.trim()))
    }

    /// `POST /api/v1/channels/{id}/typing` (requires Bearer join JWT).
    pub fn set_channel_typing(
        &self,
        channel_id: &str,
        is_typing: bool,
        bearer_token: &str,
    ) -> Result<TypingStatusResponse, ApiError> {
        let trimmed_channel = channel_id.trim();
        if trimmed_channel.is_empty() {
            return Err(ApiError::InvalidArgument(
                "channel id must not be empty".to_string(),
            ));
        }
        let auth_header = build_bearer_header(bearer_token)?;
        let encoded = percent_encode_path_segment(trimmed_channel);
        let req = if is_typing {
            SetTypingRequest::start()
        } else {
            SetTypingRequest::stop()
        };
        let body = serde_json::to_vec(&req)
            .map_err(|err| ApiError::Json(format!("encode request: {err}")))?;
        let resp = self.transport.send(&HttpRequest {
            method: "POST".to_string(),
            url: format!("{}/api/v1/channels/{encoded}/typing", self.base_url),
            headers: vec![("Authorization".to_string(), auth_header)],
            body: Some(body),
            max_response_bytes: Some(MAX_RESPONSE_BYTES),
        })?;
        decode_json_response_with_secret(&resp, Some(bearer_token.trim()))
    }

    /// `POST /api/v1/direct-messages/{identity}/typing` (requires Bearer join JWT,
    /// `Cache-Control: no-store`, blank/self validation, zero logging of peer identity or state).
    pub fn set_direct_typing(
        &self,
        peer_identity: &str,
        is_typing: bool,
        bearer_token: &str,
    ) -> Result<TypingStatusResponse, ApiError> {
        let trimmed_peer = peer_identity.trim();
        if trimmed_peer.is_empty() {
            return Err(ApiError::InvalidArgument(
                "peer identity must not be empty".to_string(),
            ));
        }
        let auth_header = build_bearer_header(bearer_token)?;
        if extract_jwt_subject(bearer_token.trim()).as_deref() == Some(trimmed_peer) {
            return Err(ApiError::InvalidArgument(
                "cannot send direct typing indicator to yourself".to_string(),
            ));
        }
        let encoded = percent_encode_path_segment(trimmed_peer);
        let req = if is_typing {
            SetTypingRequest::start()
        } else {
            SetTypingRequest::stop()
        };
        let body = serde_json::to_vec(&req)
            .map_err(|err| ApiError::Json(format!("encode request: {err}")))?;
        let resp = self.transport.send(&HttpRequest {
            method: "POST".to_string(),
            url: format!("{}/api/v1/direct-messages/{encoded}/typing", self.base_url),
            headers: vec![
                ("Authorization".to_string(), auth_header),
                ("Cache-Control".to_string(), "no-store".to_string()),
            ],
            body: Some(body),
            max_response_bytes: Some(MAX_RESPONSE_BYTES),
        })?;
        decode_json_response_with_secrets(&resp, &[Some(bearer_token.trim()), Some(trimmed_peer)])
    }

    /// Returns the SSE event-stream URL (`GET /api/v1/events`).
    pub fn events_url(&self) -> String {
        format!("{}/api/v1/events", self.base_url)
    }

    /// Opens `GET /api/v1/events` using the default [`StdSseTransport`].
    pub fn open_events_stream(
        &self,
        last_event_id: Option<&str>,
    ) -> Result<SseEventReader, ApiError> {
        self.open_events_stream_with_auth(&StdSseTransport::default(), last_event_id, None)
    }

    /// Opens `GET /api/v1/events` using a pluggable [`SseTransport`].
    pub fn open_events_stream_with(
        &self,
        transport: &dyn SseTransport,
        last_event_id: Option<&str>,
    ) -> Result<SseEventReader, ApiError> {
        self.open_events_stream_with_auth(transport, last_event_id, None)
    }

    /// Opens `GET /api/v1/events` with an optional `Authorization: Bearer <token>`
    /// header (never appended to the URL query string).
    pub fn open_events_stream_with_auth(
        &self,
        transport: &dyn SseTransport,
        last_event_id: Option<&str>,
        bearer_token: Option<&str>,
    ) -> Result<SseEventReader, ApiError> {
        let url = self.events_url();
        let clean_token = bearer_token.map(str::trim).filter(|s| !s.is_empty());
        let resp = transport.open_events_stream_with_auth(&url, last_event_id, clean_token)?;
        if !(200..300).contains(&resp.status) {
            let mut body = Vec::new();
            let reader = resp.reader;
            let _ = reader.take(64 * 1024).read_to_end(&mut body);
            return Err(build_http_error_redacted(
                &HttpResponse {
                    status: resp.status,
                    headers: Vec::new(),
                    body,
                },
                clean_token,
            ));
        }
        Ok(SseEventReader::from_reader(resp.reader, last_event_id))
    }

    fn get_response_with_headers(
        &self,
        path: &str,
        headers: &[(&str, &str)],
    ) -> Result<HttpResponse, ApiError> {
        let mut req = HttpRequest::new("GET", format!("{}{path}", self.base_url), None);
        for (name, value) in headers {
            req.headers
                .push(((*name).to_string(), (*value).to_string()));
        }
        self.transport.send(&req)
    }

    fn get_json<T: DeserializeOwned>(&self, path: &str) -> Result<T, ApiError> {
        let resp = self.get_response_with_headers(path, &[])?;
        decode_json_response(&resp)
    }

    fn post_json<B: Serialize, T: DeserializeOwned>(
        &self,
        path: &str,
        payload: &B,
    ) -> Result<T, ApiError> {
        let body = serde_json::to_vec(payload)
            .map_err(|err| ApiError::Json(format!("encode request: {err}")))?;
        let resp = self.transport.send(&HttpRequest::new(
            "POST",
            format!("{}{path}", self.base_url),
            Some(body),
        ))?;
        decode_json_response(&resp)
    }
}

fn ensure_success(resp: &HttpResponse) -> Result<(), ApiError> {
    ensure_success_with_secret(resp, None)
}

fn ensure_success_with_secret(resp: &HttpResponse, secret: Option<&str>) -> Result<(), ApiError> {
    if (200..300).contains(&resp.status) {
        return Ok(());
    }
    Err(build_http_error_redacted(resp, secret))
}

fn ensure_success_with_secrets(
    resp: &HttpResponse,
    secrets: &[Option<&str>],
) -> Result<(), ApiError> {
    if (200..300).contains(&resp.status) {
        return Ok(());
    }
    let mut err = build_http_error_redacted(resp, None);
    if let ApiError::Http {
        ref mut message, ..
    } = err
    {
        for secret in secrets.iter().flatten() {
            if !secret.is_empty() {
                *message = message.replace(secret, "[REDACTED]");
            }
            let trimmed = secret.trim();
            if !trimmed.is_empty() && trimmed != *secret {
                *message = message.replace(trimmed, "[REDACTED]");
            }
        }
    }
    Err(err)
}

fn decode_json_response<T: DeserializeOwned>(resp: &HttpResponse) -> Result<T, ApiError> {
    decode_json_response_with_secret(resp, None)
}

fn decode_json_response_with_secret<T: DeserializeOwned>(
    resp: &HttpResponse,
    secret: Option<&str>,
) -> Result<T, ApiError> {
    ensure_success_with_secret(resp, secret)?;
    serde_json::from_slice(&resp.body)
        .map_err(|err| ApiError::Json(format!("decode response: {err}")))
}

fn decode_json_response_with_secrets<T: DeserializeOwned>(
    resp: &HttpResponse,
    secrets: &[Option<&str>],
) -> Result<T, ApiError> {
    ensure_success_with_secrets(resp, secrets)?;
    serde_json::from_slice(&resp.body).map_err(|err| {
        ApiError::Json(redact_error_messages(
            &format!("decode response: {err}"),
            secrets,
        ))
    })
}

fn redact_error_messages(message: &str, secrets: &[Option<&str>]) -> String {
    let mut out = message.to_string();
    for secret in secrets.iter().flatten() {
        out = redact_error_message(&out, Some(secret));
    }
    out
}

fn normalize_audio_mix_mode_value(val: &mut serde_json::Value) {
    if let Some(raw) = val.as_str() {
        let lower = raw.trim().to_ascii_lowercase();
        let normalized = if lower == "mixed" { "mixed" } else { "direct" };
        *val = serde_json::Value::String(normalized.to_string());
    }
}

fn normalize_server_capabilities_json(raw: &mut serde_json::Value) {
    if let Some(caps) = raw.get_mut("capabilities").and_then(|v| v.as_object_mut()) {
        if let Some(mode) = caps.get_mut("default_downlink_audio_mode") {
            if !mode.is_null() {
                normalize_audio_mix_mode_value(mode);
            }
        }
    }
}

fn normalize_join_token_audio_mix_json(raw: &mut serde_json::Value) {
    if let Some(mix) = raw.get_mut("audio_mix").and_then(|v| v.as_object_mut()) {
        if let Some(mode) = mix.get_mut("mode") {
            normalize_audio_mix_mode_value(mode);
        }
    }
}

fn decode_audio_mix_preferences_response(
    resp: &HttpResponse,
    join_bearer_token: &str,
) -> Result<AudioMixPreferences, ApiError> {
    ensure_success_with_secret(resp, Some(join_bearer_token))?;
    if resp.status == 204 || resp.body.is_empty() {
        return Ok(AudioMixPreferences::default());
    }
    let mut raw: serde_json::Value = serde_json::from_slice(&resp.body).map_err(|err| {
        ApiError::Json(redact_error_message(
            &format!("decode audio-mix preferences response: {err}"),
            Some(join_bearer_token),
        ))
    })?;
    if let Some(obj) = raw.as_object_mut() {
        if let Some(mode) = obj.get_mut("mode") {
            normalize_audio_mix_mode_value(mode);
        }
        if let Some(pref_mode) = obj.get_mut("preferred_mode") {
            if !pref_mode.is_null() {
                normalize_audio_mix_mode_value(pref_mode);
            }
        }
    }
    serde_json::from_value(raw).map_err(|err| {
        ApiError::Json(redact_error_message(
            &format!("decode audio-mix preferences: {err}"),
            Some(join_bearer_token),
        ))
    })
}

#[allow(dead_code)]
fn build_http_error(resp: &HttpResponse) -> ApiError {
    build_http_error_redacted(resp, None)
}

fn build_http_error_redacted(resp: &HttpResponse, secret: Option<&str>) -> ApiError {
    if let Ok(envelope) = serde_json::from_slice::<ApiErrorEnvelope>(&resp.body) {
        return ApiError::Http {
            status: resp.status,
            code: envelope.error.code,
            message: redact_error_message(&envelope.error.message, secret),
        };
    }
    let fallback = String::from_utf8_lossy(&resp.body).trim().to_string();
    ApiError::Http {
        status: resp.status,
        code: "http_error".to_string(),
        message: if fallback.is_empty() {
            format!("HTTP status {}", resp.status)
        } else {
            redact_error_message(&fallback, secret)
        },
    }
}

/// Strips URL userinfo, query strings, fragments, and JWT-shaped tokens for
/// safe `fmt::Debug` output.
pub(crate) fn redact_url_for_debug(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    let without_qf = trimmed
        .split_once(['?', '#'])
        .map(|(head, _)| head)
        .unwrap_or(trimmed);
    let cleaned = if let Some(scheme_idx) = without_qf.find("://") {
        let after_scheme = scheme_idx + 3;
        let auth_end = without_qf[after_scheme..]
            .find('/')
            .map(|off| after_scheme + off)
            .unwrap_or(without_qf.len());
        let authority = &without_qf[after_scheme..auth_end];
        let host = authority
            .rsplit_once('@')
            .map(|(_, h)| h)
            .unwrap_or(authority);
        let safe_path = redact_error_message(&without_qf[auth_end..], None);
        format!("{}{}{}", &without_qf[..after_scheme], host, safe_path)
    } else {
        redact_error_message(without_qf, None)
    };
    cleaned
}

/// Redacts any echoed bearer token, `Bearer <token>` header fragment, or
/// JWT-shaped three-segment base64url token from HTTP error strings.
fn redact_error_message(input: &str, secret: Option<&str>) -> String {
    let mut out = if let Some(tok) = secret.map(str::trim).filter(|s| !s.is_empty()) {
        input.replace(tok, "[REDACTED]")
    } else {
        input.to_string()
    };
    out = redact_bearer_fragments(&out);
    redact_jwt_shaped_tokens(&out)
}

fn redact_bearer_fragments(input: &str) -> String {
    let bytes = input.as_bytes();
    let lower = input.to_ascii_lowercase();
    let mut out = String::with_capacity(input.len());
    let mut i = 0;
    while i < bytes.len() {
        if lower[i..].starts_with("bearer ") {
            let after = i + 7;
            let end = bytes[after..]
                .iter()
                .position(|b| b.is_ascii_whitespace() || matches!(b, b',' | b';' | b'"' | b'\''))
                .map(|off| after + off)
                .unwrap_or(bytes.len());
            if end > after {
                out.push_str(&input[i..after]);
                out.push_str("[REDACTED]");
                i = end;
                continue;
            }
        }
        let Some(ch) = input[i..].chars().next() else {
            break;
        };
        out.push(ch);
        i += ch.len_utf8();
    }
    out
}

fn is_b64url_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_')
}

fn redact_jwt_shaped_tokens(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = String::with_capacity(input.len());
    let mut i = 0;
    while i < bytes.len() {
        if is_b64url_byte(bytes[i]) {
            let mut j = i;
            while j < bytes.len() && (is_b64url_byte(bytes[j]) || bytes[j] == b'.') {
                j += 1;
            }
            let candidate = &input[i..j];
            let mut parts = candidate.split('.');
            let is_jwt = matches!(
                (parts.next(), parts.next(), parts.next(), parts.next()),
                (Some(a), Some(b), Some(c), None)
                    if a.len() >= 4
                        && b.len() >= 4
                        && c.len() >= 4
                        && a.bytes().all(is_b64url_byte)
                        && b.bytes().all(is_b64url_byte)
                        && c.bytes().all(is_b64url_byte)
            );
            if is_jwt {
                out.push_str("[REDACTED]");
            } else {
                out.push_str(candidate);
            }
            i = j;
            continue;
        }
        let Some(ch) = input[i..].chars().next() else {
            break;
        };
        out.push(ch);
        i += ch.len_utf8();
    }
    out
}

fn has_ctl_or_whitespace(s: &str) -> bool {
    s.chars()
        .any(|c| c.is_ascii_control() || c.is_ascii_whitespace())
}

fn has_ctl_char(s: &str) -> bool {
    s.chars().any(|c| c.is_ascii_control())
}

fn build_bearer_header(raw_token: &str) -> Result<String, ApiError> {
    let trimmed = raw_token.trim();
    if trimmed.is_empty() || has_ctl_or_whitespace(trimmed) {
        return Err(ApiError::InvalidArgument(
            "missing or malformed bearer token".to_string(),
        ));
    }
    Ok(format!("Bearer {trimmed}"))
}

fn is_valid_http_token(s: &str) -> bool {
    !s.is_empty()
        && s.bytes().all(|b| {
            b.is_ascii_alphanumeric()
                || matches!(
                    b,
                    b'!' | b'#'
                        | b'$'
                        | b'%'
                        | b'&'
                        | b'\''
                        | b'*'
                        | b'+'
                        | b'-'
                        | b'.'
                        | b'^'
                        | b'_'
                        | b'`'
                        | b'|'
                        | b'~'
                )
        })
}

fn normalize_base_url(base_url: &str) -> Result<String, ApiError> {
    let trimmed = base_url.trim().trim_end_matches('/');
    if trimmed.is_empty() {
        return Err(ApiError::InvalidBaseUrl(
            "URL must not be empty".to_string(),
        ));
    }
    if has_ctl_or_whitespace(trimmed) {
        return Err(ApiError::InvalidBaseUrl(
            "URL must not contain whitespace or control characters".to_string(),
        ));
    }
    if trimmed.contains(['?', '#']) {
        return Err(ApiError::InvalidBaseUrl(
            "base URL must not contain query string or fragment".to_string(),
        ));
    }
    let (scheme, _) = trimmed.split_once("://").ok_or_else(|| {
        ApiError::InvalidBaseUrl("missing http:// or https:// scheme".to_string())
    })?;
    if !scheme.eq_ignore_ascii_case("http") && !scheme.eq_ignore_ascii_case("https") {
        return Err(ApiError::InvalidBaseUrl(format!(
            "unsupported scheme '{scheme}'"
        )));
    }
    // Validate authority syntax early (allow both http:// and https://).
    let rest = &trimmed[scheme.len() + 3..];
    let authority = rest.split('/').next().unwrap_or("");
    if authority.is_empty() || authority.contains(['\\', '@']) {
        return Err(ApiError::InvalidBaseUrl(format!(
            "invalid authority in '{trimmed}'"
        )));
    }
    Ok(trimmed.to_string())
}

fn percent_encode_path_segment(segment: &str) -> String {
    let mut out = String::with_capacity(segment.len());
    for byte in segment.bytes() {
        let is_unreserved =
            byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.' | b'~');
        if is_unreserved {
            out.push(byte as char);
        } else {
            out.push('%');
            out.push(hex_upper(byte >> 4));
            out.push(hex_upper(byte & 0x0f));
        }
    }
    out
}

fn hex_upper(nibble: u8) -> char {
    const HEX: [char; 16] = [
        '0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'A', 'B', 'C', 'D', 'E', 'F',
    ];
    HEX[usize::from(nibble & 0x0f)]
}

#[derive(Debug, PartialEq, Eq)]
struct ParsedUrl {
    host: String,
    port: u16,
    is_ipv6: bool,
    path_and_query: String,
}

impl ParsedUrl {
    fn parse(url: &str) -> Result<Self, ApiError> {
        if has_ctl_or_whitespace(url) {
            return Err(ApiError::InvalidBaseUrl(
                "URL must not contain whitespace or control characters".to_string(),
            ));
        }
        if url.contains('#') {
            return Err(ApiError::InvalidBaseUrl(
                "URL must not contain fragment".to_string(),
            ));
        }
        let (scheme, rest) = url
            .split_once("://")
            .ok_or_else(|| ApiError::InvalidBaseUrl(format!("missing scheme in '{url}'")))?;
        if !scheme.eq_ignore_ascii_case("http") {
            return Err(ApiError::UnsupportedScheme(scheme.to_string()));
        }
        let (authority, path_and_query) = match rest.find(['/', '?']) {
            Some(idx) => {
                let path = &rest[idx..];
                let normalized = if path.starts_with('?') {
                    format!("/{path}")
                } else {
                    path.to_string()
                };
                (&rest[..idx], normalized)
            }
            None => (rest, "/".to_string()),
        };
        if authority.is_empty() || authority.contains(['\\', '@']) {
            return Err(ApiError::InvalidBaseUrl(format!(
                "invalid authority in '{url}'"
            )));
        }

        let (host, port, is_ipv6) = if let Some(after_open) = authority.strip_prefix('[') {
            let (addr, tail) = after_open.split_once(']').ok_or_else(|| {
                ApiError::InvalidBaseUrl(format!("unclosed IPv6 host in '{url}'"))
            })?;
            let port = if tail.is_empty() {
                80
            } else if let Some(port_str) = tail.strip_prefix(':') {
                port_str
                    .parse::<u16>()
                    .map_err(|_| ApiError::InvalidBaseUrl(format!("invalid port '{port_str}'")))?
            } else {
                return Err(ApiError::InvalidBaseUrl(format!(
                    "unexpected authority suffix '{tail}'"
                )));
            };
            (addr.to_string(), port, true)
        } else if let Some((h, port_str)) = authority.rsplit_once(':') {
            let port = port_str
                .parse::<u16>()
                .map_err(|_| ApiError::InvalidBaseUrl(format!("invalid port '{port_str}'")))?;
            (h.to_string(), port, false)
        } else {
            (authority.to_string(), 80, false)
        };

        if host.is_empty() {
            return Err(ApiError::InvalidBaseUrl(format!("empty host in '{url}'")));
        }

        Ok(Self {
            host,
            port,
            is_ipv6,
            path_and_query,
        })
    }

    fn connect_host(&self) -> String {
        if self.is_ipv6 {
            format!("[{}]", self.host)
        } else {
            self.host.clone()
        }
    }

    fn host_header(&self) -> String {
        let base = self.connect_host();
        if self.port == 80 {
            base
        } else {
            format!("{base}:{}", self.port)
        }
    }
}

#[cfg(test)]
fn parse_http_response(raw: &[u8]) -> Result<HttpResponse, ApiError> {
    parse_http_response_with_limit(raw, MAX_RESPONSE_BYTES)
}

#[cfg(test)]
fn parse_http_response_with_limit(raw: &[u8], max_bytes: usize) -> Result<HttpResponse, ApiError> {
    let header_end = raw
        .windows(4)
        .position(|w| w == b"\r\n\r\n")
        .ok_or_else(|| ApiError::Transport("malformed HTTP response headers".to_string()))?;
    let header_text = std::str::from_utf8(&raw[..header_end])
        .map_err(|_| ApiError::Transport("non-UTF-8 HTTP response headers".to_string()))?;

    let mut lines = header_text.split("\r\n");
    let status_line = lines
        .next()
        .ok_or_else(|| ApiError::Transport("missing HTTP status line".to_string()))?;
    let mut parts = status_line.split_whitespace();
    let proto = parts
        .next()
        .ok_or_else(|| ApiError::Transport(format!("invalid HTTP status line: {status_line}")))?;
    if proto != "HTTP/1.0" && proto != "HTTP/1.1" {
        return Err(ApiError::Transport(format!(
            "unsupported HTTP protocol version in status line: {status_line}"
        )));
    }
    let status = parts
        .next()
        .and_then(|s| s.parse::<u16>().ok())
        .filter(|code| (100..=599).contains(code))
        .ok_or_else(|| ApiError::Transport(format!("invalid HTTP status line: {status_line}")))?;

    let mut is_chunked = false;
    let mut content_length: Option<usize> = None;
    let mut headers = Vec::new();
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            let key = k.trim();
            let val = v.trim();
            headers.push((key.to_string(), val.to_string()));
            if key.eq_ignore_ascii_case("transfer-encoding")
                && val.to_ascii_lowercase().contains("chunked")
            {
                is_chunked = true;
            } else if key.eq_ignore_ascii_case("content-length") {
                if val.is_empty() || !val.bytes().all(|b| b.is_ascii_digit()) {
                    return Err(ApiError::Transport(format!(
                        "invalid Content-Length header: '{val}'"
                    )));
                }
                let parsed = val.parse::<usize>().map_err(|_| {
                    ApiError::Transport(format!("invalid Content-Length header: '{val}'"))
                })?;
                if let Some(prev) = content_length {
                    if prev != parsed {
                        return Err(ApiError::Transport(
                            "conflicting Content-Length headers".to_string(),
                        ));
                    }
                }
                content_length = Some(parsed);
            }
        }
    }

    let body_slice = &raw[header_end + 4..];
    let body = if matches!(status, 204 | 304) {
        Vec::new()
    } else if is_chunked {
        decode_chunked_body_with_limit(body_slice, max_bytes)?
    } else if let Some(expected_len) = content_length {
        if expected_len > max_bytes {
            return Err(ApiError::Transport(format!(
                "Content-Length exceeded {max_bytes} byte safety limit"
            )));
        }
        if body_slice.len() < expected_len {
            return Err(ApiError::Transport(format!(
                "truncated HTTP response body: expected {expected_len} bytes, got {}",
                body_slice.len()
            )));
        }
        body_slice[..expected_len].to_vec()
    } else {
        if body_slice.len() > max_bytes {
            return Err(ApiError::Transport(format!(
                "response body exceeded {max_bytes} byte safety limit"
            )));
        }
        body_slice.to_vec()
    };

    Ok(HttpResponse {
        status,
        headers,
        body,
    })
}

#[cfg(test)]
fn decode_chunked_body(input: &[u8]) -> Result<Vec<u8>, ApiError> {
    decode_chunked_body_with_limit(input, MAX_RESPONSE_BYTES)
}

#[cfg(test)]
fn decode_chunked_body_with_limit(input: &[u8], max_bytes: usize) -> Result<Vec<u8>, ApiError> {
    let mut out = Vec::new();
    let mut pos = 0;
    loop {
        if pos >= input.len() {
            return Err(ApiError::Transport(
                "unexpected EOF before terminating zero chunk".to_string(),
            ));
        }
        let Some(rel_end) = input[pos..].windows(2).position(|w| w == b"\r\n") else {
            return Err(ApiError::Transport("truncated chunk size line".to_string()));
        };
        let size_line = std::str::from_utf8(&input[pos..pos + rel_end])
            .map_err(|_| ApiError::Transport("invalid UTF-8 chunk size".to_string()))?;
        let hex = size_line.split(';').next().unwrap_or(size_line).trim();
        if hex.is_empty() || !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(ApiError::Transport(format!("invalid chunk size '{hex}'")));
        }
        let size = usize::from_str_radix(hex, 16)
            .map_err(|_| ApiError::Transport(format!("invalid chunk size '{hex}'")))?;
        pos += rel_end + 2;
        if size == 0 {
            let rest = &input[pos..];
            if rest.starts_with(b"\r\n") || rest.ends_with(b"\r\n\r\n") {
                return Ok(out);
            }
            return Err(ApiError::Transport(
                "missing trailing CRLF after terminating zero chunk".to_string(),
            ));
        }
        let chunk_end = pos
            .checked_add(size)
            .ok_or_else(|| ApiError::Transport("chunk size overflow".to_string()))?;
        let next_pos = chunk_end
            .checked_add(2)
            .ok_or_else(|| ApiError::Transport("chunk size overflow".to_string()))?;
        if next_pos > input.len() {
            return Err(ApiError::Transport("truncated chunk payload".to_string()));
        }
        if out.len().saturating_add(size) > max_bytes {
            return Err(ApiError::Transport(format!(
                "chunked response exceeded {max_bytes} byte safety limit"
            )));
        }
        out.extend_from_slice(&input[pos..chunk_end]);
        if input.get(chunk_end..next_pos) != Some(b"\r\n") {
            return Err(ApiError::Transport(
                "missing trailing CRLF after chunk payload".to_string(),
            ));
        }
        pos = next_pos;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::BufRead;
    use std::net::TcpListener;
    use std::sync::Mutex;
    use std::thread;

    struct MockTransport {
        requests: Mutex<Vec<HttpRequest>>,
        responses: Mutex<Vec<HttpResponse>>,
    }

    impl MockTransport {
        fn with_responses(responses: Vec<HttpResponse>) -> Self {
            Self {
                requests: Mutex::new(Vec::new()),
                responses: Mutex::new(responses),
            }
        }

        fn recorded(&self) -> Vec<HttpRequest> {
            self.requests.lock().unwrap().clone()
        }
    }

    impl HttpTransport for MockTransport {
        fn send(&self, request: &HttpRequest) -> Result<HttpResponse, ApiError> {
            self.requests.lock().unwrap().push(request.clone());
            let mut list = self.responses.lock().unwrap();
            if list.is_empty() {
                return Err(ApiError::Transport("no mock response queued".to_string()));
            }
            Ok(list.remove(0))
        }
    }

    fn json_response(status: u16, json: &str) -> HttpResponse {
        HttpResponse {
            status,
            headers: vec![("Content-Type".to_string(), "application/json".to_string())],
            body: json.as_bytes().to_vec(),
        }
    }

    #[test]
    fn api_client_calls_all_control_plane_endpoints() {
        let mock = Arc::new(MockTransport::with_responses(vec![
            json_response(200, r#"{"status":"ok"}"#),
            json_response(
                200,
                r#"{"name":"Mumbo","version":"0.1.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root","channel_count":1,"mcp_endpoint":"/mcp"}"#,
            ),
            json_response(
                200,
                r#"{"channels":[{"id":"root","parent_id":null,"name":"Root","description":"","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-12-24T00:00:00Z"}]}"#,
            ),
            json_response(
                201,
                r#"{"id":"gen","parent_id":"root","name":"General","description":"Talk","position":1,"max_users":0,"room_name":"mumbo-gen","created_at":"2026-12-24T00:00:00Z"}"#,
            ),
            json_response(
                200,
                r#"{"url":"ws://127.0.0.1:7880","token":"jwt","channel_id":"gen","room_name":"mumbo-gen","identity":"alice","display_name":"Alice","expires_at":"2026-12-25T00:00:00Z"}"#,
            ),
            json_response(
                200,
                r#"{"participants":[{"identity":"alice","display_name":"Alice","channel_id":"gen","room_name":"mumbo-gen","is_muted":false,"joined_at":"2026-12-24T00:00:00Z"}]}"#,
            ),
            HttpResponse {
                status: 204,
                headers: Vec::new(),
                body: Vec::new(),
            },
        ]));

        let client =
            MumboApiClient::with_transport("http://127.0.0.1:8080/", mock.clone()).expect("client");
        assert_eq!(client.base_url(), "http://127.0.0.1:8080");

        assert_eq!(client.health().unwrap().status, "ok");
        assert_eq!(
            client.server_info().unwrap().mcp_endpoint.as_deref(),
            Some("/mcp")
        );
        assert_eq!(client.list_channels().unwrap().len(), 1);
        let created = client
            .create_channel(&CreateChannelRequest {
                parent_id: "root".to_string(),
                name: "General".to_string(),
                description: "Talk".to_string(),
                position: 1,
                max_users: 0,
                temporary: false,
                password: None,
                allow_screen_share: false,
                allow_video: false,
                e2ee_enabled: false,
                e2ee_mode: "none".to_string(),
            })
            .unwrap();
        assert_eq!(created.id, "gen");

        let token = client
            .request_join_token(
                "gen",
                &JoinTokenRequest {
                    identity: "alice".to_string(),
                    display_name: "Alice".to_string(),
                    metadata: String::new(),
                    password: None,
                    passphrase: None,
                    preferred_audio_mix_mode: None,
                },
                None,
            )
            .unwrap();
        assert_eq!(token.room_name, "mumbo-gen");

        let presence = client.list_presence().unwrap();
        assert_eq!(presence.len(), 1);
        assert_eq!(presence[0].identity, "alice");

        client.delete_channel("team room/1").unwrap();

        let recorded = mock.recorded();
        assert_eq!(recorded.len(), 7);
        assert_eq!(recorded[6].method, "DELETE");
        assert_eq!(
            recorded[6].url,
            "http://127.0.0.1:8080/api/v1/channels/team%20room%2F1"
        );
    }

    #[test]
    fn api_client_parses_structured_error_envelope() {
        let mock = Arc::new(MockTransport::with_responses(vec![json_response(
            409,
            r#"{"error":{"code":"channel_exists","message":"duplicate sibling name"}}"#,
        )]));
        let client = MumboApiClient::with_transport("http://127.0.0.1:8080", mock).unwrap();
        let err = client
            .create_channel(&CreateChannelRequest {
                parent_id: "root".to_string(),
                name: "General".to_string(),
                description: String::new(),
                position: 0,
                max_users: 0,
                temporary: false,
                password: None,
                allow_screen_share: false,
                allow_video: false,
                e2ee_enabled: false,
                e2ee_mode: "none".to_string(),
            })
            .expect_err("should fail");
        assert_eq!(
            err,
            ApiError::Http {
                status: 409,
                code: "channel_exists".to_string(),
                message: "duplicate sibling name".to_string(),
            }
        );
    }

    #[test]
    fn std_http_transport_talks_to_loopback_server_and_rejects_https() {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind loopback");
        let addr = listener.local_addr().expect("local addr");

        let server = thread::spawn(move || {
            let (mut stream, _) = listener.accept().expect("accept");
            let mut reader = std::io::BufReader::new(stream.try_clone().unwrap());
            let mut line = String::new();
            reader.read_line(&mut line).unwrap();
            assert!(line.starts_with("GET /healthz HTTP/1.1"));
            let body = r#"{"status":"ok"}"#;
            let resp = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n{:x}\r\n{body}\r\n0\r\n\r\n",
                body.len()
            );
            stream.write_all(resp.as_bytes()).unwrap();
            stream.flush().unwrap();
        });

        let client = MumboApiClient::new(&format!("http://{addr}")).unwrap();
        assert_eq!(client.health().unwrap().status, "ok");
        server.join().unwrap();

        let https_client = MumboApiClient::new("https://mumbo.example.com").unwrap();
        assert!(matches!(
            https_client.health(),
            Err(ApiError::UnsupportedScheme(ref s)) if s == "https"
        ));
    }

    #[test]
    fn parses_ipv6_urls_and_rejects_bad_base_urls() {
        let parsed = ParsedUrl::parse("http://[::1]:8080/api/v1/channels").unwrap();
        assert_eq!(parsed.host, "::1");
        assert_eq!(parsed.port, 8080);
        assert_eq!(parsed.host_header(), "[::1]:8080");
        assert_eq!(parsed.path_and_query, "/api/v1/channels");

        assert!(MumboApiClient::new("").is_err());
        assert!(MumboApiClient::new("ftp://localhost:21").is_err());
        assert!(MumboApiClient::new("http://127.0.0.1:8080/x\r\nX-Evil: 1").is_err());
        assert!(MumboApiClient::new("http://127.0.0.1:8080/api?foo=1").is_err());
        assert!(MumboApiClient::new("http://127.0.0.1:8080/#frag").is_err());
        assert!(MumboApiClient::new("http://127.0.0.1:8080 with space").is_err());
        assert!(ParsedUrl::parse("http://127.0.0.1:8080/a\r\nInjected: 1").is_err());
        assert!(ParsedUrl::parse("http://127.0.0.1:8080/a#frag").is_err());
        assert!(StdHttpTransport::default()
            .send(&HttpRequest::new(
                "GET\r\nX-Evil: 1",
                "http://127.0.0.1:8080/healthz",
                None,
            ))
            .is_err());
    }

    #[test]
    fn validates_http_status_content_length_and_chunked_framing() {
        // Invalid status line / protocol / code.
        assert!(parse_http_response(b"FOO 200 OK\r\n\r\n").is_err());
        assert!(parse_http_response(b"HTTP/1.foo 200 OK\r\n\r\n").is_err());
        assert!(parse_http_response(b"HTTP/1.1 999 BAD\r\n\r\n").is_err());

        // Exact Content-Length (including 0) succeeds; truncated, signed, and conflicting fail.
        let empty = parse_http_response(b"HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n")
            .expect("zero content length");
        assert!(empty.body.is_empty());
        let ok = parse_http_response(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}extra")
            .expect("exact content length");
        assert_eq!(ok.body, b"{}");
        assert!(parse_http_response(b"HTTP/1.1 200 OK\r\nContent-Length: +2\r\n\r\n{}").is_err());
        assert!(parse_http_response(b"HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\n{}").is_err());
        assert!(parse_http_response(
            b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nContent-Length: 3\r\n\r\n{}"
        )
        .is_err());

        // Strict chunked framing checks (including chunk extensions and signed sizes).
        let chunked_ok = parse_http_response(
            b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\n{}\r\n0\r\n\r\n",
        )
        .expect("valid chunked");
        assert_eq!(chunked_ok.body, b"{}");
        let chunked_ext = parse_http_response(
            b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2;ext=1\r\n{}\r\n0\r\n\r\n",
        )
        .expect("valid chunked with extension");
        assert_eq!(chunked_ext.body, b"{}");
        assert!(parse_http_response(
            b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n+2\r\n{}\r\n0\r\n\r\n"
        )
        .is_err());
        assert!(parse_http_response(
            b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\n{}\r\n"
        )
        .is_err());
        assert!(parse_http_response(
            b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\n{}0\r\n\r\n"
        )
        .is_err());
        assert!(parse_http_response(
            b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\n{}\r\n0\r\n"
        )
        .is_err());

        // Integer overflow on chunk_end + 2 must return Err rather than panic.
        let size_line_max = format!("{:x}\r\n", usize::MAX);
        let pos_after_max = size_line_max.len();
        for delta in [0usize, 1usize] {
            let evil_size = usize::MAX - pos_after_max - delta;
            let evil = format!("{evil_size:x}\r\n");
            let err = decode_chunked_body(evil.as_bytes()).expect_err("must reject overflow");
            assert!(matches!(err, ApiError::Transport(_)));
        }
    }

    struct ScriptedSseTransport {
        seen_ids: Mutex<Vec<Option<String>>>,
        responses: Mutex<Vec<Result<SseStreamResponse, ApiError>>>,
    }

    impl ScriptedSseTransport {
        fn new(responses: Vec<Result<SseStreamResponse, ApiError>>) -> Self {
            Self {
                seen_ids: Mutex::new(Vec::new()),
                responses: Mutex::new(responses),
            }
        }

        fn seen_ids(&self) -> Vec<Option<String>> {
            self.seen_ids.lock().unwrap().clone()
        }
    }

    impl SseTransport for ScriptedSseTransport {
        fn open_events_stream(
            &self,
            url: &str,
            last_event_id: Option<&str>,
        ) -> Result<SseStreamResponse, ApiError> {
            assert!(url.ends_with("/api/v1/events"));
            self.seen_ids
                .lock()
                .unwrap()
                .push(last_event_id.map(str::to_string));
            self.responses.lock().unwrap().remove(0)
        }
    }

    struct ChunkedMockReader {
        chunks: VecDeque<std::io::Result<Vec<u8>>>,
    }

    impl Read for ChunkedMockReader {
        fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
            match self.chunks.pop_front() {
                Some(Ok(data)) => {
                    let n = data.len().min(buf.len());
                    buf[..n].copy_from_slice(&data[..n]);
                    if n < data.len() {
                        self.chunks.push_front(Ok(data[n..].to_vec()));
                    }
                    Ok(n)
                }
                Some(Err(err)) => Err(err),
                None => Ok(0),
            }
        }
    }

    #[test]
    fn sse_parser_handles_fragmented_chunks_crlf_comments_and_multiline_data() {
        let mut parser = SseParser::new();
        let parts = [
            b": connec" as &[u8],
            b"ted\r",
            b"\n",
            b"id: 7\r\nevent: channel_cre",
            b"ated\r\ndata: {\"type\":\"channel_created\",",
            b"\r",
            b"\ndata: \"channel\":{\"id\":\"gen\",\"parent_id\":\"root\",\"name\":\"General\",\"room_name\":\"mumbo-gen\"}}\n\n",
            b": keepalive\n\n",
            b"id: bad\0id\nevent: presence_updated\ndata: {not-json}\n\n",
        ];

        let mut all_frames = Vec::new();
        for part in parts {
            all_frames.extend(parser.push(part).expect("push"));
        }
        assert!(parser.finish().expect("finish").is_none());

        assert_eq!(all_frames.len(), 2);
        assert_eq!(all_frames[0].id.as_deref(), Some("7"));
        assert_eq!(all_frames[0].event.as_deref(), Some("channel_created"));
        assert!(decode_sse_frame(&all_frames[0]).is_some());

        // NUL in `id:` is ignored per SSE spec; invalid JSON returns None cleanly.
        assert_eq!(all_frames[1].id.as_deref(), Some("7"));
        assert!(decode_sse_frame(&all_frames[1]).is_none());
    }

    #[test]
    fn sse_event_reader_decodes_all_public_events_and_tracks_numeric_last_event_id() {
        let raw = concat!(
            ": connected\n\n",
            "id: 10\nevent: channel_created\ndata: {\"id\":10,\"type\":\"channel_created\",\"channel\":{\"id\":\"gen\",\"parent_id\":\"root\",\"name\":\"General\",\"room_name\":\"mumbo-gen\",\"e2ee_enabled\":true,\"e2ee_mode\":\"aes-gcm\",\"allow_screen_share\":false,\"allow_video\":true}}\n\n",
            "id: 11\nevent: channel_updated\ndata: {\"id\":11,\"type\":\"channel_updated\",\"channel\":{\"id\":\"gen\",\"parent_id\":\"root\",\"name\":\"General 2\",\"room_name\":\"mumbo-gen\"}}\n\n",
            "id: not-a-number\nevent: channel_deleted\ndata: {\"type\":\"channel_deleted\",\"channel_id\":\"old\"}\n\n",
            "id: 12\nevent: presence_updated\ndata: {\"id\":12,\"type\":\"presence_updated\",\"channel_id\":\"gen\",\"room_name\":\"mumbo-gen\",\"identity\":\"alice\",\"action\":\"join\",\"participants\":[{\"identity\":\"alice\",\"display_name\":\"Alice\",\"channel_id\":\"gen\",\"room_name\":\"mumbo-gen\",\"is_muted\":false,\"joined_at\":\"2026-12-24T00:00:00Z\"}]}\n\n",
            "event: lag\ndata: {\"reason\":\"replay_gap\",\"after_id\":5}\n\n",
            "id: 13\nevent: unknown_event\ndata: {\"foo\":\"bar\"}\n\n",
            "id: 14\nevent: presence_updated\ndata: {broken json\n\n",
        );

        let reader = ChunkedMockReader {
            chunks: raw.as_bytes().chunks(13).map(|c| Ok(c.to_vec())).collect(),
        };
        let transport = ScriptedSseTransport::new(vec![Ok(SseStreamResponse {
            status: 200,
            reader: Box::new(reader),
        })]);

        let client = MumboApiClient::new("http://127.0.0.1:8080").unwrap();
        let mut events = client
            .open_events_stream_with(&transport, Some("9"))
            .expect("open stream");

        assert!(matches!(
            events.next_event().unwrap(),
            Some(DecodedSseEvent::ChannelCreated { channel, capabilities, .. })
            if channel.id == "gen" && capabilities.e2ee_enabled && !capabilities.allow_screen_share
        ));
        assert_eq!(events.last_event_id(), Some("10"));

        assert!(matches!(
            events.next_event().unwrap(),
            Some(DecodedSseEvent::ChannelUpdated { channel, .. }) if channel.name == "General 2"
        ));
        assert_eq!(events.last_event_id(), Some("11"));

        // Non-numeric ID must not overwrite the numeric Last-Event-ID cursor.
        assert!(matches!(
            events.next_event().unwrap(),
            Some(DecodedSseEvent::ChannelDeleted { channel_id }) if channel_id == "old"
        ));
        assert_eq!(events.last_event_id(), Some("11"));

        assert!(matches!(
            events.next_event().unwrap(),
            Some(DecodedSseEvent::PresenceUpdated { participants, .. })
            if participants.len() == 1 && participants[0].identity == "alice"
        ));
        assert_eq!(events.last_event_id(), Some("12"));

        assert!(matches!(
            events.next_event().unwrap(),
            Some(DecodedSseEvent::Lag { reason, after_id: Some(5), .. }) if reason == "replay_gap"
        ));

        // Unknown event and broken JSON are skipped until EOF.
        assert_eq!(events.next_event().unwrap(), None);
        assert_eq!(events.last_event_id(), Some("14"));
        assert_eq!(transport.seen_ids(), vec![Some("9".to_string())]);
    }

    #[test]
    fn sse_event_reader_surfaces_disconnect_error_and_invalid_last_event_id() {
        let mid_stream = ChunkedMockReader {
            chunks: VecDeque::from(vec![
                Ok(b"id: 42\nevent: channel_deleted\ndata: {\"type\":\"channel_deleted\",\"channel_id\":\"c1\"}\n\n".to_vec()),
                Err(std::io::Error::new(
                    std::io::ErrorKind::ConnectionReset,
                    "reset",
                )),
            ]),
        };
        let transport = ScriptedSseTransport::new(vec![
            Ok(SseStreamResponse {
                status: 200,
                reader: Box::new(mid_stream),
            }),
            Ok(SseStreamResponse {
                status: 400,
                reader: Box::new(Cursor::new(
                    br#"{"error":{"code":"invalid_last_event_id","message":"bad id"}}"#.to_vec(),
                )),
            }),
        ]);

        let client = MumboApiClient::new("http://127.0.0.1:8080").unwrap();
        let mut reader = client
            .open_events_stream_with(&transport, None)
            .expect("open");
        assert!(matches!(
            reader.next_event().unwrap(),
            Some(DecodedSseEvent::ChannelDeleted { channel_id }) if channel_id == "c1"
        ));
        assert_eq!(reader.last_event_id(), Some("42"));
        assert!(matches!(reader.next_event(), Err(ApiError::Transport(_))));

        // Reconnect rejects invalid_last_event_id -> helper instructs cursor reset.
        let err = client
            .open_events_stream_with(&transport, reader.last_event_id())
            .err()
            .expect("expected 400");
        assert!(should_clear_last_event_id(&err));
        assert_eq!(transport.seen_ids(), vec![None, Some("42".to_string())]);
    }

    #[test]
    fn std_sse_transport_streams_chunked_loopback_and_sends_last_event_id() {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind loopback");
        let addr = listener.local_addr().expect("local addr");

        let server = thread::spawn(move || {
            let (mut stream, _) = listener.accept().expect("accept");
            let mut reader = std::io::BufReader::new(stream.try_clone().unwrap());
            let mut req = String::new();
            loop {
                let mut line = String::new();
                reader.read_line(&mut line).unwrap();
                if line == "\r\n" || line.is_empty() {
                    break;
                }
                req.push_str(&line);
            }
            assert!(req.starts_with("GET /api/v1/events HTTP/1.1\r\n"));
            assert!(req.contains("Last-Event-ID: 55\r\n"));
            assert!(req.contains("Accept: text/event-stream\r\n"));

            let frame1 = ": connected\n\n";
            let frame2 = "id: 56\nevent: channel_created\ndata: {\"id\":56,\"type\":\"channel_created\",\"channel\":{\"id\":\"voice\",\"parent_id\":\"root\",\"name\":\"Voice\",\"room_name\":\"mumbo-voice\"}}\n\n";
            let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n";
            stream.write_all(head.as_bytes()).unwrap();
            stream
                .write_all(format!("{:x}\r\n{frame1}\r\n", frame1.len()).as_bytes())
                .unwrap();
            stream.flush().unwrap();
            stream
                .write_all(format!("{:x}\r\n{frame2}\r\n0\r\n\r\n", frame2.len()).as_bytes())
                .unwrap();
            stream.flush().unwrap();
        });

        let client = MumboApiClient::new(&format!("http://{addr}")).unwrap();
        let transport = StdSseTransport::new(Duration::from_secs(3), Duration::from_secs(3));
        let mut events = client
            .open_events_stream_with(&transport, Some("55"))
            .expect("open loopback sse");

        match events.next_event().expect("read event") {
            Some(DecodedSseEvent::ChannelCreated { channel, .. }) => {
                assert_eq!(channel.id, "voice");
                assert_eq!(channel.name, "Voice");
            }
            other => panic!("unexpected event: {other:?}"),
        }
        assert_eq!(events.last_event_id(), Some("56"));
        assert_eq!(events.next_event().expect("eof"), None);
        server.join().unwrap();

        // Reject CRLF injection in Last-Event-ID without echoing the header value.
        let err = transport
            .open_events_stream(
                &format!("http://{addr}/api/v1/events"),
                Some("1\r\nX-Evil: 1"),
            )
            .err()
            .expect("must reject header injection");
        assert!(matches!(err, ApiError::InvalidArgument(_)));
        assert!(!err.to_string().contains("X-Evil"));
    }

    #[test]
    fn sse_event_reader_does_not_advance_cursor_on_truncated_eof_frame() {
        let raw_truncated = concat!(
            "id: 10\nevent: channel_deleted\ndata: {\"type\":\"channel_deleted\",\"channel_id\":\"c1\"}\n\n",
            "id: 99\nevent: channel_created\ndata: {\"type\":\"channel_created\",\"channel\":{\"id\":\"cut"
        );
        let mut reader = SseEventReader::from_reader(
            Box::new(Cursor::new(raw_truncated.as_bytes().to_vec())),
            None,
        );
        assert!(matches!(
            reader.next_event().unwrap(),
            Some(DecodedSseEvent::ChannelDeleted { channel_id }) if channel_id == "c1"
        ));
        assert_eq!(reader.last_event_id(), Some("10"));
        assert_eq!(reader.next_event().unwrap(), None);
        // Truncated frame at EOF without blank terminator must NOT advance cursor to 99.
        assert_eq!(reader.last_event_id(), Some("10"));

        // Complete valid JSON frame at EOF still decodes and advances cursor.
        let raw_valid_eof = concat!(
            "id: 10\nevent: channel_deleted\ndata: {\"type\":\"channel_deleted\",\"channel_id\":\"c1\"}\n\n",
            "id: 11\nevent: channel_deleted\ndata: {\"type\":\"channel_deleted\",\"channel_id\":\"c2\"}"
        );
        let mut reader2 = SseEventReader::from_reader(
            Box::new(Cursor::new(raw_valid_eof.as_bytes().to_vec())),
            None,
        );
        assert!(reader2.next_event().unwrap().is_some());
        assert!(matches!(
            reader2.next_event().unwrap(),
            Some(DecodedSseEvent::ChannelDeleted { channel_id }) if channel_id == "c2"
        ));
        assert_eq!(reader2.last_event_id(), Some("11"));
        assert_eq!(reader2.next_event().unwrap(), None);
    }

    #[test]
    fn attachment_upload_download_etag_304_and_errors() {
        let att_id = "att_0123456789abcdef0123456789abcdef";
        let png = [0x89u8, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A, 0x01];
        let mock = Arc::new(MockTransport::with_responses(vec![
            // 201 upload
            json_response(
                201,
                &format!(
                    r#"{{"id":"{att_id}","mime_type":"image/png","width":64,"height":64,"size_bytes":9,"url":"/api/v1/attachments/{att_id}?variant=original","thumb_url":"/api/v1/attachments/{att_id}?variant=thumb","created_at":"2026-12-25T00:00:00Z"}}"#
                ),
            ),
            // 200 download with ETag
            HttpResponse {
                status: 200,
                headers: vec![
                    ("Content-Type".to_string(), "image/png".to_string()),
                    ("ETag".to_string(), "\"abc123\"".to_string()),
                ],
                body: png.to_vec(),
            },
            // 304 Not Modified
            HttpResponse {
                status: 304,
                headers: vec![("ETag".to_string(), "\"abc123\"".to_string())],
                body: Vec::new(),
            },
            // 413 / 415 / 429 upload errors
            json_response(
                413,
                r#"{"error":{"code":"attachment_too_large","message":"exceeds 10 MiB"}}"#,
            ),
            json_response(
                415,
                r#"{"error":{"code":"unsupported_media_type","message":"svg rejected"}}"#,
            ),
            json_response(
                429,
                r#"{"error":{"code":"rate_limited","message":"too many uploads"}}"#,
            ),
            // 200 message with empty body + attachment_ids
            json_response(
                201,
                &format!(
                    r#"{{"message":{{"id":"m1","seq":1,"client_msg_id":"11111111-2222-4333-8444-555555555555","scope":"channel","channel_id":"root","sender_identity":"alice","sender_display_name":"Alice","body":"","format":"plain","attachment_ids":["{att_id}"],"created_at":"2026-12-25T00:00:00Z"}},"deduplicated":false}}"#
                ),
            ),
            // 200 list messages
            json_response(200, r#"{"messages":[],"has_more":false}"#),
        ]));

        let client = MumboApiClient::with_transport("http://127.0.0.1:8080", mock.clone()).unwrap();
        let uploaded = client
            .upload_attachment("secret-jwt", &png, "photo.png", "image/png", Some("root"))
            .expect("upload 201");
        assert_eq!(uploaded.id, att_id);

        match client
            .download_attachment("secret-jwt", att_id, AttachmentVariant::Thumb, None)
            .expect("download 200")
        {
            AttachmentDownloadResult::Data {
                bytes,
                mime_type,
                etag,
            } => {
                assert_eq!(bytes, png);
                assert_eq!(mime_type, "image/png");
                assert_eq!(etag.as_deref(), Some("\"abc123\""));
            }
            other => panic!("unexpected result: {other:?}"),
        }

        assert_eq!(
            client
                .download_attachment(
                    "secret-jwt",
                    att_id,
                    AttachmentVariant::Thumb,
                    Some("\"abc123\"")
                )
                .expect("download 304"),
            AttachmentDownloadResult::NotModified
        );

        for expected_status in [413u16, 415, 429] {
            let err = client
                .upload_attachment("secret-jwt", &png, "bad.png", "image/png", None)
                .expect_err("expected upload error");
            assert!(matches!(err, ApiError::Http { status, .. } if status == expected_status));
        }

        let sent = client
            .send_channel_message(
                "secret-jwt",
                "root",
                &CreateMessageRequest {
                    client_msg_id: "11111111-2222-4333-8444-555555555555".to_string(),
                    sender_identity: None,
                    sender_display_name: None,
                    body: String::new(),
                    format: crate::attachments::MessageFormat::Plain,
                    reply_to_id: None,
                    attachment_ids: vec![att_id.to_string()],
                    mention_identities: Vec::new(),
                    mention_all: false,
                },
            )
            .expect("send message");
        assert_eq!(sent.message.attachment_ids, vec![att_id.to_string()]);

        let list = client
            .list_channel_messages("root", Some("secret-jwt"), Some("10"), Some(25))
            .expect("list messages");
        assert!(!list.has_more);

        // Verify bearer token is redacted from invalid-token errors.
        let bad_tok_err = client
            .upload_attachment("super-secret\r\ntok", &png, "a.png", "image/png", None)
            .expect_err("must reject ctl token");
        assert!(!bad_tok_err.to_string().contains("super-secret"));

        // Verify recorded request headers and URLs.
        let recorded = mock.recorded();
        assert!(recorded[0]
            .headers
            .iter()
            .any(|(k, v)| k == "Authorization" && v == "Bearer secret-jwt"));
        assert!(recorded[0]
            .headers
            .iter()
            .any(|(k, v)| k == "Content-Type" && v.starts_with("multipart/form-data; boundary=")));
        assert!(recorded[1]
            .url
            .ends_with(&format!("/api/v1/attachments/{att_id}?variant=thumb")));
        assert!(recorded[2]
            .headers
            .iter()
            .any(|(k, v)| k == "If-None-Match" && v == "\"abc123\""));
        assert_eq!(
            recorded[7].url,
            "http://127.0.0.1:8080/api/v1/channels/root/messages?before=10&limit=25"
        );
    }

    #[test]
    fn std_http_transport_forwards_custom_headers_and_handles_binary_download_limit() {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind loopback");
        let addr = listener.local_addr().expect("local addr");
        let att_id = "att_0123456789abcdef0123456789abcdef";

        let server = thread::spawn(move || {
            let (mut stream, _) = listener.accept().expect("accept");
            let mut reader = std::io::BufReader::new(stream.try_clone().unwrap());
            let mut req = String::new();
            loop {
                let mut line = String::new();
                reader.read_line(&mut line).unwrap();
                if line == "\r\n" || line.is_empty() {
                    break;
                }
                req.push_str(&line);
            }
            assert!(req.contains("Authorization: Bearer tok-123\r\n"));
            assert!(req.contains("If-None-Match: \"v1\"\r\n"));
            assert!(req.contains("Accept: image/png"));
            assert!(!req.contains("Accept: application/json"));

            let resp = "HTTP/1.1 304 Not Modified\r\nETag: \"v1\"\r\nConnection: close\r\n\r\n";
            stream.write_all(resp.as_bytes()).unwrap();
            stream.flush().unwrap();
        });

        let client = MumboApiClient::new(&format!("http://{addr}")).unwrap();
        let res = client
            .download_attachment(
                "tok-123",
                att_id,
                AttachmentVariant::Original,
                Some("\"v1\""),
            )
            .expect("304 download");
        assert_eq!(res, AttachmentDownloadResult::NotModified);
        server.join().unwrap();

        // Confirm parse_http_response_with_limit allows > 4 MiB for binary downloads
        // while keeping the 4 MiB default cap for JSON.
        let big_len = 5 * 1024 * 1024;
        let mut raw = format!(
            "HTTP/1.1 200 OK\r\nContent-Type: image/png\r\nContent-Length: {big_len}\r\n\r\n"
        )
        .into_bytes();
        raw.resize(raw.len() + big_len, 0xAB);
        assert!(parse_http_response(&raw).is_err());
        let ok = parse_http_response_with_limit(&raw, MAX_ATTACHMENT_DOWNLOAD_BYTES)
            .expect("allowed under 12 MiB cap");
        assert_eq!(ok.body.len(), big_len);
        assert_eq!(ok.header("content-type"), Some("image/png"));
    }

    #[test]
    fn http_errors_redact_bearer_tokens_and_jwt_shaped_strings() {
        let opaque = "opaque-secret-token-xyz";
        let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhbGljZSJ9.c2lnbmF0dXJlMTIz";
        let att_id = "att_0123456789abcdef0123456789abcdef";
        let png = [0x89u8, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A, 0x01];

        let mock = Arc::new(MockTransport::with_responses(vec![
            // JSON envelope echoing caller's opaque bearer token.
            json_response(
                401,
                &format!(r#"{{"error":{{"code":"unauthorized","message":"bad token {opaque}"}}}}"#),
            ),
            // Raw non-JSON response echoing a JWT and Bearer header.
            HttpResponse {
                status: 502,
                headers: Vec::new(),
                body: format!("upstream rejected Authorization: Bearer {opaque} and {jwt}")
                    .into_bytes(),
            },
            // Unauthenticated response still redacts JWT-shaped strings.
            HttpResponse {
                status: 500,
                headers: Vec::new(),
                body: format!("leaked {jwt}").into_bytes(),
            },
        ]));

        let client = MumboApiClient::with_transport("http://127.0.0.1:8080", mock).unwrap();

        let err1 = client
            .upload_attachment(opaque, &png, "a.png", "image/png", None)
            .expect_err("401");
        assert!(!err1.to_string().contains(opaque));
        assert!(err1.to_string().contains("[REDACTED]"));

        let err2 = client
            .download_attachment(opaque, att_id, AttachmentVariant::Original, None)
            .expect_err("502");
        let msg2 = err2.to_string();
        assert!(!msg2.contains(opaque));
        assert!(!msg2.contains(jwt));
        assert!(msg2.contains("[REDACTED]"));

        let err3 = client
            .list_channel_messages("root", None, None, None)
            .expect_err("500");
        assert!(!err3.to_string().contains(jwt));
        assert!(err3.to_string().contains("[REDACTED]"));
    }

    #[test]
    fn live_stream_sse_decodes_and_strips_any_secret_fields() {
        let cases = [
            (SSE_EVENT_LIVE_STREAM_STARTED, "started"),
            (SSE_EVENT_LIVE_STREAM_UPDATED, "updated"),
            (SSE_EVENT_LIVE_STREAM_ENDED, "ended"),
        ];
        for (ev_type, label) in cases {
            let frame = SseFrame {
                id: Some("42".to_string()),
                event: Some(ev_type.to_string()),
                data: format!(
                    r#"{{"id":42,"timestamp":"2026-12-25T00:00:00Z","type":"{ev_type}","live_stream":{{"stream_id":"s1","channel_id":"studio","room_name":"mumbo-studio","source":"whip","ingress_id":"IN_1","participant_identity":"whip-1","title":"OBS Feed","preset":"bypass","enable_transcoding":false,"status":"live","has_stream_key":true,"track_sid":"TR_v1","has_audio":true,"has_video":true,"stream_key":"super-secret-key","whip_url":"https://whip.internal/secret"}}}}"#
                ),
            };
            let decoded = decode_sse_frame(&frame).unwrap_or_else(|| panic!("decode {label}"));
            let stream = match decoded {
                DecodedSseEvent::LiveStreamStarted { live_stream }
                    if ev_type == SSE_EVENT_LIVE_STREAM_STARTED =>
                {
                    live_stream
                }
                DecodedSseEvent::LiveStreamUpdated { live_stream }
                    if ev_type == SSE_EVENT_LIVE_STREAM_UPDATED =>
                {
                    live_stream
                }
                DecodedSseEvent::LiveStreamEnded { live_stream }
                    if ev_type == SSE_EVENT_LIVE_STREAM_ENDED =>
                {
                    live_stream
                }
                other => panic!("unexpected event for {label}: {other:?}"),
            };
            assert_eq!(stream.stream_id, "s1");
            assert_eq!(stream.source, LiveStreamSource::Whip);
            assert_eq!(stream.preset, Some(LiveStreamPreset::Bypass));
            assert_eq!(stream.status, LiveStreamStatus::Live);
            let reencoded = serde_json::to_string(&stream).expect("serialize");
            assert!(!reencoded.contains("super-secret-key"));
            assert!(!reencoded.contains("whip.internal"));
        }
    }

    #[test]
    fn live_stream_http_endpoints_and_secret_redaction() {
        let mock = Arc::new(MockTransport::with_responses(vec![
            json_response(
                200,
                r#"{"channel_id":"studio","room_name":"mumbo-studio","e2ee_enabled":false,"whip_available":true,"max_concurrent_streams":2,"active_count":1,"streams":[{"stream_id":"s1","channel_id":"studio","room_name":"mumbo-studio","source":"screen_share","participant_identity":"bob","title":"Bob Screen","preset":"1080p60","status":"live","track_sid":"TR_1","has_audio":true,"has_video":true}]}"#,
            ),
            json_response(
                201,
                r#"{"ingress_id":"IN_42","channel_id":"studio","room_name":"mumbo-studio","participant_identity":"whip-alice","owner_identity":"alice","title":"OBS","preset":"720p30","enable_transcoding":true,"whip_url":"https://whip.demo.local/w","stream_key":"one-time-sk-999","has_stream_key":true,"status":"pending","created_at":"2026-12-25T00:00:00Z","idle_expires_at":"2026-12-25T00:15:00Z"}"#,
            ),
            json_response(
                409,
                r#"{"error":{"code":"e2ee_ingress_forbidden","message":"WHIP is disabled in E2EE channels"}}"#,
            ),
            json_response(
                200,
                r#"{"ingress_id":"IN_42","channel_id":"studio","room_name":"mumbo-studio","deleted":true}"#,
            ),
        ]));
        let client = MumboApiClient::with_transport("http://127.0.0.1:8080", mock.clone()).unwrap();

        let listed = client
            .list_channel_live_streams("studio", None)
            .expect("list live");
        assert_eq!(listed.max_concurrent_streams, 2);
        assert_eq!(listed.active_count, 1);
        assert!(listed.whip_available);
        assert!(!listed.e2ee_enabled);
        assert_eq!(listed.streams[0].source, LiveStreamSource::ScreenShare);

        let req = CreateWhipIngressRequest {
            title: Some("OBS".to_string()),
            preset: Some(LiveStreamPreset::P720Fps30),
            password: Some("chan-secret".to_string()),
        };
        assert!(!format!("{req:?}").contains("chan-secret"));

        let created = client
            .create_whip_ingress("studio", "join-jwt-abc", &req)
            .expect("create whip");
        assert_eq!(created.ingress_id, "IN_42");
        assert_eq!(created.preset, LiveStreamPreset::P720Fps30);
        assert_eq!(created.stream_key, "one-time-sk-999");
        let dbg = format!("{created:?}");
        assert!(!dbg.contains("one-time-sk-999"));
        assert!(!dbg.contains("whip.demo.local"));

        let err = client
            .create_whip_ingress("lobby", "join-jwt-abc", &req)
            .expect_err("409 e2ee");
        assert!(matches!(
            err,
            ApiError::Http { status: 409, ref code, .. } if code == "e2ee_ingress_forbidden"
        ));

        let deleted = client
            .delete_whip_ingress("studio", "join-jwt-abc", "IN_42")
            .expect("delete whip");
        assert!(deleted.deleted);

        let recorded = mock.recorded();
        assert_eq!(recorded.len(), 4);
        assert_eq!(recorded[0].method, "GET");
        assert!(recorded[0].url.ends_with("/api/v1/channels/studio/live"));
        assert_eq!(recorded[1].method, "POST");
        assert!(recorded[1]
            .url
            .ends_with("/api/v1/channels/studio/live/whip"));
        assert_eq!(recorded[3].method, "DELETE");
        assert!(recorded[3]
            .url
            .ends_with("/api/v1/channels/studio/live/whip/IN_42"));
    }

    #[test]
    fn read_receipts_http_contracts_and_dm_privacy_omit_unread_count() {
        let mock = Arc::new(MockTransport::with_responses(vec![
            json_response(
                200,
                r#"{"channels":[{"id":"root","parent_id":"","name":"Lobby","room_name":"mumbo-root","position":0,"max_users":0,"temporary":false,"has_password":false,"created_at":"2026-12-25T00:00:00Z","unread_count":3,"last_read_message_id":"msg-1"}]}"#,
            ),
            json_response(
                200,
                r#"{"identity":"alice","channel_id":"root","last_read_message_id":"msg-2","last_read_seq":2,"unread_count":0,"updated_at":"2026-12-25T00:00:02Z"}"#,
            ),
            json_response(
                200,
                r#"{"identity":"alice","channel_id":"root","last_read_message_id":"msg-3","last_read_seq":3,"unread_count":0,"updated_at":"2026-12-25T00:00:03Z"}"#,
            ),
            json_response(
                200,
                r#"{"channel_id":"root","read_cursors":[{"identity":"bob","channel_id":"root","last_read_message_id":"msg-3","last_read_seq":3,"unread_count":0,"updated_at":"2026-12-25T00:00:04Z"}],"total_readers":1}"#,
            ),
            json_response(
                200,
                r#"{"peer_identity":"bob","self_cursor":{"identity":"alice","peer_identity":"bob","last_read_message_id":"dm-1","last_read_seq":1,"unread_count":2,"updated_at":"2026-12-25T00:00:05Z"},"peer_cursor":{"identity":"bob","last_read_message_id":"dm-2","last_read_seq":2,"updated_at":"2026-12-25T00:00:06Z"}}"#,
            ),
            json_response(
                200,
                r#"{"peer_identity":"bob","self_cursor":{"identity":"alice","peer_identity":"bob","last_read_message_id":"dm-3","last_read_seq":3,"unread_count":0,"updated_at":"2026-12-25T00:00:07Z"},"peer_cursor":{"identity":"bob","last_read_message_id":"dm-2","last_read_seq":2,"updated_at":"2026-12-25T00:00:06Z"}}"#,
            ),
            json_response(
                200,
                r#"{"messages":[],"has_more":false,"self_cursor":{"identity":"alice","peer_identity":"bob","last_read_message_id":"dm-3","last_read_seq":3,"unread_count":0,"updated_at":"2026-12-25T00:00:07Z"},"peer_cursor":{"identity":"bob","last_read_message_id":"dm-2","last_read_seq":2,"updated_at":"2026-12-25T00:00:06Z"}}"#,
            ),
        ]));
        let client = MumboApiClient::with_transport("http://127.0.0.1:8080", mock.clone()).unwrap();

        let meta = client
            .list_channels_with_metadata(Some("join-jwt-1"))
            .expect("channels with metadata");
        assert_eq!(meta.channels.len(), 1);
        assert_eq!(meta.read_summaries["root"].unread_count, Some(3));
        assert_eq!(
            meta.read_summaries["root"].last_read_message_id.as_deref(),
            Some("msg-1")
        );

        let cur = client
            .get_channel_read_cursor("root", "join-jwt-1")
            .expect("get cursor");
        assert_eq!(cur.last_read_seq, Some(2));
        let put = client
            .put_channel_read_cursor(
                "root",
                "join-jwt-1",
                &SetReadCursorRequest {
                    identity: None,
                    last_read_message_id: "msg-3".to_string(),
                },
            )
            .expect("put cursor");
        assert_eq!(put.last_read_message_id, "msg-3");
        let list = client
            .get_channel_read_cursors("root", "join-jwt-1")
            .expect("list cursors");
        assert_eq!(list.total_readers, 1);

        let dm_get = client
            .get_direct_read_cursor("bob", "join-jwt-1")
            .expect("dm get");
        assert_eq!(dm_get.self_cursor.unread_count, 2);
        let peer_json = serde_json::to_string(&dm_get.peer_cursor).expect("serialize peer");
        assert!(!peer_json.contains("unread_count"));

        let dm_put = client
            .put_direct_read_cursor(
                "bob",
                "join-jwt-1",
                &SetReadCursorRequest {
                    identity: None,
                    last_read_message_id: "dm-3".to_string(),
                },
            )
            .expect("dm put");
        assert_eq!(dm_put.self_cursor.unread_count, 0);

        let dm_hist = client
            .list_direct_messages("bob", "join-jwt-1", None, Some(20))
            .expect("dm hist");
        assert!(!dm_hist.has_more);
        assert!(dm_hist.peer_cursor.is_some());

        let recorded = mock.recorded();
        assert!(!recorded[0].url.contains("identity="));
        assert!(!recorded[0]
            .headers
            .iter()
            .any(|(k, _)| k.eq_ignore_ascii_case("x-mumbo-identity")));
        assert!(recorded[0]
            .headers
            .iter()
            .any(|(k, v)| k == "Authorization" && v == "Bearer join-jwt-1"));
        assert!(recorded[4]
            .headers
            .iter()
            .any(|(k, v)| k == "Cache-Control" && v == "no-store"));
        assert!(recorded[5]
            .headers
            .iter()
            .any(|(k, v)| k == "Cache-Control" && v == "no-store"));
        assert!(recorded[6]
            .headers
            .iter()
            .any(|(k, v)| k == "Cache-Control" && v == "no-store"));
    }

    #[test]
    fn sse_bearer_header_only_message_created_and_dm_missing_id_preserves_cursor() {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind loopback");
        let addr = listener.local_addr().expect("local addr");
        let server = thread::spawn(move || {
            let (mut stream, _) = listener.accept().expect("accept");
            let mut reader = std::io::BufReader::new(stream.try_clone().unwrap());
            let mut req = String::new();
            loop {
                let mut line = String::new();
                reader.read_line(&mut line).unwrap();
                if line == "\r\n" || line.is_empty() {
                    break;
                }
                req.push_str(&line);
            }
            assert!(req.starts_with("GET /api/v1/events HTTP/1.1\r\n"));
            assert!(!req.contains("token="));
            assert!(req.contains("Authorization: Bearer secret-sse-jwt\r\n"));
            assert!(req.contains("Last-Event-ID: 10\r\n"));

            let body = concat!(
                "id: 11\n",
                "event: message_created\n",
                "data: {\"id\":11,\"timestamp\":\"2026-12-25T00:00:01Z\",\"type\":\"message_created\",\"channel_id\":\"root\",\"message\":{\"id\":\"m-11\",\"seq\":11,\"client_msg_id\":\"c-11\",\"scope\":\"channel\",\"channel_id\":\"root\",\"sender_identity\":\"maya\",\"sender_display_name\":\"Maya\",\"body\":\"hi from macOS\",\"format\":\"plain\",\"attachment_ids\":[],\"created_at\":\"2026-12-25T00:00:01Z\"}}\n\n",
                "event: read_cursor_updated\n",
                "data: {\"timestamp\":\"2026-12-25T00:00:02Z\",\"type\":\"read_cursor_updated\",\"identity\":\"bob\",\"read_cursor\":{\"scope\":\"direct\",\"identity\":\"bob\",\"peer_identity\":\"alice\",\"last_read_message_id\":\"dm-5\",\"last_read_seq\":5,\"updated_at\":\"2026-12-25T00:00:02Z\"}}\n\n"
            );
            let resp = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n{body}"
            );
            stream.write_all(resp.as_bytes()).unwrap();
            stream.flush().unwrap();
        });

        let client = MumboApiClient::new(&format!("http://{addr}")).unwrap();
        let transport = StdSseTransport::new(Duration::from_secs(2), Duration::from_secs(2));
        let mut reader = client
            .open_events_stream_with_auth(&transport, Some("10"), Some("secret-sse-jwt"))
            .expect("open sse");
        match reader.next_event().expect("ev1") {
            Some(DecodedSseEvent::MessageCreated {
                id,
                channel_id,
                message,
            }) => {
                assert_eq!(id, 11);
                assert_eq!(channel_id, "root");
                assert_eq!(message.body, "hi from macOS");
            }
            other => panic!("expected MessageCreated, got {other:?}"),
        }
        assert_eq!(reader.last_event_id(), Some("11"));

        match reader.next_event().expect("ev2") {
            Some(DecodedSseEvent::ReadCursorUpdated { event }) => {
                assert_eq!(event.scope(), Some(ReadCursorScope::Direct));
                let serialized = serde_json::to_string(&event.read_cursor).unwrap();
                assert!(!serialized.contains("unread_count"));
            }
            other => panic!("expected ReadCursorUpdated, got {other:?}"),
        }
        // DM frame omitted `id:` line, so last_event_id MUST remain "11"!
        assert_eq!(reader.last_event_id(), Some("11"));
        assert!(reader.next_event().expect("eof").is_none());
        server.join().unwrap();
    }

    #[test]
    fn enriched_read_cursor_dtos_parse_optional_profile_metadata_and_omit_unread_count() {
        let legacy: ReadCursor = serde_json::from_str(
            r#"{"identity":"bob","channel_id":"root","last_read_message_id":"msg-1","unread_count":0,"updated_at":"2026-12-26T00:00:00Z"}"#,
        )
        .expect("legacy ReadCursor");
        assert_eq!(legacy.display_name, None);
        assert_eq!(legacy.has_avatar, None);
        assert_eq!(legacy.avatar_etag, None);

        let enriched: ReadCursor = serde_json::from_str(
            r#"{"identity":"maya","channel_id":"root","last_read_message_id":"msg-2","last_read_seq":2,"unread_count":1,"updated_at":"2026-12-26T09:42:00Z","display_name":"Maya","has_avatar":true,"avatar_etag":"abc123"}"#,
        )
        .expect("enriched ReadCursor");
        assert_eq!(enriched.display_name.as_deref(), Some("Maya"));
        assert_eq!(enriched.has_avatar, Some(true));
        assert_eq!(enriched.avatar_etag.as_deref(), Some("abc123"));

        let peer: PeerReadReceipt = serde_json::from_str(
            r#"{"identity":"maya","last_read_message_id":"dm-5","last_read_seq":5,"updated_at":"2026-12-26T09:42:00Z","display_name":"Maya","has_avatar":true,"avatar_etag":"def456"}"#,
        )
        .expect("enriched PeerReadReceipt");
        let peer_json = serde_json::to_string(&peer).expect("serialize peer");
        assert!(!peer_json.contains("unread_count"));

        let event: ReadCursorUpdatedEvent = serde_json::from_str(
            r#"{"id":7,"timestamp":"2026-12-26T09:42:00Z","type":"read_cursor_updated","channel_id":"root","read_cursor":{"scope":"channel","identity":"maya","channel_id":"root","last_read_message_id":"msg-2","last_read_seq":2,"updated_at":"2026-12-26T09:42:00Z","display_name":"Maya","has_avatar":false}}"#,
        )
        .expect("enriched ReadCursorUpdatedEvent");
        assert_eq!(event.scope(), Some(ReadCursorScope::Channel));
        assert_eq!(event.read_cursor.has_avatar, Some(false));
        let payload_json = serde_json::to_string(&event.read_cursor).expect("serialize payload");
        assert!(!payload_json.contains("unread_count"));
    }

    #[test]
    fn fetch_user_avatar_uses_bearer_header_etag_and_handles_304_404() {
        let png_bytes = vec![0x89, b'P', b'N', b'G', 0x0d, 0x0a, 0x1a, 0x0a];
        let mock = Arc::new(MockTransport::with_responses(vec![
            HttpResponse {
                status: 200,
                headers: vec![
                    ("Content-Type".to_string(), "image/png".to_string()),
                    ("ETag".to_string(), "\"sha256-abc\"".to_string()),
                ],
                body: png_bytes.clone(),
            },
            HttpResponse {
                status: 304,
                headers: Vec::new(),
                body: Vec::new(),
            },
            HttpResponse {
                status: 404,
                headers: Vec::new(),
                body: Vec::new(),
            },
        ]));
        let client = MumboApiClient::with_transport("http://127.0.0.1:8080", mock.clone()).unwrap();

        match client
            .fetch_user_avatar("join-jwt-avatar", "maya", None)
            .expect("200 avatar")
        {
            AvatarDownloadResult::Data {
                bytes,
                mime_type,
                etag,
            } => {
                assert_eq!(bytes, png_bytes);
                assert_eq!(mime_type, "image/png");
                assert_eq!(etag.as_deref(), Some("\"sha256-abc\""));
            }
            other => panic!("expected Data, got {other:?}"),
        }
        assert_eq!(
            client
                .fetch_user_avatar("join-jwt-avatar", "maya", Some("\"sha256-abc\""))
                .expect("304 avatar"),
            AvatarDownloadResult::NotModified
        );
        assert_eq!(
            client
                .fetch_user_avatar("join-jwt-avatar", "ghost", None)
                .expect("404 avatar"),
            AvatarDownloadResult::NotFound
        );

        let recorded = mock.recorded();
        assert!(recorded[0]
            .headers
            .iter()
            .any(|(k, v)| k == "Authorization" && v == "Bearer join-jwt-avatar"));
        assert!(!recorded[0].url.contains("token="));
        assert!(recorded[1]
            .headers
            .iter()
            .any(|(k, v)| k == "If-None-Match" && v == "\"sha256-abc\""));
    }

    #[test]
    fn effective_permissions_defaults_move_to_false_when_omitted() {
        let legacy: EffectivePermissions =
            serde_json::from_str(r#"{"traverse":true,"enter":true,"speak":true}"#)
                .expect("decode legacy permissions");
        assert!(!legacy.move_perm);
        assert!(!legacy.can_move());

        let with_move: EffectivePermissions =
            serde_json::from_str(r#"{"traverse":true,"enter":true,"move":true}"#)
                .expect("decode move permissions");
        assert!(with_move.move_perm);
        assert!(with_move.can_move());

        let encoded = serde_json::to_string(&with_move).expect("serialize");
        assert!(encoded.contains(r#""move":true"#));
    }

    #[test]
    fn list_channels_with_metadata_decodes_move_permissions() {
        let body = r#"{"channels":[
            {"id":"root","parent_id":null,"name":"Lobby","room_name":"mumbo-root","created_at":"2026-12-25T00:00:00Z","my_permissions":{"traverse":true,"enter":true,"move":true}},
            {"id":"ops","parent_id":"root","name":"Ops","room_name":"mumbo-ops","created_at":"2026-12-25T00:00:00Z","my_permissions":{"traverse":true,"enter":true}},
            {"id":"legacy","parent_id":"root","name":"Legacy","room_name":"mumbo-legacy","created_at":"2026-12-25T00:00:00Z"}
        ]}"#;
        let mock = Arc::new(MockTransport::with_responses(vec![json_response(
            200, body,
        )]));
        let client = MumboApiClient::with_transport("http://127.0.0.1:8080", mock).unwrap();
        let meta = client
            .list_channels_with_metadata(Some("join-jwt-1"))
            .unwrap();
        assert_eq!(meta.move_permissions.get("root"), Some(&true));
        assert_eq!(meta.move_permissions.get("ops"), Some(&false));
        assert_eq!(meta.move_permissions.get("legacy"), Some(&false));
    }

    #[test]
    fn move_channel_participant_uses_header_only_auth_and_redacts_secrets() {
        let mock = Arc::new(MockTransport::with_responses(vec![
            json_response(
                200,
                r#"{"room_name":"mumbo-root","identity":"bob smith","action":"move","ok":true,"target_channel_id":"ops","destination_room":"mumbo-ops","move_mode":"rpc_switch","request_id":"req-1"}"#,
            ),
            json_response(
                403,
                r#"{"error":{"code":"invalid_channel_password","message":"bad password super-secret-pw and secret-join-jwt"}}"#,
            ),
        ]));
        let client = MumboApiClient::with_transport("http://127.0.0.1:8080", mock.clone()).unwrap();
        let req = MoveChannelParticipantRequest {
            target_channel_id: "ops".to_string(),
            reason: Some("team sync".to_string()),
            password: Some("super-secret-pw".to_string()),
        };
        let dbg = format!("{req:?}");
        assert!(!dbg.contains("super-secret-pw"));
        assert!(dbg.contains("[REDACTED]"));

        let res = client
            .move_channel_participant("root/a", "bob smith", &req, "secret-join-jwt")
            .expect("move ok");
        assert!(res.ok);
        assert_eq!(res.move_mode.as_deref(), Some("rpc_switch"));

        let err = client
            .move_channel_participant("root/a", "bob smith", &req, "secret-join-jwt")
            .expect_err("expected 403");
        assert_eq!(
            channel_password_error(&err),
            Some(ChannelPasswordError::Invalid)
        );
        let msg = err.to_string();
        assert!(!msg.contains("super-secret-pw"));
        assert!(!msg.contains("secret-join-jwt"));
        assert!(msg.contains("[REDACTED]"));

        let recorded = mock.recorded();
        assert_eq!(recorded.len(), 2);
        let r0 = &recorded[0];
        assert_eq!(r0.method, "POST");
        assert_eq!(
            r0.url,
            "http://127.0.0.1:8080/api/v1/channels/root%2Fa/participants/bob%20smith/move"
        );
        assert!(!r0.url.contains("secret-join-jwt"));
        assert!(!r0.url.contains("identity="));
        assert!(
            r0.headers
                .iter()
                .any(|(k, v)| k.eq_ignore_ascii_case("authorization")
                    && v == "Bearer secret-join-jwt")
        );
        assert!(!r0
            .headers
            .iter()
            .any(|(k, _)| k.eq_ignore_ascii_case("x-mumbo-identity")));
        let body_json: serde_json::Value =
            serde_json::from_slice(r0.body.as_deref().unwrap()).unwrap();
        assert!(body_json.get("identity").is_none());
        assert_eq!(body_json["target_channel_id"], "ops");
        assert_eq!(body_json["reason"], "team sync");
        assert_eq!(body_json["password"], "super-secret-pw");
    }

    #[test]
    fn move_channel_participant_rejects_malformed_token_and_long_reason() {
        let mock = Arc::new(MockTransport::with_responses(vec![]));
        let client = MumboApiClient::with_transport("http://127.0.0.1:8080", mock).unwrap();
        let req = MoveChannelParticipantRequest {
            target_channel_id: "ops".to_string(),
            reason: None,
            password: None,
        };
        assert!(client
            .move_channel_participant("root", "bob", &req, "")
            .is_err());
        assert!(client
            .move_channel_participant("root", "bob", &req, "bad\ntoken")
            .is_err());
        let long_req = MoveChannelParticipantRequest {
            target_channel_id: "ops".to_string(),
            reason: Some("x".repeat(257)),
            password: None,
        };
        assert!(client
            .move_channel_participant("root", "bob", &long_req, "valid-token")
            .is_err());
    }

    #[test]
    fn admin_move_channel_participant_uses_admin_endpoint_without_password_field() {
        let mock = Arc::new(MockTransport::with_responses(vec![json_response(
            200,
            r#"{"room_name":"mumbo-root","identity":"bob","action":"move","ok":true,"target_channel_id":"ops","destination_room":"mumbo-ops","move_mode":"sfu_move"}"#,
        )]));
        let client = MumboApiClient::with_transport("http://127.0.0.1:8080", mock.clone()).unwrap();
        let res = client
            .admin_move_channel_participant(
                "mumbo-root",
                "bob",
                "ops",
                Some("mod move"),
                "admin-tok-1",
            )
            .expect("admin move ok");
        assert!(res.ok);
        assert_eq!(res.move_mode.as_deref(), Some("sfu_move"));

        let recorded = mock.recorded();
        assert_eq!(recorded.len(), 1);
        assert_eq!(
            recorded[0].url,
            "http://127.0.0.1:8080/api/v1/admin/rooms/mumbo-root/participants/bob/move"
        );
        assert!(recorded[0]
            .headers
            .iter()
            .any(|(k, v)| k.eq_ignore_ascii_case("authorization") && v == "Bearer admin-tok-1"));
        let body_json: serde_json::Value =
            serde_json::from_slice(recorded[0].body.as_deref().unwrap()).unwrap();
        assert!(body_json.get("password").is_none());
        assert_eq!(body_json["target_channel_id"], "ops");
        assert_eq!(body_json["reason"], "mod move");
    }

    #[test]
    fn parse_server_timing_keeps_only_numeric_known_stages() {
        let parsed = parse_server_timing(
            r#"acl;dur=1.2;desc="secret-alice", CONFLICT; dur="0.5", mint;dur=3.75, other;dur=9.9"#,
        );
        assert_eq!(parsed.acl_ms, Some(1.2));
        assert_eq!(parsed.conflict_ms, Some(0.5));
        assert_eq!(parsed.mint_ms, Some(3.75));
        assert!(parsed.has_any());
        let rendered = format!("{parsed} | {parsed:?}");
        assert!(rendered.contains("1.2"));
        assert!(!rendered.contains("secret-alice"));
        assert!(!rendered.contains("other"));

        let bad = parse_server_timing("acl;dur=-1, conflict;dur=NaN, mint;dur=inf, acl;dur=abc");
        assert!(!bad.has_any());
        assert_eq!(bad.to_string(), "none");
    }

    #[test]
    fn server_info_tolerates_missing_and_null_livekit_url() {
        let mock = Arc::new(MockTransport::with_responses(vec![
            json_response(
                200,
                r#"{"name":"Legacy","version":"0.1.0","protocol_version":"1","root_channel_id":"root","channel_count":1}"#,
            ),
            json_response(
                200,
                r#"{"name":"LegacyNull","version":"0.1.0","protocol_version":"1","livekit_url":null,"root_channel_id":"root","channel_count":1,"server_loopback_enabled":true}"#,
            ),
        ]));
        let client = MumboApiClient::with_transport("http://127.0.0.1:8080", mock).unwrap();
        let info1 = client.server_info().expect("missing livekit_url allowed");
        assert_eq!(info1.livekit_url, "");
        let (info2, caps2) = client
            .server_info_with_capabilities()
            .expect("null livekit_url allowed");
        assert_eq!(info2.livekit_url, "");
        assert_eq!(caps2.server_loopback_enabled, Some(true));
    }

    #[test]
    fn request_join_token_with_timing_extracts_header_without_secrets() {
        let mock = Arc::new(MockTransport::with_responses(vec![HttpResponse {
            status: 200,
            headers: vec![
                ("Content-Type".to_string(), "application/json".to_string()),
                (
                    "Server-Timing".to_string(),
                    r#"acl;dur=2.4;desc="alice", conflict;dur=0.8, mint;dur=4.1"#.to_string(),
                ),
            ],
            body: br#"{"url":"ws://127.0.0.1:7880","token":"jwt-top-secret","channel_id":"gen","room_name":"mumbo-gen","identity":"alice","display_name":"Alice","expires_at":"2026-12-25T00:00:00Z"}"#.to_vec(),
        }]));
        let client = MumboApiClient::with_transport("http://127.0.0.1:8080", mock).unwrap();
        let (tok, timing) = client
            .request_join_token_with_timing(
                "gen",
                &JoinTokenRequest {
                    identity: "alice".to_string(),
                    display_name: "Alice".to_string(),
                    metadata: String::new(),
                    password: None,
                    passphrase: None,
                    preferred_audio_mix_mode: None,
                },
                None,
            )
            .expect("token with timing");
        assert_eq!(tok.token, "jwt-top-secret");
        assert_eq!(timing.acl_ms, Some(2.4));
        assert_eq!(timing.conflict_ms, Some(0.8));
        assert_eq!(timing.mint_ms, Some(4.1));
        let diag = format!("{timing} | {timing:?}");
        assert!(!diag.contains("jwt-top-secret"));
        assert!(!diag.contains("alice"));
    }

    #[test]
    fn prewarm_livekit_endpoint_validates_urls_and_warms_loopback_tcp() {
        let invalid = [
            "",
            "ws://user:supersecret@127.0.0.1:7880?token=leakme",
            "ftp://127.0.0.1:7880",
            "javascript:alert(1)",
            "ws://127.0.0.1:7880#frag",
            "ws://127.0.0.1:0",
            "ws://127.0.0.1:badport",
            "ws:///nohost",
            "ws://127.0.0.1:7880\r\nInjected: 1",
        ];
        for url in invalid {
            let err = prewarm_livekit_endpoint_with_timeout(url, Duration::from_millis(50))
                .expect_err("invalid prewarm URL must fail closed");
            let msg = err.to_string();
            assert!(!msg.contains("supersecret"), "leaked password for {url}");
            assert!(!msg.contains("leakme"), "leaked query token for {url}");
            assert!(!msg.contains("token="), "leaked query key for {url}");
            assert!(spawn_livekit_prewarm(url.to_string()).is_none());
        }

        // Valid loopback TCP listener receives connection and zero bytes.
        let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("bind loopback");
        let addr = listener.local_addr().expect("local addr");
        let accept_handle = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().expect("accept");
            let _ = stream.set_read_timeout(Some(Duration::from_millis(200)));
            let mut buf = [0u8; 16];
            stream.read(&mut buf).unwrap_or(0)
        });
        let url = format!("ws://{addr}/rtc?access_token=should-never-be-sent");
        let elapsed = prewarm_livekit_endpoint_with_timeout(&url, Duration::from_millis(500))
            .expect("loopback prewarm succeeds");
        assert!(elapsed <= Duration::from_millis(500));
        assert_eq!(accept_handle.join().expect("accept join"), 0);

        // IPv6 syntax parses cleanly and rejects unreachable quickly without panicking.
        assert_eq!(
            parse_prewarm_target("wss://[::1]:7443/rtc?a=b").unwrap(),
            ("::1".to_string(), 7443, true)
        );
        assert_eq!(
            parse_prewarm_target("https://sfu.example.com").unwrap(),
            ("sfu.example.com".to_string(), 443, false)
        );
        assert_eq!(
            parse_prewarm_target("http://sfu.example.com").unwrap(),
            ("sfu.example.com".to_string(), 80, false)
        );
    }

    #[test]
    fn direct_conversations_and_send_dm_enforce_bearer_no_store_and_forbid_mention_all() {
        let transport = Arc::new(MockTransport::with_responses(vec![
            HttpResponse {
                status: 200,
                headers: Vec::new(),
                body: serde_json::json!({
                    "conversations": [{
                        "peer_identity": "maya",
                        "peer_display_name": "Maya Chen",
                        "last_message_id": "dm-1",
                        "last_message_seq": 4,
                        "last_message_preview": "secret preview",
                        "last_message_sender_identity": "maya",
                        "last_message_at": "2026-12-26T10:00:00Z",
                        "unread_count": 2
                    }]
                })
                .to_string()
                .into_bytes(),
            },
            HttpResponse {
                status: 201,
                headers: Vec::new(),
                body: serde_json::json!({
                    "message": {
                        "id": "dm-2",
                        "seq": 5,
                        "client_msg_id": "c-2",
                        "scope": "direct",
                        "sender_identity": "jordan",
                        "sender_display_name": "Jordan",
                        "recipient_identity": "maya",
                        "body": "hi maya",
                        "format": "plain",
                        "attachment_ids": [],
                        "created_at": "2026-12-26T10:01:00Z"
                    },
                    "deduplicated": false
                })
                .to_string()
                .into_bytes(),
            },
        ]));
        let client = MumboApiClient::with_transport("http://127.0.0.1:8080", transport.clone())
            .expect("client");

        let list = client
            .list_direct_conversations("join-jwt-dm", Some(25))
            .expect("list conversations");
        assert_eq!(list.conversations.len(), 1);
        assert_eq!(list.conversations[0].peer_identity, "maya");
        let dbg = format!("{:?}", list.conversations[0]);
        assert!(!dbg.contains("secret preview"));
        assert!(!dbg.contains("maya"));

        let mention_all_req = CreateMessageRequest {
            client_msg_id: "c-bad".to_string(),
            sender_identity: None,
            sender_display_name: None,
            body: "@all hello".to_string(),
            format: crate::attachments::MessageFormat::Plain,
            reply_to_id: None,
            attachment_ids: Vec::new(),
            mention_identities: Vec::new(),
            mention_all: true,
        };
        let err = client
            .send_direct_message("join-jwt-dm", "maya", &mention_all_req)
            .expect_err("mention_all must fail closed in DM");
        assert!(matches!(err, ApiError::InvalidArgument(_)));

        let valid_req = CreateMessageRequest {
            client_msg_id: "c-2".to_string(),
            sender_identity: None,
            sender_display_name: None,
            body: "hi @maya".to_string(),
            format: crate::attachments::MessageFormat::Plain,
            reply_to_id: None,
            attachment_ids: Vec::new(),
            mention_identities: vec!["maya".to_string()],
            mention_all: false,
        };
        let sent = client
            .send_direct_message("join-jwt-dm", "maya", &valid_req)
            .expect("send dm");
        assert_eq!(sent.message.id, "dm-2");

        let requests = transport.recorded();
        assert_eq!(
            requests.len(),
            2,
            "rejected mention_all must not hit network"
        );
        assert_eq!(requests[0].method, "GET");
        assert_eq!(
            requests[0].url,
            "http://127.0.0.1:8080/api/v1/direct-messages?limit=25"
        );
        assert!(requests[0]
            .headers
            .iter()
            .any(|(k, v)| k == "Authorization" && v == "Bearer join-jwt-dm"));
        assert!(requests[0]
            .headers
            .iter()
            .any(|(k, v)| k == "Cache-Control" && v == "no-store"));

        assert_eq!(requests[1].method, "POST");
        assert_eq!(
            requests[1].url,
            "http://127.0.0.1:8080/api/v1/direct-messages/maya"
        );
        assert!(requests[1]
            .headers
            .iter()
            .any(|(k, v)| k == "Authorization" && v == "Bearer join-jwt-dm"));
        assert!(requests[1]
            .headers
            .iter()
            .any(|(k, v)| k == "Cache-Control" && v == "no-store"));
    }

    #[test]
    fn direct_message_created_sse_preserves_last_event_id_and_coerces_mention_all() {
        let stream = concat!(
            "id: 42\n",
            "event: channel_deleted\n",
            "data: {\"channel_id\":\"c1\"}\n\n",
            "id: 0\n",
            "event: direct_message_created\n",
            "data: {\"id\":0,\"timestamp\":\"2026-12-26T10:02:00Z\",\"type\":\"direct_message_created\",\"identity\":\"jordan\",\"message\":{\"id\":\"dm-9\",\"seq\":9,\"client_msg_id\":\"c-9\",\"scope\":\"direct\",\"sender_identity\":\"maya\",\"sender_display_name\":\"Maya\",\"recipient_identity\":\"jordan\",\"body\":\"private\",\"format\":\"plain\",\"mention_all\":true,\"mention_identities\":[\"jordan\"],\"created_at\":\"2026-12-26T10:02:00Z\"}}\n\n",
            "id: 99\n",
            "event: direct_message_created\n",
            "data: {\"id\":99,\"timestamp\":\"2026-12-26T10:03:00Z\",\"type\":\"direct_message_created\",\"identity\":\"jordan\",\"message\":{\"id\":\"dm-10\",\"seq\":10,\"client_msg_id\":\"c-10\",\"scope\":\"direct\",\"sender_identity\":\"maya\",\"recipient_identity\":\"jordan\",\"body\":\"private2\",\"format\":\"plain\",\"created_at\":\"2026-12-26T10:03:00Z\"}}\n\n"
        );
        let mut reader = SseEventReader::from_reader(Box::new(Cursor::new(stream)), None);
        let first = reader.next_event().unwrap().unwrap();
        assert!(matches!(first, DecodedSseEvent::ChannelDeleted { .. }));
        assert_eq!(reader.last_event_id(), Some("42"));

        let second = reader.next_event().unwrap().unwrap();
        assert!(!should_advance_public_event_id(&second));
        match second {
            DecodedSseEvent::DirectMessageCreated { event } => {
                assert_eq!(event.id, 0);
                assert!(!event.message.mention_all);
                assert_eq!(event.message.id, "dm-9");
                let dbg = format!("{event:?}");
                assert!(!dbg.contains("private"));
                assert!(!dbg.contains("maya"));
            }
            other => panic!("expected DirectMessageCreated, got {other:?}"),
        }
        assert_eq!(reader.last_event_id(), Some("42"));

        let third = reader.next_event().unwrap().unwrap();
        assert!(matches!(
            third,
            DecodedSseEvent::DirectMessageCreated { .. }
        ));
        assert_eq!(
            reader.last_event_id(),
            Some("42"),
            "direct_message_created must never advance public Last-Event-ID even if id is non-zero"
        );
    }

    #[test]
    fn server_capabilities_parses_optional_retention_policy() {
        let mock = Arc::new(MockTransport::with_responses(vec![
            json_response(
                200,
                r#"{
                    "name":"Studio",
                    "version":"1.0.0",
                    "protocol_version":"1",
                    "livekit_url":"wss://live.example.com",
                    "root_channel_id":"root",
                    "channel_count":2,
                    "server_loopback_enabled":true,
                    "retention_policy":{
                        "message_retention_seconds":2592000,
                        "attachment_retention_seconds":604800,
                        "max_retention_seconds":7776000
                    }
                }"#,
            ),
            json_response(
                200,
                r#"{
                    "name":"Legacy",
                    "version":"0.9.0",
                    "protocol_version":"1",
                    "root_channel_id":"root",
                    "channel_count":1
                }"#,
            ),
        ]));
        let client = MumboApiClient::with_transport("http://127.0.0.1:8080", mock).unwrap();
        let (_info, caps) = client.server_info_with_capabilities().expect("with policy");
        assert_eq!(
            caps.retention_policy,
            Some(RetentionPolicyInfo {
                message_retention_seconds: 2_592_000,
                attachment_retention_seconds: 604_800,
                max_retention_seconds: 7_776_000,
            })
        );
        let (_info2, legacy_caps) = client
            .server_info_with_capabilities()
            .expect("without policy");
        assert_eq!(legacy_caps.retention_policy, None);
    }

    #[test]
    fn live_video_download_range_mime_upload_and_410_expired_redaction() {
        let att_id = "att_0123456789abcdef0123456789abcdef";
        let ftyp = b"\x00\x00\x00\x18ftypmp42\x00\x00\x00\x00mp42isom".to_vec();
        let secret = "live-video-secret-jwt-value";

        let mock = Arc::new(MockTransport::with_responses(vec![
            // 206 Partial Content for video/mp4
            HttpResponse {
                status: 206,
                headers: vec![
                    ("Content-Type".to_string(), "video/mp4".to_string()),
                    ("ETag".to_string(), "\"lv-1\"".to_string()),
                ],
                body: ftyp.clone(),
            },
            // Reject SVG on live_video variant
            HttpResponse {
                status: 200,
                headers: vec![("Content-Type".to_string(), "image/svg+xml".to_string())],
                body: b"<svg/>".to_vec(),
            },
            // 410 Gone attachment_expired echoing secret token
            HttpResponse {
                status: 410,
                headers: vec![("Content-Type".to_string(), "application/json".to_string())],
                body: format!(
                    r#"{{"error":{{"code":"attachment_expired","message":"expired for {secret}"}}}}"#
                )
                .into_bytes(),
            },
            // PUT live-video 200 OK
            json_response(
                200,
                &format!(
                    r#"{{
                        "id":"{att_id}",
                        "mime_type":"image/jpeg",
                        "width":1200,
                        "height":900,
                        "size_bytes":100000,
                        "url":"/api/v1/attachments/{att_id}?variant=original",
                        "thumb_url":"/api/v1/attachments/{att_id}?variant=thumb",
                        "media_kind":"live_photo",
                        "live_video_mime_type":"video/mp4",
                        "live_video_size_bytes":24,
                        "live_video_duration_ms":2000,
                        "live_video_url":"/api/v1/attachments/{att_id}?variant=live_video",
                        "created_at":"2026-12-26T00:00:00Z"
                    }}"#
                ),
            ),
        ]));
        let client = MumboApiClient::with_transport("http://127.0.0.1:8080", mock.clone()).unwrap();

        match client
            .download_attachment_with_range(
                secret,
                att_id,
                AttachmentVariant::LiveVideo,
                None,
                Some("bytes=0-23"),
            )
            .expect("206 live video")
        {
            AttachmentDownloadResult::Data {
                bytes,
                mime_type,
                etag,
            } => {
                assert_eq!(bytes, ftyp);
                assert_eq!(mime_type, "video/mp4");
                assert_eq!(etag.as_deref(), Some("\"lv-1\""));
            }
            other => panic!("unexpected result: {other:?}"),
        }

        let svg_err = client
            .download_attachment_with_range(
                secret,
                att_id,
                AttachmentVariant::LiveVideo,
                None,
                None,
            )
            .expect_err("must reject svg");
        assert!(svg_err.to_string().contains("unsupported MIME type"));

        let expired_err = client
            .download_attachment_with_range(
                secret,
                att_id,
                AttachmentVariant::LiveVideo,
                None,
                None,
            )
            .expect_err("must return 410");
        assert!(is_attachment_expired_error(&expired_err));
        assert!(!expired_err.to_string().contains(secret));

        // Reject control chars in Range header and non-bytes unit.
        assert!(client
            .download_attachment_with_range(
                secret,
                att_id,
                AttachmentVariant::LiveVideo,
                None,
                Some("bytes=0-1\r\nX-Bad: 1"),
            )
            .is_err());
        assert!(client
            .download_attachment_with_range(
                secret,
                att_id,
                AttachmentVariant::LiveVideo,
                None,
                Some("items=0-1"),
            )
            .is_err());

        // Reject unsupported MIME and non-BMFF payload on upload.
        assert!(client
            .upload_attachment_live_video(secret, att_id, &ftyp, "text/html")
            .is_err());
        assert!(client
            .upload_attachment_live_video(secret, att_id, b"<svg/>", "video/mp4")
            .is_err());

        let uploaded = client
            .upload_attachment_live_video(secret, att_id, &ftyp, "video/mp4")
            .expect("upload live video");
        assert!(uploaded.is_live_photo());
        assert_eq!(uploaded.live_video_duration_ms, Some(2_000));

        let recorded = mock.recorded();
        assert!(recorded[0]
            .url
            .ends_with(&format!("/api/v1/attachments/{att_id}?variant=live_video")));
        assert!(recorded[0]
            .headers
            .iter()
            .any(|(k, v)| k == "Range" && v == "bytes=0-23"));
        assert!(recorded[0]
            .headers
            .iter()
            .any(|(k, v)| k == "Accept" && v == "video/mp4, video/quicktime"));
        assert_eq!(recorded[3].method, "PUT");
        assert!(recorded[3]
            .url
            .ends_with(&format!("/api/v1/attachments/{att_id}/live-video")));
    }

    #[test]
    fn typing_http_requests_enforce_auth_no_store_and_blank_self_guards() {
        let mock = Arc::new(MockTransport::with_responses(vec![
            HttpResponse {
                status: 200,
                headers: Vec::new(),
                body: br#"{"scope":"channel","channel_id":"root","identity":"alice","is_typing":true,"expires_at":"2026-12-26T09:00:06Z"}"#.to_vec(),
            },
            HttpResponse {
                status: 200,
                headers: Vec::new(),
                body: br#"{"scope":"direct","peer_identity":"bob","identity":"alice","is_typing":false}"#.to_vec(),
            },
            HttpResponse {
                status: 400,
                headers: Vec::new(),
                body: br#"{"error":{"code":"bad","message":"peer bob rejected token eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhbGljZSJ9.sig"}}"#.to_vec(),
            },
        ]));
        let client = MumboApiClient::with_transport("http://127.0.0.1:8080", mock.clone()).unwrap();
        // JWT payload {"sub":"alice"}
        let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhbGljZSJ9.c2ln";

        // Blank channel, blank peer, and self-DM rejected offline.
        assert!(client.set_channel_typing("  ", true, jwt).is_err());
        assert!(client.set_direct_typing("  ", true, jwt).is_err());
        assert!(client.set_direct_typing("alice", true, jwt).is_err());
        assert!(client.set_channel_typing("root", true, "  ").is_err());

        let ch_resp = client
            .set_channel_typing("room/a b", true, jwt)
            .expect("channel typing");
        assert_eq!(ch_resp.scope, "channel");
        assert!(ch_resp.is_typing);

        let dm_resp = client
            .set_direct_typing("bob", false, jwt)
            .expect("direct typing");
        assert_eq!(dm_resp.scope, "direct");
        assert!(!dm_resp.is_typing);

        // Errors redact both bearer token and DM peer identity.
        let err = client
            .set_direct_typing("bob", true, jwt)
            .expect_err("should fail")
            .to_string();
        assert!(!err.contains("bob"), "DM peer leaked in error: {err}");
        assert!(!err.contains(jwt), "JWT leaked in error: {err}");

        let recorded = mock.recorded();
        assert_eq!(recorded.len(), 3);
        assert_eq!(recorded[0].method, "POST");
        assert!(recorded[0]
            .url
            .ends_with("/api/v1/channels/room%2Fa%20b/typing"));
        assert!(recorded[0]
            .headers
            .iter()
            .any(|(k, v)| k == "Authorization" && v == &format!("Bearer {jwt}")));
        assert_eq!(
            serde_json::from_slice::<SetTypingRequest>(recorded[0].body.as_deref().unwrap())
                .unwrap()
                .is_typing,
            Some(true)
        );

        assert_eq!(recorded[1].method, "POST");
        assert!(recorded[1]
            .url
            .ends_with("/api/v1/direct-messages/bob/typing"));
        assert!(recorded[1]
            .headers
            .iter()
            .any(|(k, v)| k == "Cache-Control" && v == "no-store"));
        assert!(recorded[1]
            .headers
            .iter()
            .any(|(k, v)| k == "Authorization" && v == &format!("Bearer {jwt}")));
        assert_eq!(
            serde_json::from_slice::<SetTypingRequest>(recorded[1].body.as_deref().unwrap())
                .unwrap()
                .is_typing,
            Some(false)
        );
    }

    #[test]
    fn typing_updated_sse_decodes_and_never_advances_public_event_id() {
        let ch_json = r#"{"id":42,"timestamp":"2026-12-26T09:00:00Z","type":"typing_updated","channel_id":"root","room_name":"mumbo-root","identity":"alice","typing":{"scope":"channel","identity":"alice","channel_id":"root","is_typing":true,"expires_at":"2026-12-26T09:00:06Z","updated_at":"2026-12-26T09:00:00Z","display_name":"Alice","has_avatar":true,"avatar_etag":"e1"}}"#;
        let dm_json = r#"{"id":0,"timestamp":"2026-12-26T09:00:01Z","type":"typing_updated","identity":"bob","typing":{"scope":"direct","identity":"bob","peer_identity":"alice","is_typing":true,"expires_at":"2026-12-26T09:00:07Z","updated_at":"2026-12-26T09:00:01Z","display_name":"Bob","has_avatar":false}}"#;

        let ch_ev = decode_sse_frame(&SseFrame {
            id: Some("99".to_string()),
            event: Some(SSE_EVENT_TYPING_UPDATED.to_string()),
            data: ch_json.to_string(),
        })
        .expect("decode channel typing");
        assert!(!should_advance_public_event_id(&ch_ev));
        if let DecodedSseEvent::TypingUpdated { ref event } = ch_ev {
            assert_eq!(event.id, 0);
            assert_eq!(event.typing.channel_id.as_deref(), Some("root"));
        } else {
            panic!("expected TypingUpdated");
        }

        let dm_ev = decode_sse_frame(&SseFrame {
            id: None,
            event: Some(SSE_EVENT_TYPING_UPDATED.to_string()),
            data: dm_json.to_string(),
        })
        .expect("decode direct typing");
        assert!(!should_advance_public_event_id(&dm_ev));
        if let DecodedSseEvent::TypingUpdated { ref event } = dm_ev {
            let dbg = format!("{event:?}");
            assert!(!dbg.contains("bob"));
            assert!(!dbg.contains("alice"));
            assert!(!dbg.contains("Bob"));
        } else {
            panic!("expected TypingUpdated");
        }

        // Malformed scopes or blank channel/peer rejected.
        let bad_scope = decode_sse_frame(&SseFrame {
            id: None,
            event: Some(SSE_EVENT_TYPING_UPDATED.to_string()),
            data: r#"{"id":0,"timestamp":"2026-12-26T09:00:01Z","type":"typing_updated","typing":{"scope":"group","identity":"bob","is_typing":true,"updated_at":"2026-12-26T09:00:01Z"}}"#.to_string(),
        });
        assert!(bad_scope.is_none());

        // Stream cursor stays pinned at 10 even after channel/DM typing frames with id 99 / 0.
        let stream = format!(
            "id: 10\nevent: channel_deleted\ndata: {{\"type\":\"channel_deleted\",\"channel_id\":\"old\"}}\n\n\
             id: 99\nevent: typing_updated\ndata: {ch_json}\n\n\
             id: 0\nevent: typing_updated\ndata: {dm_json}\n\n"
        );
        let mut reader =
            SseEventReader::from_reader(Box::new(Cursor::new(stream.into_bytes())), None);
        assert!(matches!(
            reader.next_event().unwrap(),
            Some(DecodedSseEvent::ChannelDeleted { .. })
        ));
        assert_eq!(reader.last_event_id(), Some("10"));
        assert!(matches!(
            reader.next_event().unwrap(),
            Some(DecodedSseEvent::TypingUpdated { .. })
        ));
        assert_eq!(reader.last_event_id(), Some("10"));
        assert!(matches!(
            reader.next_event().unwrap(),
            Some(DecodedSseEvent::TypingUpdated { .. })
        ));
        assert_eq!(reader.last_event_id(), Some("10"));
    }

    #[test]
    fn split_node_routing_and_live_token_redaction() {
        let secret_jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhbGljZSJ9.c2VjcmV0c2ln";
        let voice_jwt = "eyJhbGciOiJIUzI1NiJ9.eyJyb29tIjoibXVtYm8tYzEifQ.dm9pY2VzaWc";
        let transport = Arc::new(MockTransport::with_responses(vec![
            json_response(
                200,
                r#"{"channels":[
                    {"id":"c1","parent_id":null,"name":"Stage","description":"","position":0,"max_users":0,"room_name":"mumbo-c1","e2ee_enabled":false,"e2ee_mode":"none","created_at":"2026-12-28T00:00:00Z","voice_node_id":"node-a","stream_node_id":"node-b"},
                    {"id":"c2","parent_id":null,"name":"Legacy","description":"","position":1,"max_users":0,"room_name":"mumbo-c2","e2ee_enabled":false,"e2ee_mode":"none","created_at":"2026-12-28T00:00:00Z"}
                ]}"#,
            ),
            json_response(
                200,
                r#"{"url":"wss://node-a.example.invalid","token":"vt-1","channel_id":"c1","room_name":"mumbo-c1","identity":"alice","display_name":"Alice","e2ee_enabled":false,"e2ee_mode":"none","voice_node_id":"node-a","voice_node_region":"us-west","stream_node_id":"node-b","stream_node_region":"eu-central","stream_split":true,"live_room_name":"mumbo-live-c1","expires_at":"2026-12-28T01:00:00Z"}"#,
            ),
            json_response(
                200,
                r#"{"url":"wss://node-a.example.invalid","token":"vt-2","channel_id":"c2","room_name":"mumbo-c2","identity":"alice","display_name":"Alice","e2ee_enabled":false,"e2ee_mode":"none","expires_at":"2026-12-28T01:00:00Z"}"#,
            ),
            json_response(
                200,
                &format!(
                    r#"{{"url":"wss://user:pass@node-b.example.invalid/rtc?access_token={secret_jwt}#frag","token":"{secret_jwt}","channel_id":"c1","room_name":"mumbo-live-c1","stream_node_id":"node-b","stream_node_region":"eu-central","role":"viewer","identity":"alice","display_name":"Alice","expires_at":"2026-12-28T01:00:00Z","token_ttl_seconds":3600,"server_time":"2026-12-28T00:00:00Z"}}"#
                ),
            ),
            json_response(
                409,
                &format!(
                    r#"{{"error":{{"code":"stream_not_split","message":"unsplit for Bearer {voice_jwt}"}}}}"#
                ),
            ),
            json_response(
                409,
                r#"{"error":{"code":"e2ee_live_split_forbidden","message":"forbidden in E2EE"}}"#,
            ),
        ]));
        let client = MumboApiClient::with_transport("http://127.0.0.1:8080", transport.clone())
            .expect("client");

        let meta = client.list_channels_with_metadata(None).expect("channels");
        let c1_route = meta.node_routing.get("c1").expect("c1 routing");
        assert_eq!(c1_route.voice_node_id.as_deref(), Some("node-a"));
        assert_eq!(c1_route.stream_node_id.as_deref(), Some("node-b"));
        assert!(c1_route.is_explicitly_split());
        let c2_route = meta.node_routing.get("c2").expect("c2 routing");
        assert_eq!(c2_route.voice_node_id, None);
        assert_eq!(c2_route.stream_node_id, None);
        assert!(!c2_route.is_explicitly_split());

        let (_, split_routing, _) = client
            .request_join_token_with_timing_and_routing(
                "c1",
                &JoinTokenRequest {
                    identity: "alice".to_string(),
                    display_name: "Alice".to_string(),
                    metadata: String::new(),
                    password: None,
                    passphrase: None,
                    preferred_audio_mix_mode: None,
                },
                None,
            )
            .expect("split join token");
        assert!(split_routing.stream_split);
        assert_eq!(split_routing.voice_node_region.as_deref(), Some("us-west"));
        assert_eq!(
            split_routing.stream_node_region.as_deref(),
            Some("eu-central")
        );
        assert_eq!(
            split_routing.live_room_name.as_deref(),
            Some("mumbo-live-c1")
        );

        let (_, legacy_routing, _) = client
            .request_join_token_with_timing_and_routing(
                "c2",
                &JoinTokenRequest {
                    identity: "alice".to_string(),
                    display_name: "Alice".to_string(),
                    metadata: String::new(),
                    password: None,
                    passphrase: None,
                    preferred_audio_mix_mode: None,
                },
                None,
            )
            .expect("legacy join token");
        assert!(!legacy_routing.stream_split);
        assert_eq!(legacy_routing.live_room_name, None);

        let live_tok = client
            .request_live_stream_token("c1", voice_jwt, LiveStreamTokenRole::Viewer)
            .expect("live token");
        let dbg = format!("{live_tok:?}");
        assert!(!dbg.contains(secret_jwt), "Debug leaked JWT: {dbg}");
        assert!(!dbg.contains("user:pass"), "Debug leaked userinfo: {dbg}");
        assert!(!dbg.contains("access_token"), "Debug leaked query: {dbg}");
        assert!(dbg.contains("[REDACTED]"));
        assert!(dbg.contains("wss://node-b.example.invalid/rtc"));

        let err_not_split = client
            .request_live_stream_token("c2", voice_jwt, LiveStreamTokenRole::Viewer)
            .expect_err("expected 409 stream_not_split");
        assert!(is_stream_not_split_error(&err_not_split));
        assert!(!err_not_split.to_string().contains(voice_jwt));

        let err_e2ee = client
            .request_live_stream_token("c1", voice_jwt, LiveStreamTokenRole::Broadcaster)
            .expect_err("expected 409 e2ee_live_split_forbidden");
        assert!(is_e2ee_live_split_forbidden_error(&err_e2ee));

        let recorded = transport.recorded();
        assert_eq!(recorded[3].method, "POST");
        assert!(recorded[3].url.ends_with("/api/v1/channels/c1/live/token"));
        assert!(recorded[3]
            .headers
            .iter()
            .any(|(k, v)| k == "Authorization" && v == &format!("Bearer {voice_jwt}")));
    }

    #[test]
    fn admin_media_nodes_patch_and_create_with_nodes() {
        let admin_tok = "eyJhbGciOiJIUzI1NiJ9.eyJyb2xlIjoiYWRtaW4ifQ.YWRtaW5zaWc";
        let transport = Arc::new(MockTransport::with_responses(vec![
            json_response(
                200,
                r#"{"items":[
                    {"id":"node-a","name":"US West Voice","region":"us-west","ws_url":"wss://node-a.example.invalid?secret=abc","has_api_key":true,"api_key_hint":"dev...ey","has_api_secret":true,"capabilities":["voice"],"enabled":true,"is_default":true,"priority":10,"max_rooms":0,"health_status":"healthy","health_latency_ms":18,"created_at":"2026-12-28T00:00:00Z","updated_at":"2026-12-28T00:00:00Z"},
                    {"id":"node-b","name":"EU Central Egress","region":"eu-central","ws_url":"wss://node-b.example.invalid","has_api_key":true,"has_api_secret":true,"capabilities":["stream"],"enabled":true,"is_default":false,"priority":20,"max_rooms":16,"health_status":"degraded","health_latency_ms":95,"created_at":"2026-12-28T00:00:00Z","updated_at":"2026-12-28T00:00:00Z"}
                ]}"#,
            ),
            json_response(
                200,
                r#"{"id":"c1","parent_id":"root","name":"Stage","description":"","position":0,"max_users":0,"room_name":"mumbo-c1","e2ee_enabled":false,"e2ee_mode":"none","created_at":"2026-12-28T00:00:00Z","voice_node_id":"node-a","stream_node_id":""}"#,
            ),
            json_response(
                201,
                r#"{"id":"c3","parent_id":"root","name":"Watch","description":"","position":0,"max_users":0,"room_name":"mumbo-c3","e2ee_enabled":false,"e2ee_mode":"none","created_at":"2026-12-28T00:00:00Z","voice_node_id":"node-a","stream_node_id":"node-b"}"#,
            ),
        ]));
        let client = MumboApiClient::with_transport("http://127.0.0.1:8080", transport.clone())
            .expect("client");

        let nodes = client
            .admin_list_media_nodes(admin_tok)
            .expect("list media nodes");
        assert_eq!(nodes.len(), 2);
        assert!(nodes[0].supports_voice());
        assert!(!nodes[0].supports_stream());
        assert_eq!(nodes[0].picker_label(), "US West Voice · us-west");
        assert_eq!(
            nodes[1].picker_label(),
            "EU Central Egress · eu-central (degraded)"
        );
        let node_dbg = format!("{:?}", nodes[0]);
        assert!(!node_dbg.contains("secret=abc"));

        let (_, patched_routing) = client
            .admin_update_channel(
                "c1",
                admin_tok,
                &UpdateChannelRequest {
                    name: None,
                    description: None,
                    voice_node_id: Some("node-a".to_string()),
                    stream_node_id: Some(String::new()),
                },
            )
            .expect("patch channel");
        assert_eq!(patched_routing.voice_node_id.as_deref(), Some("node-a"));
        assert_eq!(patched_routing.stream_node_id, None);

        let (created, created_routing) = client
            .create_channel_with_nodes(&CreateChannelWithNodesRequest {
                base: CreateChannelRequest {
                    parent_id: "root".to_string(),
                    name: "Watch".to_string(),
                    description: String::new(),
                    position: 0,
                    max_users: 0,
                    temporary: false,
                    password: None,
                    allow_screen_share: true,
                    allow_video: false,
                    e2ee_enabled: false,
                    e2ee_mode: "none".to_string(),
                },
                voice_node_id: Some("node-a".to_string()),
                stream_node_id: Some("node-b".to_string()),
            })
            .expect("create with nodes");
        assert_eq!(created.id, "c3");
        assert!(created_routing.is_explicitly_split());

        let recorded = transport.recorded();
        assert_eq!(recorded[0].method, "GET");
        assert!(recorded[0].url.ends_with("/api/v1/admin/nodes"));
        assert_eq!(recorded[1].method, "PATCH");
        assert!(recorded[1].url.ends_with("/api/v1/admin/channels/c1"));
        let patch_body = String::from_utf8(recorded[1].body.clone().unwrap()).unwrap();
        assert!(patch_body.contains(r#""stream_node_id":"""#));
        assert!(!patch_body.contains(r#""name""#));
    }

    #[test]
    fn get_public_status_headers_counts_fallback_and_rate_limit() {
        let mock = Arc::new(MockTransport::with_responses(vec![
            json_response(
                200,
                r#"{"status":"ok","version":"0.1.0","channel_count":3,"active_users":8,"max_users":64,"allow_anonymous":true,"server_loopback_enabled":true,"server_time":"2026-12-28T00:00:00Z"}"#,
            ),
            json_response(
                200,
                r#"{"status":"ok","version":"0.1.0","channel_count":1,"active_users":0,"max_users":0,"allow_anonymous":true,"server_time":"2026-12-28T00:00:00Z"}"#,
            ),
            json_response(
                200,
                r#"{"status":"ok","version":"0.1.0","channel_count":2,"allow_anonymous":false,"server_time":"2026-12-28T00:00:00Z"}"#,
            ),
            json_response(404, r#"{"error":{"code":"not_found","message":"missing"}}"#),
            json_response(200, r#"{"status":"ok"}"#),
            HttpResponse {
                status: 429,
                headers: vec![
                    ("Content-Type".to_string(), "application/json".to_string()),
                    ("Retry-After".to_string(), "45".to_string()),
                ],
                body: br#"{"error":{"code":"rate_limited","message":"slow down"}}"#.to_vec(),
            },
            json_response(503, r#"{"error":{"code":"unavailable","message":"down"}}"#),
        ]));

        let client =
            MumboApiClient::with_transport("http://demo.example.org/", mock.clone()).unwrap();

        let full = client.get_public_status().expect("populated status");
        assert_eq!(full.active_users, Some(8));
        assert_eq!(full.max_users, Some(64));
        assert_eq!(full.format_user_count().as_deref(), Some("8/64"));
        assert!(!full.is_full());

        let zero = client.get_public_status().expect("zero status");
        assert_eq!(zero.active_users, Some(0));
        assert_eq!(zero.max_users, Some(0));
        assert_eq!(zero.format_user_count().as_deref(), Some("0"));

        let hidden = client.get_public_status().expect("privacy status");
        assert_eq!(hidden.active_users, None);
        assert_eq!(hidden.max_users, None);
        assert_eq!(hidden.format_user_count(), None);

        let fallback = client.get_public_status().expect("404 healthz fallback");
        assert_eq!(fallback.status, "ok");
        assert_eq!(fallback.active_users, None);
        assert_eq!(fallback.max_users, None);
        assert_eq!(fallback.format_user_count(), None);

        let err_429 = client
            .get_public_status_with_retry_info()
            .expect_err("429 error");
        assert!(matches!(err_429.error, ApiError::Http { status: 429, .. }));
        assert_eq!(err_429.retry_after_secs, Some(45));

        let err_503 = client
            .get_public_status()
            .expect_err("503 does not fallback");
        assert!(matches!(err_503, ApiError::Http { status: 503, .. }));

        let recorded = mock.recorded();
        assert_eq!(recorded.len(), 7);
        for idx in [0usize, 1, 2, 3, 5, 6] {
            assert_eq!(recorded[idx].method, "GET");
            assert_eq!(recorded[idx].url, "http://demo.example.org/api/v1/status");
            assert!(
                recorded[idx]
                    .headers
                    .iter()
                    .any(|(k, v)| k.eq_ignore_ascii_case("cache-control") && v == "no-store"),
                "missing Cache-Control: no-store on request {idx}"
            );
            assert!(
                recorded[idx]
                    .headers
                    .iter()
                    .all(|(k, _)| !k.eq_ignore_ascii_case("authorization")),
                "must not send Authorization header on request {idx}"
            );
        }
        assert_eq!(recorded[4].url, "http://demo.example.org/healthz");
        assert!(recorded[4]
            .headers
            .iter()
            .all(|(k, _)| !k.eq_ignore_ascii_case("authorization")));
    }

    #[test]
    fn parse_retry_after_secs_clamps_and_rejects_invalid() {
        assert_eq!(parse_retry_after_secs("30"), Some(30));
        assert_eq!(parse_retry_after_secs(" 9999 "), Some(3600));
        assert_eq!(parse_retry_after_secs("0"), None);
        assert_eq!(parse_retry_after_secs("abc"), None);
        assert_eq!(parse_retry_after_secs(""), None);
    }

    fn read_http_request_headers(reader: &mut std::io::BufReader<TcpStream>) -> Option<String> {
        let mut req = String::new();
        loop {
            let mut line = String::new();
            match reader.read_line(&mut line) {
                Ok(0) => return if req.is_empty() { None } else { Some(req) },
                Ok(_) => {
                    req.push_str(&line);
                    if line == "\r\n" {
                        return Some(req);
                    }
                }
                Err(_) => return None,
            }
        }
    }

    #[test]
    fn std_http_transport_reuses_keep_alive_and_sends_no_cache_healthz() {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind loopback");
        let addr = listener.local_addr().expect("local addr");
        let accepts = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let accepts_srv = Arc::clone(&accepts);

        let server = thread::spawn(move || {
            let (stream, _) = listener.accept().expect("accept single socket");
            accepts_srv.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            let mut writer = stream.try_clone().expect("clone writer");
            let mut reader = std::io::BufReader::new(stream);
            for i in 0..3 {
                let req = read_http_request_headers(&mut reader).expect("request headers");
                let lower = req.to_ascii_lowercase();
                assert!(req.starts_with("GET /healthz HTTP/1.1\r\n"));
                assert!(lower.contains("cache-control: no-cache\r\n"));
                assert!(lower.contains("accept: application/json\r\n"));
                assert!(lower.contains("connection: keep-alive\r\n"));
                assert!(!lower.contains("authorization:"));
                assert!(!lower.contains("cookie:"));
                let body = r#"{"status":"ok"}"#;
                let resp = if i < 2 {
                    format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}",
                        body.len()
                    )
                } else {
                    format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n{:x}\r\n{body}\r\n0\r\n\r\n",
                        body.len()
                    )
                };
                writer.write_all(resp.as_bytes()).unwrap();
                writer.flush().unwrap();
            }
        });

        let transport: Arc<dyn HttpTransport> =
            Arc::new(StdHttpTransport::new(DEFAULT_PROBE_TIMEOUT));
        let client = MumboApiClient::with_transport(&format!("http://{addr}"), transport).unwrap();
        for _ in 0..3 {
            assert_eq!(client.health_no_cache().unwrap().status, "ok");
        }
        server.join().unwrap();
        assert_eq!(accepts.load(std::sync::atomic::Ordering::SeqCst), 1);
    }

    #[test]
    fn std_http_transport_reconnects_after_idle_close_and_connection_close() {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind loopback");
        let addr = listener.local_addr().expect("local addr");
        let (close_tx, close_rx) = std::sync::mpsc::channel::<()>();
        let accepts = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let accepts_srv = Arc::clone(&accepts);

        let server = thread::spawn(move || {
            let body = r#"{"status":"ok"}"#;
            // Connection 1: keep-alive response, then server closes idle socket once signalled.
            let (mut s1, _) = listener.accept().expect("accept 1");
            accepts_srv.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            let mut r1 = std::io::BufReader::new(s1.try_clone().unwrap());
            let _ = read_http_request_headers(&mut r1).expect("req 1");
            s1.write_all(
                format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}",
                    body.len()
                )
                .as_bytes(),
            )
            .unwrap();
            s1.flush().unwrap();
            let _ = close_rx.recv();
            drop(r1);
            drop(s1);

            // Connection 2: transparent reconnect after idle close; replies Connection: close.
            let (mut s2, _) = listener.accept().expect("accept 2");
            accepts_srv.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            let mut r2 = std::io::BufReader::new(s2.try_clone().unwrap());
            let _ = read_http_request_headers(&mut r2).expect("req 2");
            s2.write_all(
                format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                )
                .as_bytes(),
            )
            .unwrap();
            s2.flush().unwrap();
            drop(r2);
            drop(s2);

            // Connection 3: fresh socket because conn 2 sent Connection: close.
            let (mut s3, _) = listener.accept().expect("accept 3");
            accepts_srv.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            let mut r3 = std::io::BufReader::new(s3.try_clone().unwrap());
            let _ = read_http_request_headers(&mut r3).expect("req 3");
            s3.write_all(
                format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                )
                .as_bytes(),
            )
            .unwrap();
            s3.flush().unwrap();
        });

        let transport: Arc<dyn HttpTransport> =
            Arc::new(StdHttpTransport::new(DEFAULT_PROBE_TIMEOUT));
        let client = MumboApiClient::with_transport(&format!("http://{addr}"), transport).unwrap();
        assert_eq!(client.health_no_cache().unwrap().status, "ok");
        close_tx.send(()).unwrap();
        assert_eq!(client.health_no_cache().unwrap().status, "ok");
        assert_eq!(client.health_no_cache().unwrap().status, "ok");
        server.join().unwrap();
        assert_eq!(accepts.load(std::sync::atomic::Ordering::SeqCst), 3);
    }

    #[test]
    fn std_http_transport_enforces_bounded_timeout_without_retrying() {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind loopback");
        let addr = listener.local_addr().expect("local addr");
        let (done_tx, done_rx) = std::sync::mpsc::channel::<()>();
        let accepts = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let accepts_srv = Arc::clone(&accepts);

        let server = thread::spawn(move || {
            let (_stream, _) = listener.accept().expect("accept slow socket");
            accepts_srv.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            let _ = done_rx.recv();
        });

        let transport: Arc<dyn HttpTransport> =
            Arc::new(StdHttpTransport::new(Duration::from_millis(80)));
        let client = MumboApiClient::with_transport(&format!("http://{addr}"), transport).unwrap();
        let started = Instant::now();
        let err = client.health_no_cache().expect_err("expected timeout");
        let elapsed = started.elapsed();
        let _ = done_tx.send(());
        server.join().unwrap();

        assert!(matches!(err, ApiError::Transport(_)));
        assert!(
            elapsed < Duration::from_millis(600),
            "timeout took {elapsed:?}"
        );
        assert_eq!(accepts.load(std::sync::atomic::Ordering::SeqCst), 1);
    }

    #[test]
    fn health_no_cache_rejects_https_without_tls_transport() {
        let client = MumboApiClient::new("https://demo.example.org").unwrap();
        assert!(matches!(
            client.health_no_cache(),
            Err(ApiError::UnsupportedScheme(ref s)) if s == "https"
        ));
    }

    #[test]
    fn std_http_transport_does_not_retry_non_idempotent_post_on_stale_keep_alive() {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind loopback");
        let addr = listener.local_addr().expect("local addr");
        let (close_tx, close_rx) = std::sync::mpsc::channel::<()>();
        let (closed_tx, closed_rx) = std::sync::mpsc::channel::<()>();
        let (done_tx, done_rx) = std::sync::mpsc::channel::<()>();
        let accepts = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let accepts_srv = Arc::clone(&accepts);

        let server = thread::spawn(move || {
            let body = r#"{"status":"ok"}"#;
            let (mut s1, _) = listener.accept().expect("accept 1");
            accepts_srv.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            let mut r1 = std::io::BufReader::new(s1.try_clone().unwrap());
            let _ = read_http_request_headers(&mut r1).expect("GET request");
            s1.write_all(
                format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}",
                    body.len()
                )
                .as_bytes(),
            )
            .unwrap();
            s1.flush().unwrap();

            let _ = close_rx.recv();
            drop(r1);
            drop(s1);
            let _ = closed_tx.send(());

            let _ = done_rx.recv();
            listener
                .set_nonblocking(true)
                .expect("set nonblocking listener");
            if listener.accept().is_ok() {
                accepts_srv.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            }
        });

        let transport: Arc<dyn HttpTransport> =
            Arc::new(StdHttpTransport::new(DEFAULT_PROBE_TIMEOUT));
        let client =
            MumboApiClient::with_transport(&format!("http://{addr}"), Arc::clone(&transport))
                .unwrap();
        assert_eq!(client.health_no_cache().unwrap().status, "ok");

        close_tx.send(()).unwrap();
        closed_rx.recv().unwrap();

        let err = transport
            .send(&HttpRequest::new(
                "POST",
                format!("http://{addr}/api/v1/channels"),
                Some(br#"{"name":"dup"}"#.to_vec()),
            ))
            .expect_err("non-idempotent POST must not retry on stale socket");
        assert!(matches!(err, ApiError::Transport(_)));

        done_tx.send(()).unwrap();
        server.join().unwrap();
        assert_eq!(accepts.load(std::sync::atomic::Ordering::SeqCst), 1);
    }

    #[test]
    fn server_capabilities_parse_auth_and_admin_fields_and_default_to_none() {
        let mock = Arc::new(MockTransport::with_responses(vec![
            json_response(
                200,
                r#"{"name":"Legacy","version":"0.1.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root","channel_count":1}"#,
            ),
            json_response(
                200,
                r#"{"name":"Modern","version":"0.2.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root","channel_count":1,"auth_mode":"invite_only","allow_local_accounts":false,"guest_direct_messages":false,"admin_api_available":false}"#,
            ),
            json_response(
                200,
                r#"{"name":"NullFields","version":"0.2.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root","channel_count":1,"auth_mode":null,"allow_local_accounts":"yes","guest_direct_messages":null,"admin_api_available":1}"#,
            ),
        ]));
        let client = MumboApiClient::with_transport("http://127.0.0.1:8080", mock).unwrap();

        let (_, legacy_caps) = client.server_info_with_capabilities().unwrap();
        assert_eq!(legacy_caps.auth_mode, None);
        assert_eq!(legacy_caps.allow_local_accounts, None);
        assert_eq!(legacy_caps.guest_direct_messages, None);
        assert_eq!(legacy_caps.admin_api_available, None);
        assert!(!legacy_caps.are_local_accounts_explicitly_disabled());
        assert!(!legacy_caps.are_guest_direct_messages_explicitly_disabled());

        let (_, modern_caps) = client.server_info_with_capabilities().unwrap();
        assert_eq!(modern_caps.auth_mode.as_deref(), Some("invite_only"));
        assert_eq!(modern_caps.allow_local_accounts, Some(false));
        assert_eq!(modern_caps.guest_direct_messages, Some(false));
        assert_eq!(modern_caps.admin_api_available, Some(false));
        assert!(modern_caps.are_local_accounts_explicitly_disabled());
        assert!(modern_caps.are_guest_direct_messages_explicitly_disabled());
        assert!(modern_caps.requires_invite_for_registration());

        let (_, null_caps) = client.server_info_with_capabilities().unwrap();
        assert_eq!(null_caps.auth_mode, None);
        assert_eq!(null_caps.allow_local_accounts, None);
        assert_eq!(null_caps.guest_direct_messages, None);
        assert_eq!(null_caps.admin_api_available, None);
    }

    #[test]
    fn auth_endpoints_enforce_no_store_header_bearer_and_secret_redaction() {
        assert!(!is_idempotent_for_retry("POST"));
        assert!(is_idempotent_for_retry("GET"));

        let session_body = r#"{"user":{"user_id":"usr_alice","display_name":"Alice","username":"alice","provider":"local","created_at":"2026-12-29T00:00:00Z","updated_at":"2026-12-29T00:00:00Z","last_seen_at":"2026-12-29T00:00:00Z"},"access_token":"mbs_access_1","access_expires_at":"2026-12-29T01:00:00Z","refresh_token":"mbr_refresh_1","refresh_expires_at":"2027-01-28T00:00:00Z","family_id":"fam_1","auth_method":"local_login"}"#;
        let me_body = r#"{"user":{"user_id":"usr_alice","display_name":"Alice","username":"alice","provider":"local","created_at":"2026-12-29T00:00:00Z","updated_at":"2026-12-29T00:00:00Z","last_seen_at":"2026-12-29T00:00:00Z"},"family_id":"fam_1","access_expires_at":"2026-12-29T01:00:00Z","auth_method":"local_login"}"#;
        let join_body = r#"{"url":"ws://127.0.0.1:7880","token":"lk-jwt-1","channel_id":"gen","room_name":"mumbo-gen","identity":"usr_alice","display_name":"Alice","expires_at":"2026-12-29T01:00:00Z"}"#;
        let mock = Arc::new(MockTransport::with_responses(vec![
            json_response(201, session_body),
            json_response(200, me_body),
            json_response(200, session_body),
            json_response(200, join_body),
            HttpResponse {
                status: 204,
                headers: Vec::new(),
                body: Vec::new(),
            },
            json_response(
                401,
                r#"{"error":{"code":"invalid_credentials","message":"bad password=pw-secret invite=inv-secret pass=pp-secret"}}"#,
            ),
            json_response(
                401,
                r#"{"error":{"code":"unauthorized","message":"rejected Bearer mbs_access_err"}}"#,
            ),
        ]));
        let transport: Arc<dyn HttpTransport> = Arc::clone(&mock) as Arc<dyn HttpTransport>;
        let client = MumboApiClient::with_transport("http://127.0.0.1:8080", transport).unwrap();

        let created = client
            .create_auth_session(&AuthSessionRequest {
                mode: Some("local_login".to_string()),
                username: Some("alice".to_string()),
                password: Some("pw-secret".to_string()),
                ..AuthSessionRequest::default()
            })
            .unwrap();
        assert_eq!(created.user.user_id, "usr_alice");

        let me = client.auth_me("mbs_access_1").unwrap();
        assert_eq!(me.user.user_id, "usr_alice");

        let refreshed = client
            .refresh_auth_session(&AuthRefreshRequest {
                refresh_token: "mbr_refresh_1".to_string(),
            })
            .unwrap();
        assert_eq!(refreshed.family_id, "fam_1");

        let (join, _, _) = client
            .request_join_token_with_timing_and_routing(
                "gen",
                &JoinTokenRequest {
                    identity: String::new(),
                    display_name: "Alice".to_string(),
                    metadata: String::new(),
                    password: None,
                    passphrase: None,
                    preferred_audio_mix_mode: None,
                },
                Some("mbs_access_1"),
            )
            .unwrap();
        assert_eq!(join.identity, "usr_alice");

        client
            .logout_auth_session(
                Some("mbs_access_1"),
                &AuthLogoutRequest {
                    refresh_token: Some("mbr_refresh_1".to_string()),
                },
            )
            .unwrap();

        let login_err = client
            .create_auth_session(&AuthSessionRequest {
                mode: Some("local_register".to_string()),
                username: Some("alice".to_string()),
                password: Some("pw-secret".to_string()),
                invite_code: Some("inv-secret".to_string()),
                passphrase: Some("pp-secret".to_string()),
                display_name: None,
            })
            .unwrap_err();
        let login_err_text = login_err.to_string();
        for secret in ["pw-secret", "inv-secret", "pp-secret"] {
            assert!(!login_err_text.contains(secret), "leaked {secret}");
        }

        let join_err = client
            .request_join_token(
                "gen",
                &JoinTokenRequest {
                    identity: String::new(),
                    display_name: "Alice".to_string(),
                    metadata: String::new(),
                    password: None,
                    passphrase: None,
                    preferred_audio_mix_mode: None,
                },
                Some("mbs_access_err"),
            )
            .unwrap_err();
        assert!(!join_err.to_string().contains("mbs_access_err"));

        let reqs = mock.recorded();
        assert_eq!(reqs[0].method, "POST");
        assert!(reqs[0].url.ends_with("/api/v1/auth/session"));
        assert!(reqs[0]
            .headers
            .iter()
            .any(|(k, v)| k.eq_ignore_ascii_case("cache-control") && v == "no-store"));
        assert_eq!(reqs[1].method, "GET");
        assert!(reqs[1].url.ends_with("/api/v1/auth/me"));
        assert!(!reqs[1].url.contains("mbs_access_1"));
        assert!(reqs[1]
            .headers
            .iter()
            .any(|(k, v)| k.eq_ignore_ascii_case("authorization") && v == "Bearer mbs_access_1"));
        assert_eq!(reqs[2].method, "POST");
        assert!(reqs[2].url.ends_with("/api/v1/auth/refresh"));
        assert_eq!(reqs[3].method, "POST");
        assert!(reqs[3].url.ends_with("/api/v1/channels/gen/token"));
        assert!(reqs[3]
            .headers
            .iter()
            .any(|(k, v)| k.eq_ignore_ascii_case("authorization") && v == "Bearer mbs_access_1"));
        assert!(reqs[3]
            .headers
            .iter()
            .any(|(k, v)| k.eq_ignore_ascii_case("cache-control") && v == "no-store"));
        assert_eq!(reqs[4].method, "POST");
        assert!(reqs[4].url.ends_with("/api/v1/auth/logout"));
        assert!(reqs[4]
            .headers
            .iter()
            .any(|(k, v)| k.eq_ignore_ascii_case("authorization") && v == "Bearer mbs_access_1"));
    }

    #[test]
    fn server_capabilities_audio_mix_parsing_and_legacy_backward_compat() {
        let mock = Arc::new(MockTransport::with_responses(vec![
            json_response(
                200,
                r#"{"name":"Legacy","version":"0.1.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root","channel_count":1}"#,
            ),
            json_response(
                200,
                r#"{"name":"Modern","version":"0.2.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root","channel_count":2,"capabilities":{"server_audio_mix":true,"default_downlink_audio_mode":"mixed","future_flag":true}}"#,
            ),
            json_response(
                200,
                r#"{"name":"Future","version":"0.3.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root","channel_count":3,"capabilities":{"server_audio_mix":true,"default_downlink_audio_mode":"spatial_v9"}}"#,
            ),
        ]));
        let client = MumboApiClient::with_transport("http://127.0.0.1:8080", mock).unwrap();

        let (legacy_info, legacy_caps) = client.server_info_with_capabilities().unwrap();
        assert_eq!(legacy_info.name, "Legacy");
        assert_eq!(legacy_caps.server_audio_mix, None);
        assert_eq!(legacy_caps.default_downlink_audio_mode, None);
        assert!(!legacy_caps.supports_server_audio_mix());
        assert_eq!(
            legacy_caps.default_downlink_mode(),
            DownlinkAudioMode::Direct
        );

        let (modern_info, modern_caps) = client.server_info_with_capabilities().unwrap();
        assert_eq!(modern_info.name, "Modern");
        assert_eq!(modern_caps.server_audio_mix, Some(true));
        assert_eq!(
            modern_caps
                .normalized_default_downlink_audio_mode()
                .as_deref(),
            Some("mixed")
        );
        assert!(modern_caps.supports_server_audio_mix());
        assert_eq!(
            modern_caps.default_downlink_mode(),
            DownlinkAudioMode::Mixed
        );

        let (future_info, future_caps) = client.server_info_with_capabilities().unwrap();
        assert_eq!(future_info.name, "Future");
        assert!(future_caps.supports_server_audio_mix());
        assert_eq!(
            future_caps.default_downlink_mode(),
            DownlinkAudioMode::Direct
        );
    }

    #[test]
    fn join_token_and_refresh_always_send_explicit_preferred_audio_mix_mode_and_redact() {
        let mock = Arc::new(MockTransport::with_responses(vec![
            json_response(
                200,
                r#"{"url":"ws://127.0.0.1:7880","token":"jwt-1","channel_id":"gen","room_name":"mumbo-gen","identity":"alice","display_name":"Alice","expires_at":"2027-01-02T05:00:00Z","audio_mix":{"mode":"mixed","reason":"default","mixer_identity":"mumbo-mixer","mix_track_name":"mumbo-mix:alice","sample_rate_hz":48000,"channels":2}}"#,
            ),
            json_response(
                200,
                r#"{"url":"ws://127.0.0.1:7880","token":"jwt-2","channel_id":"gen","room_name":"mumbo-gen","identity":"alice","display_name":"Alice","expires_at":"2027-01-02T05:05:00Z","audio_mix":{"mode":"direct","reason":"client_override","mixer_identity":"mumbo-mixer","mix_track_name":"mumbo-mix:alice","sample_rate_hz":48000,"channels":2}}"#,
            ),
            json_response(
                200,
                r#"{"url":"ws://127.0.0.1:7880","token":"jwt-3","channel_id":"gen","room_name":"mumbo-gen","identity":"alice","display_name":"Alice","expires_at":"2027-01-02T05:10:00Z","audio_mix":{"mode":"unknown_mode_v2","reason":"future_reason","mixer_identity":"mumbo-mixer","mix_track_name":"mumbo-mix:alice","sample_rate_hz":48000,"channels":2}}"#,
            ),
            json_response(
                401,
                r#"{"error":{"code":"invalid_previous_token","message":"rejected prev-secret-jwt pw-secret-1 auth-secret-1"}}"#,
            ),
        ]));
        let client = MumboApiClient::with_transport("http://127.0.0.1:8080", mock.clone()).unwrap();

        // None still serializes explicit "mixed" so server never keeps stale "direct".
        let tok_mixed = client
            .request_join_token(
                "gen",
                &JoinTokenRequest {
                    identity: "alice".to_string(),
                    display_name: "Alice".to_string(),
                    metadata: String::new(),
                    password: None,
                    passphrase: None,
                    preferred_audio_mix_mode: None,
                },
                None,
            )
            .unwrap();
        let mix = tok_mixed.audio_mix.expect("decoded audio_mix");
        assert_eq!(mix.mode, DownlinkAudioMode::Mixed);
        assert_eq!(mix.reason, AudioMixReason::Default);
        assert_eq!(mix.mixer_identity, "mumbo-mixer");
        assert_eq!(mix.mix_track_name, "mumbo-mix:alice");
        assert_eq!(mix.sample_rate_hz, 48_000);
        assert_eq!(mix.channels, 2);

        // Explicit Direct on join token.
        let tok_direct = client
            .request_join_token(
                "gen",
                &JoinTokenRequest {
                    identity: "alice".to_string(),
                    display_name: "Alice".to_string(),
                    metadata: String::new(),
                    password: None,
                    passphrase: None,
                    preferred_audio_mix_mode: Some(DownlinkAudioMode::Direct),
                },
                None,
            )
            .unwrap();
        assert_eq!(
            tok_direct.audio_mix.as_ref().map(|m| (m.mode, m.reason)),
            Some((DownlinkAudioMode::Direct, AudioMixReason::ClientOverride))
        );

        // Refresh endpoint sends explicit preferred_audio_mix_mode and tolerates unknown mode/reason.
        let refresh_req = RefreshJoinTokenRequest {
            identity: "alice".to_string(),
            display_name: "Alice".to_string(),
            metadata: String::new(),
            password: Some("pw-secret-1".to_string()),
            previous_token: Some("prev-secret-jwt".to_string()),
            preferred_audio_mix_mode: DownlinkAudioMode::Mixed,
        };
        let dbg = format!("{refresh_req:?}");
        assert!(!dbg.contains("prev-secret-jwt"));
        assert!(!dbg.contains("pw-secret-1"));

        let (refreshed, _, _) = client
            .refresh_join_token("gen", &refresh_req, Some("auth-secret-1"))
            .unwrap();
        assert_eq!(
            refreshed.audio_mix.as_ref().map(|m| (m.mode, m.reason)),
            Some((DownlinkAudioMode::Direct, AudioMixReason::Unknown))
        );

        // Error response redacts bearer, previous_token, and password.
        let err = client
            .refresh_join_token("gen", &refresh_req, Some("auth-secret-1"))
            .unwrap_err();
        let err_text = format!("{err} | {err:?}");
        assert!(!err_text.contains("prev-secret-jwt"));
        assert!(!err_text.contains("pw-secret-1"));
        assert!(!err_text.contains("auth-secret-1"));

        let reqs = mock.recorded();
        let body0 = String::from_utf8(reqs[0].body.clone().unwrap()).unwrap();
        let body1 = String::from_utf8(reqs[1].body.clone().unwrap()).unwrap();
        let body2 = String::from_utf8(reqs[2].body.clone().unwrap()).unwrap();
        assert!(body0.contains("\"preferred_audio_mix_mode\":\"mixed\""));
        assert!(body1.contains("\"preferred_audio_mix_mode\":\"direct\""));
        assert!(body2.contains("\"preferred_audio_mix_mode\":\"mixed\""));
        assert!(reqs[2].url.ends_with("/api/v1/channels/gen/token/refresh"));

        // OpenAPI RefreshTokenRequest requires non-empty `identity` even with account Bearer.
        let empty_id_req = RefreshJoinTokenRequest {
            identity: "   ".to_string(),
            ..refresh_req
        };
        assert!(matches!(
            client.refresh_join_token("gen", &empty_id_req, Some("auth-secret-1")),
            Err(ApiError::InvalidArgument(_))
        ));
    }

    #[test]
    fn audio_mix_preferences_get_put_delete_auth_validation_and_redaction() {
        let mut speakers = std::collections::BTreeMap::new();
        speakers.insert(
            "bob".to_string(),
            SpeakerMixPreference {
                volume: 1.5,
                muted: false,
                split: true,
            },
        );
        let mock = Arc::new(MockTransport::with_responses(vec![
            json_response(
                200,
                r#"{"channel_id":"team room/1","mode":"mixed","reason":"default","revision":4,"applied_revision":3,"sync_state":"pending","speakers":{"bob":{"volume":1.5,"muted":false,"split":true}}}"#,
            ),
            json_response(
                200,
                r#"{"channel_id":"team room/1","mode":"mixed","reason":"default","revision":4,"applied_revision":4,"sync_state":"applied","speakers":{"bob":{"volume":1.5,"muted":false,"split":true}}}"#,
            ),
            json_response(
                200,
                r#"{"channel_id":"team room/1","mode":"mixed","reason":"default","revision":5,"applied_revision":4,"sync_state":"pending","speakers":{}}"#,
            ),
            json_response(
                401,
                r#"{"error":{"code":"unauthorized","message":"bad bearer jwt-secret-mix-999"}}"#,
            ),
        ]));
        let client = MumboApiClient::with_transport("http://127.0.0.1:8080", mock.clone()).unwrap();

        // Client-side validation rejects out-of-range volume and reserved mixer identity before I/O.
        let mut invalid_speakers = std::collections::BTreeMap::new();
        invalid_speakers.insert("mumbo-mixer".to_string(), SpeakerMixPreference::default());
        assert!(client
            .put_audio_mix_preferences(
                "team room/1",
                "jwt-secret-mix-999",
                &AudioMixPreferencesUpdate {
                    identity: None,
                    mode: Some(DownlinkAudioMode::Mixed),
                    speakers: Some(invalid_speakers),
                },
            )
            .is_err());

        let put_res = client
            .put_audio_mix_preferences(
                "team room/1",
                "jwt-secret-mix-999",
                &AudioMixPreferencesUpdate {
                    identity: None,
                    mode: Some(DownlinkAudioMode::Mixed),
                    speakers: Some(speakers),
                },
            )
            .unwrap();
        assert_eq!(put_res.revision, 4);
        assert_eq!(put_res.applied_revision, 3);
        assert_eq!(put_res.sync_state, AudioMixSyncState::Pending);

        let get_res = client
            .get_audio_mix_preferences("team room/1", "jwt-secret-mix-999")
            .unwrap();
        assert_eq!(get_res.applied_revision, 4);
        assert_eq!(get_res.sync_state, AudioMixSyncState::Applied);

        let del_res = client
            .delete_audio_mix_preferences("team room/1", "jwt-secret-mix-999")
            .unwrap();
        assert_eq!(del_res.revision, 5);
        assert!(del_res.speakers.is_empty());

        let err = client
            .get_audio_mix_preferences("team room/1", "jwt-secret-mix-999")
            .unwrap_err();
        let err_msg = format!("{err} | {err:?}");
        assert!(!err_msg.contains("jwt-secret-mix-999"));

        let reqs = mock.recorded();
        assert_eq!(reqs.len(), 4);
        assert_eq!(reqs[0].method, "PUT");
        assert_eq!(reqs[1].method, "GET");
        assert_eq!(reqs[2].method, "DELETE");
        for req in &reqs {
            assert!(req
                .url
                .ends_with("/api/v1/channels/team%20room%2F1/audio-mix/preferences"));
            assert!(req.headers.iter().any(|(k, v)| {
                k.eq_ignore_ascii_case("authorization") && v == "Bearer jwt-secret-mix-999"
            }));
            assert!(req
                .headers
                .iter()
                .any(|(k, v)| k.eq_ignore_ascii_case("cache-control") && v == "no-store"));
        }
    }
}
